local config = require("loom.config")

local M = {}

M.ns = vim.api.nvim_create_namespace("loom_ghost")

local uv = vim.uv or vim.loop

local OPEN_FOR_CLOSE = {
  [")"] = "(",
  ["]"] = "[",
  ["}"] = "{",
}

local CACHE_MAX = 20
local cache_map = {}
local cache_order = {}

local function make_cache_key(ctx)
  local ft = type(ctx.filetype) == "string" and ctx.filetype or ""
  local prefix = type(ctx.prefix) == "string" and ctx.prefix or ""
  local suffix = type(ctx.suffix) == "string" and ctx.suffix or ""
  local prefix_tail = #prefix > 500 and prefix:sub(-500) or prefix
  local suffix_head = #suffix > 200 and suffix:sub(1, 200) or suffix
  return ft .. "\0" .. prefix_tail .. "\0" .. suffix_head
end

local function cache_touch(key)
  for i = #cache_order, 1, -1 do
    if cache_order[i] == key then
      table.remove(cache_order, i)
      break
    end
  end
  cache_order[#cache_order + 1] = key
end

local function cache_get(key)
  local val = cache_map[key]
  if val ~= nil then
    cache_touch(key)
    return val
  end
  return nil
end

local function cache_set(key, val)
  if type(val) ~= "string" or val == "" then
    return
  end
  if cache_map[key] == nil and #cache_order >= CACHE_MAX then
    local oldest = table.remove(cache_order, 1)
    if oldest ~= nil then
      cache_map[oldest] = nil
    end
  end
  cache_map[key] = val
  cache_touch(key)
end

--- Clear the in-memory ghost completion LRU cache.
function M._clear_cache()
  cache_map = {}
  cache_order = {}
end

local SYSTEM_PROMPT = table.concat({
  "Inline code completion engine. Output ONLY the raw text to insert at `<|cursor|>` (no fences, no explanations, no repeating surrounding text).",
  "Strictly match the file's indentation style and width per indent level.",
  "Every newline starts at column 0: include full leading indentation from column 0 on subsequent lines.",
  "Ensure syntactically valid code. If no completion fits, output nothing.",
}, "\n")

local state = {
  enabled = nil,
  opts = {},
  timer = nil,
  handle = nil,
  streaming = false,
  request_id = 0,
  active_req = nil,
  suggestion = nil,
  extmark_id = nil,
  scheduled = nil,
  last_accepted = nil,
  suppress_autocmds = false,
  mapped_keys = {},
  buffer_sessions = {},
}

local session_cleanup_group = vim.api.nvim_create_augroup("LoomGhostSessions", { clear = true })
vim.api.nvim_create_autocmd("BufWipeout", {
  group = session_cleanup_group,
  callback = function(ev)
    if ev and ev.buf then
      state.buffer_sessions[ev.buf] = nil
    end
  end,
})

local function normalize_bufnr(bufnr)
  if not bufnr or bufnr == 0 then
    return vim.api.nvim_get_current_buf()
  end
  return bufnr
end

local function get_buffer_session_id(bufnr)
  local sid = state.buffer_sessions[bufnr]
  if type(sid) ~= "string" or sid == "" then
    local providers = require("loom.providers")
    sid = providers.new_session_id("ghost")
    state.buffer_sessions[bufnr] = sid
  end
  return sid
end

--- Return the cached ghost-completion session ID for `bufnr`, or nil if none has been assigned yet.
---@param bufnr integer|nil
---@return string|nil
function M.get_session_id(bufnr)
  return state.buffer_sessions[normalize_bufnr(bufnr)]
end

local function get_cfg()
  local cfg = config.get()
  local ghost_cfg = (type(cfg) == "table" and type(cfg.ghost) == "table") and cfg.ghost or {}
  if state.opts and next(state.opts) ~= nil then
    return vim.tbl_deep_extend("force", vim.deepcopy(ghost_cfg), state.opts)
  end
  return ghost_cfg
end

local function get_cursor()
  local pos = vim.api.nvim_win_get_cursor(0)
  return pos[1] - 1, pos[2]
end

local function is_valid_buffer(bufnr, allow_non_normal)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  if not vim.bo[bufnr].modifiable then
    return false
  end
  if not allow_non_normal and vim.bo[bufnr].buftype ~= "" then
    return false
  end
  return true
end

local function is_same_pos(marker, bufnr, tick, row, col)
  if not marker then
    return false
  end
  if marker.bufnr ~= bufnr or marker.changedtick ~= tick then
    return false
  end
  local m_row = marker.cursor_row ~= nil and marker.cursor_row or marker.row
  local m_col = marker.cursor_col ~= nil and marker.cursor_col or marker.col
  return m_row == row and m_col == col
end

local function stop_timer()
  if state.timer then
    local t = state.timer
    state.timer = nil
    pcall(function()
      t:stop()
    end)
    pcall(function()
      if not t:is_closing() then
        t:close()
      end
    end)
  end
  state.scheduled = nil
end

local function cancel_stream()
  state.request_id = state.request_id + 1
  state.streaming = false
  state.active_req = nil
  if state.handle then
    local h = state.handle
    state.handle = nil
    if type(h.cancel) == "function" then
      pcall(h.cancel)
    end
  end
end

local function clear_extmark(bufnr)
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_clear_namespace(bufnr, M.ns, 0, -1)
  end
  state.extmark_id = nil
end

local function count_char(str, ch)
  local n = 0
  local i = 1
  while true do
    local found = str:find(ch, i, true)
    if not found then
      break
    end
    n = n + 1
    i = found + 1
  end
  return n
end

local function should_strip_single_suffix(text, ch)
  if ch:match("[%w%s]") then
    return false
  end
  local opener = OPEN_FOR_CLOSE[ch]
  if opener then
    return count_char(text, ch) > count_char(text, opener)
  end
  if ch == '"' or ch == "'" or ch == "`" then
    return (count_char(text, ch) % 2) == 1
  end
  return true
end

local function find_prev_non_empty_line(prefix)
  if type(prefix) ~= "string" or prefix == "" then
    return nil
  end
  local last_nl = prefix:match(".*()\n")
  if not last_nl then
    return nil
  end
  local lines = vim.split(prefix:sub(1, last_nl - 1), "\n", { plain = true })
  for i = #lines, 1, -1 do
    if lines[i]:match("%S") then
      return lines[i]
    end
  end
  return nil
end

local function is_block_opener(line)
  if type(line) ~= "string" then
    return false
  end
  local trimmed = vim.trim(line)
  if trimmed == "" then
    return false
  end
  local last = trimmed:sub(-1)
  if last == ":" or last == "{" or last == "(" or last == "[" then
    return true
  end
  if trimmed:sub(-2) == "=>" or trimmed:sub(-2) == "->" then
    return true
  end
  if trimmed:match("%f[%w]then$") or trimmed:match("%f[%w]do$") then
    return true
  end
  return false
end

--- Clean raw completion text: strip accidental markdown fences and prefix/suffix
--- overlap with the current line while preserving leading indentation/spaces.
---@param raw string|nil
---@param ctx table|nil { line?: string, col?: integer, prefix?: string }
---@return string
function M._clean_completion(raw, ctx)
  if type(raw) ~= "string" or raw == "" then
    return ""
  end

  local text = raw:gsub("\r\n", "\n"):gsub("\r", "\n")

  -- Strip accidental markdown code fences while keeping inner indentation intact.
  local single_line = text:match("^[ \t]*```([^`\n]+)```[ \t]*$")
  if single_line ~= nil then
    text = single_line
  else
    local had_open_fence = false
    local after_open = text:match("^[ \t]*\n?```[^\n]*\n(.*)")
    if after_open ~= nil then
      text = after_open
      had_open_fence = true
    elseif text:match("^[ \t]*\n?```[^\n]*$") then
      -- Incomplete opening fence line while streaming (e.g. "```" or "```lua")
      return ""
    end

    if had_open_fence then
      local before_close = text:match("^(.*)\n[ \t]*```[ \t]*\n*$")
      if before_close ~= nil then
        text = before_close
      elseif text:match("^[ \t]*```[ \t]*\n*$") then
        return ""
      else
        local inline_close = text:match("^(.*)```[ \t]*\n*$")
        if inline_close ~= nil then
          text = inline_close
        end
      end
    else
      local before_close = text:match("^(.*)\n[ \t]*```[ \t]*\n*$")
      if before_close ~= nil then
        text = before_close
      end
    end
  end

  -- Strip echoed cursor sentinel if the model emitted it at the start.
  if text:sub(1, 10) == "<|cursor|>" then
    text = text:sub(11)
  end

  if text == "" then
    return ""
  end

  -- Strip accidental overlap with current line prefix / suffix around cursor.
  if type(ctx) == "table" and type(ctx.line) == "string" and type(ctx.col) == "number" then
    local col = math.max(0, math.min(ctx.col, #ctx.line))
    local before = ctx.line:sub(1, col)
    local after = ctx.line:sub(col + 1)

    if before ~= "" and text ~= "" then
      if before:match("^[ \t]+$") then
        local lead_ws = text:match("^[ \t]*") or ""
        if lead_ws ~= "" then
          local prev_line = find_prev_non_empty_line(ctx.prefix)
          local prev_ws = prev_line and (prev_line:match("^[ \t]*") or "") or ""
          local prev_opens_block = is_block_opener(prev_line)
          if text:sub(1, #before) == before then
            local keep_relative_indent = prev_opens_block
              and #prev_ws == #before
              and #lead_ws == #before
            if not keep_relative_indent then
              text = text:sub(#before + 1)
            end
          elseif
            (not prev_opens_block or #prev_ws < #before)
            and #lead_ws < #before
            and before:sub(1, #lead_ws) == lead_ws
          then
            text = text:sub(#lead_ws + 1)
          end
        end
      else
        local max_k = math.min(#before, #text)
        for k = max_k, 2, -1 do
          local overlap = before:sub(#before - k + 1)
          if text:sub(1, k) == overlap and overlap:match("%S") then
            text = text:sub(k + 1)
            break
          end
        end
      end
    end

    if after ~= "" and text ~= "" then
      local max_k = math.min(#after, #text)
      for k = max_k, 1, -1 do
        local overlap = after:sub(1, k)
        if text:sub(#text - k + 1) == overlap and overlap:match("%S") then
          if k >= 2 or should_strip_single_suffix(text, overlap) then
            text = text:sub(1, #text - k)
            break
          end
        end
      end
    end
  end

  return text
end

--- Extract the next word chunk from ghost text (leading horizontal whitespace +
--- next word/identifier or punctuation token, or newline at EOL).
---@param text string|nil
---@return string chunk
---@return string rest
function M._take_word(text)
  if type(text) ~= "string" or text == "" then
    return "", ""
  end

  -- Leading horizontal whitespace + newline at EOL
  local ws_nl = text:match("^[ \t]*\n")
  if ws_nl then
    return ws_nl, text:sub(#ws_nl + 1)
  end

  -- Leading horizontal whitespace + identifier/word
  local word = text:match("^[ \t]*[%w_]+")
  if word then
    return word, text:sub(#word + 1)
  end

  -- Leading horizontal whitespace + punctuation token
  local punct = text:match("^[ \t]*[^%w_%s]+")
  if punct then
    return punct, text:sub(#punct + 1)
  end

  -- Remaining horizontal whitespace
  local ws = text:match("^[ \t]+")
  if ws then
    return ws, text:sub(#ws + 1)
  end

  return text:sub(1, 1), text:sub(2)
end

--- Extract the next line chunk from ghost text.
--- If the first line before `\n` is non-empty and more text follows, returns up
--- to `\n` so the remainder starts with `\n` (avoiding stray blank lines if the
--- user stops accepting). If the text starts with `\n` followed by another line,
--- returns `\n` plus that next line.
---@param text string|nil
---@return string chunk
---@return string rest
function M._take_line(text)
  if type(text) ~= "string" or text == "" then
    return "", ""
  end

  local nl = text:find("\n", 1, true)
  if not nl then
    return text, ""
  end

  if nl == 1 then
    -- Starts with newline: include the next line up to its trailing newline.
    local next_nl = text:find("\n", 2, true)
    if not next_nl then
      return text, ""
    end
    if next_nl == 2 then
      -- Consecutive newlines ("\n\n..."): consume one blank line.
      return "\n", text:sub(2)
    end
    return text:sub(1, next_nl - 1), text:sub(next_nl)
  end

  if nl == #text then
    return text, ""
  end

  return text:sub(1, nl - 1), text:sub(nl)
end

--- Render ghost text into `bufnr` at 0-indexed `(row, col)` using the `loom_ghost`
--- extmark namespace (`virt_text` inline for first line, `virt_lines` for subsequent lines).
---@param bufnr integer|nil
---@param row integer 0-indexed line number
---@param col integer 0-indexed byte column
---@param text string|nil
---@return integer|nil extmark_id
function M._render(bufnr, row, col, text)
  bufnr = normalize_bufnr(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end

  vim.api.nvim_buf_clear_namespace(bufnr, M.ns, 0, -1)

  if type(text) ~= "string" or text == "" then
    return nil
  end

  local line_count = vim.api.nvim_buf_line_count(bufnr)
  if row < 0 or row >= line_count then
    return nil
  end

  local buf_line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ""
  local clamped_col = math.max(0, math.min(col, #buf_line))

  local lines = vim.split(text, "\n", { plain = true })
  local first_line = lines[1] or ""

  local ext_opts = {
    hl_mode = "combine",
  }

  if first_line ~= "" then
    ext_opts.virt_text = { { first_line, "LoomGhost" } }
    ext_opts.virt_text_pos = "inline"
  end

  if #lines > 1 then
    local virt_lines = {}
    for i = 2, #lines do
      virt_lines[#virt_lines + 1] = { { lines[i], "LoomGhost" } }
    end
    ext_opts.virt_lines = virt_lines
  end

  if not ext_opts.virt_text and not ext_opts.virt_lines then
    return nil
  end

  return vim.api.nvim_buf_set_extmark(bufnr, M.ns, row, clamped_col, ext_opts)
end

local function format_indent_label(indent)
  if type(indent) ~= "table" then
    return nil
  end
  local width = tonumber(indent.width) or 4
  if indent.style == "tabs" then
    return string.format("tabs (width %d)", width)
  end
  return string.format("%d spaces", width)
end

local function format_line_indent_label(line_indent)
  if type(line_indent) ~= "string" or line_indent == "" then
    return "0"
  end
  if line_indent:match("^ +$") then
    local n = #line_indent
    return string.format("%d %s", n, n == 1 and "space" or "spaces")
  end
  if line_indent:match("^\t+$") then
    local n = #line_indent
    return string.format("%d %s", n, n == 1 and "tab" or "tabs")
  end
  return string.format("%d chars (mixed spaces/tabs)", #line_indent)
end

local function get_line_indent(ctx)
  if type(ctx.line_indent) == "string" then
    return ctx.line_indent
  end
  if type(ctx.line) == "string" and type(ctx.col) == "number" then
    local col = math.max(0, math.min(ctx.col, #ctx.line))
    return ctx.line:sub(1, col):match("^[ \t]*") or ""
  end
  return ""
end

--- Build FIM-style completion messages from cursor context.
---@param ctx table
---@return table[]
function M._build_messages(ctx)
  ctx = ctx or {}
  local filepath = (type(ctx.filepath) == "string" and ctx.filepath ~= "") and ctx.filepath or "unnamed"
  local filetype = (type(ctx.filetype) == "string" and ctx.filetype ~= "") and ctx.filetype or "text"
  local indent = ctx.indent
  local indent_label = format_indent_label(indent)
  local line_indent = get_line_indent(ctx)
  local line_indent_label = format_line_indent_label(line_indent)

  local indent_rule_per_level
  local sibling_example
  if type(indent) == "table" then
    local width = tonumber(indent.width) or 4
    if indent.style == "tabs" then
      indent_rule_per_level = string.format("tabs (width %d) per indent level", width)
      local next_indent = line_indent .. "\t"
      sibling_example = string.format(
        "if the current line is indented by %s, sibling statements on following lines MUST start with %s, and statements nested inside a block MUST start with %s",
        line_indent_label,
        line_indent_label,
        format_line_indent_label(next_indent)
      )
    else
      indent_rule_per_level = string.format("%d spaces per indent level — NEVER switch to %d-space indent in a %d-space file", width, width == 4 and 2 or 4, width)
      local next_indent = line_indent .. string.rep(" ", width)
      sibling_example = string.format(
        "if the current line is indented by %s, sibling statements on following lines MUST start with %s, and statements nested inside a block MUST start with %s",
        line_indent_label,
        line_indent_label,
        format_line_indent_label(next_indent)
      )
    end
  else
    indent_rule_per_level = "the file's exact indent unit per level"
    sibling_example = "if the current line is indented, sibling statements on following lines MUST start with that same leading indent, and nested statements MUST add one full indent unit"
  end

  local header_lines = {
    string.format("File: %s (%s)", filepath, filetype),
  }
  if indent_label then
    header_lines[#header_lines + 1] = "Indentation: " .. indent_label
  end
  header_lines[#header_lines + 1] = "Current line leading indent: " .. line_indent_label

  local line_before = (type(ctx.line) == "string" and type(ctx.col) == "number")
      and ctx.line:sub(1, math.max(0, math.min(ctx.col, #ctx.line)))
    or line_indent

  local rules = {
    "Rules:",
    "- Output ONLY the exact raw text to insert at `<|cursor|>` (never repeat text before `<|cursor|>` or after `<|cursor|>`).",
  }
  if line_before:match("^[ \t]+$") then
    rules[#rules + 1] = "- Do NOT repeat the leading whitespace already before `<|cursor|>` on the first line of your output."
  end
  rules[#rules + 1] = string.format("- Strictly match the file's indentation (%s).", indent_rule_per_level)
  rules[#rules + 1] = string.format("- Every newline you emit starts at column 0 of the new line, so include full leading indentation from column 0 (e.g., %s).", sibling_example)
  rules[#rules + 1] = string.format("- Ensure syntactically valid %s code with balanced blocks/delimiters and zero indentation errors.", filetype)

  local user_content = string.format(
    "%s\n%s\n\nComplete the code at `<|cursor|>`:\n\n%s<|cursor|>%s",
    table.concat(header_lines, "\n"),
    table.concat(rules, "\n"),
    ctx.prefix or "",
    ctx.suffix or ""
  )

  return {
    { role = "system", content = SYSTEM_PROMPT },
    { role = "user", content = user_content },
  }
end

--- Return whether ghost-text autocomplete is currently enabled.
---@return boolean
function M.is_enabled()
  if state.enabled ~= nil then
    return state.enabled
  end
  local cfg = get_cfg()
  return cfg.enabled ~= false
end

--- Enable ghost-text autocomplete.
function M.enable()
  state.enabled = true
end

--- Disable ghost-text autocomplete and clear any active suggestion/stream.
function M.disable()
  state.enabled = false
  M.clear()
end

--- Toggle ghost-text autocomplete and return the new enabled state.
---@return boolean
function M.toggle()
  if M.is_enabled() then
    M.disable()
    return false
  end
  M.enable()
  return true
end

--- Return current ghost-text status: "disabled" | "idle" | "streaming" | "ready".
---@return string
function M.status()
  if state.streaming then
    return "streaming"
  end
  if M.has_suggestion() then
    return "ready"
  end
  if not M.is_enabled() then
    return "disabled"
  end
  return "idle"
end

--- Return true if a valid, non-empty suggestion is active for `bufnr` (default current buffer).
---@param bufnr integer|nil
---@return boolean
function M.has_suggestion(bufnr)
  local s = state.suggestion
  if not s or type(s.text) ~= "string" or s.text == "" then
    return false
  end

  local target = normalize_bufnr(bufnr)
  if s.bufnr ~= target or not vim.api.nvim_buf_is_valid(s.bufnr) then
    return false
  end

  if vim.api.nvim_buf_get_changedtick(s.bufnr) ~= s.changedtick then
    return false
  end

  if target == vim.api.nvim_get_current_buf() then
    local cur_row, cur_col = get_cursor()
    local matches_cursor = (cur_row == s.cursor_row and cur_col == s.cursor_col)
      or (cur_row == s.row and cur_col == s.col)
    if not matches_cursor then
      return false
    end
  end

  return true
end

--- Return the active suggestion text for `bufnr`, or nil if none is active.
---@param bufnr integer|nil
---@return string|nil
function M.get_suggestion(bufnr)
  if not M.has_suggestion(bufnr) then
    return nil
  end
  return state.suggestion.text
end

--- Cancel timers/streams, remove ghost extmarks, and reset suggestion state.
---@param bufnr integer|nil
function M.clear(bufnr)
  stop_timer()
  cancel_stream()

  if state.suggestion and vim.api.nvim_buf_is_valid(state.suggestion.bufnr) then
    clear_extmark(state.suggestion.bufnr)
  end

  if bufnr ~= nil then
    local target = normalize_bufnr(bufnr)
    if vim.api.nvim_buf_is_valid(target) then
      clear_extmark(target)
    end
  else
    local cur = vim.api.nvim_get_current_buf()
    if vim.api.nvim_buf_is_valid(cur) then
      clear_extmark(cur)
    end
  end

  state.suggestion = nil
  state.extmark_id = nil
  state.last_accepted = nil
end

--- Dismiss the active ghost suggestion or cancel any in-flight completion request.
---@return boolean dismissed
function M.dismiss()
  local had_active = state.suggestion ~= nil or state.streaming or state.timer ~= nil
  M.clear()
  return had_active
end

local function apply_chunk(s, chunk, rest)
  local bufnr = s.bufnr
  if not vim.api.nvim_buf_is_valid(bufnr) or not vim.bo[bufnr].modifiable then
    M.clear(bufnr)
    return false
  end

  clear_extmark(bufnr)

  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local clamped_row = math.max(0, math.min(s.row, math.max(0, line_count - 1)))
  local buf_line = vim.api.nvim_buf_get_lines(bufnr, clamped_row, clamped_row + 1, false)[1] or ""
  local clamped_col = math.max(0, math.min(s.col, #buf_line))

  local insert_lines = vim.split(chunk, "\n", { plain = true })

  state.suppress_autocmds = true
  local ok, err = pcall(
    vim.api.nvim_buf_set_text,
    bufnr,
    clamped_row,
    clamped_col,
    clamped_row,
    clamped_col,
    insert_lines
  )
  if not ok then
    state.suppress_autocmds = false
    M.clear(bufnr)
    error(err)
  end

  local new_row, new_col
  if #insert_lines == 1 then
    new_row = clamped_row
    new_col = clamped_col + #insert_lines[1]
  else
    new_row = clamped_row + #insert_lines - 1
    new_col = #insert_lines[#insert_lines]
  end

  if vim.api.nvim_get_current_buf() == bufnr then
    pcall(vim.api.nvim_win_set_cursor, 0, { new_row + 1, new_col })
  end

  local actual_row, actual_col = new_row, new_col
  if vim.api.nvim_get_current_buf() == bufnr then
    actual_row, actual_col = get_cursor()
  end
  local new_tick = vim.api.nvim_buf_get_changedtick(bufnr)

  if type(rest) == "string" and rest ~= "" then
    state.suggestion = {
      bufnr = bufnr,
      row = new_row,
      col = new_col,
      cursor_row = actual_row,
      cursor_col = actual_col,
      changedtick = new_tick,
      text = rest,
      raw = rest,
    }
    state.last_accepted = nil
    state.extmark_id = M._render(bufnr, new_row, new_col, rest)
  else
    state.suggestion = nil
    state.extmark_id = nil
    state.last_accepted = {
      bufnr = bufnr,
      changedtick = new_tick,
      row = actual_row,
      col = actual_col,
    }
  end

  state.suppress_autocmds = false
  return true
end

--- Accept the full active ghost suggestion.
---@return boolean
function M.accept()
  if not M.has_suggestion() then
    return false
  end
  local s = state.suggestion
  stop_timer()
  cancel_stream()
  return apply_chunk(s, s.text, "")
end

--- Accept the next word chunk of the active ghost suggestion and re-render the rest.
---@return boolean
function M.accept_word()
  if not M.has_suggestion() then
    return false
  end
  local s = state.suggestion
  stop_timer()
  cancel_stream()

  local chunk, rest = M._take_word(s.text)
  if chunk == "" then
    M.clear(s.bufnr)
    return false
  end
  return apply_chunk(s, chunk, rest)
end

--- Accept the next line chunk of the active ghost suggestion and re-render the rest.
---@return boolean
function M.accept_line()
  if not M.has_suggestion() then
    return false
  end
  local s = state.suggestion
  stop_timer()
  cancel_stream()

  local chunk, rest = M._take_line(s.text)
  if chunk == "" then
    M.clear(s.bufnr)
    return false
  end
  return apply_chunk(s, chunk, rest)
end

--- Trigger an inline ghost-text completion request at the current cursor position.
---@param opts table|nil { bufnr?, manual?, force?, max_tokens?, temperature?, model?, provider? }
---@return boolean started
function M.trigger(opts)
  opts = opts or {}
  local force = opts.force == true
  local allow_when_disabled = force or opts.manual == true

  if not allow_when_disabled and not M.is_enabled() then
    return false
  end

  local bufnr = normalize_bufnr(opts.bufnr)
  if not is_valid_buffer(bufnr, force) then
    return false
  end

  stop_timer()
  cancel_stream()
  clear_extmark(bufnr)
  state.suggestion = nil
  state.last_accepted = nil

  local cfg = get_cfg()
  local context = require("loom.context")
  local ctx = context.get_cursor_context(bufnr, {
    max_prefix_lines = cfg.max_prefix_lines,
    max_suffix_lines = cfg.max_suffix_lines,
    row = opts.row,
    col = opts.col,
  })
  if type(ctx) ~= "table" then
    return false
  end

  local cursor_row, cursor_col = ctx.row, ctx.col
  if bufnr == vim.api.nvim_get_current_buf() then
    cursor_row, cursor_col = get_cursor()
  end

  local cache_key = make_cache_key(ctx)
  if not force then
    local cached = cache_get(cache_key)
    if cached and cached ~= "" then
      local cleaned = M._clean_completion(cached, ctx)
      if cleaned ~= "" then
        state.streaming = false
        state.suggestion = {
          bufnr = ctx.bufnr,
          row = ctx.row,
          col = ctx.col,
          cursor_row = cursor_row,
          cursor_col = cursor_col,
          changedtick = ctx.changedtick,
          text = cleaned,
          raw = cached,
        }
        state.extmark_id = M._render(ctx.bufnr, ctx.row, ctx.col, cleaned)
        return true
      end
    end
  end

  local req_id = state.request_id
  local active_req = {
    req_id = req_id,
    row = ctx.row,
    col = ctx.col,
    cursor_row = cursor_row,
    cursor_col = cursor_col,
    changedtick = ctx.changedtick,
    typed_prefix = "",
  }
  state.active_req = active_req
  state.streaming = true

  local raw_acc = ""
  local cancelled_early = false

  local function is_still_valid()
    if req_id ~= state.request_id then
      return false
    end
    if not allow_when_disabled and not M.is_enabled() then
      return false
    end
    if not vim.api.nvim_buf_is_valid(ctx.bufnr) then
      return false
    end
    if vim.api.nvim_get_current_buf() ~= ctx.bufnr then
      return false
    end
    if vim.api.nvim_buf_get_changedtick(ctx.bufnr) ~= active_req.changedtick then
      return false
    end
    local cur_row, cur_col = get_cursor()
    if cur_row ~= active_req.cursor_row or cur_col ~= active_req.cursor_col then
      return false
    end
    return true
  end

  local function apply_typed_prefix(cleaned_full)
    local tp = active_req.typed_prefix
    if tp == "" then
      return cleaned_full
    end
    if cleaned_full:sub(1, #tp) == tp then
      return cleaned_full:sub(#tp + 1)
    end
    return ""
  end

  local function invalidate_stream()
    cancelled_early = true
    cancel_stream()
    clear_extmark(ctx.bufnr)
    state.suggestion = nil
  end

  local function run_on_main(fn)
    if vim.in_fast_event() then
      vim.schedule(fn)
    else
      fn()
    end
  end

  local session_id = (type(opts.session_id) == "string" and opts.session_id ~= "")
      and opts.session_id
    or get_buffer_session_id(ctx.bufnr)

  local messages = M._build_messages(ctx)
  local req = {
    role = "completion",
    messages = messages,
    max_tokens = opts.max_tokens or cfg.max_tokens or 128,
    temperature = opts.temperature ~= nil and opts.temperature or 0,
    session_id = session_id,
  }
  if opts.model then
    req.model = opts.model
  end
  if opts.provider then
    req.provider = opts.provider
  end

  local providers = require("loom.providers")
  local handle = providers.stream(req, {
    on_token = function(token)
      if type(token) ~= "string" or token == "" then
        return
      end
      run_on_main(function()
        if req_id ~= state.request_id then
          return
        end
        if not is_still_valid() then
          invalidate_stream()
          return
        end

        raw_acc = raw_acc .. token
        local cleaned_full = M._clean_completion(raw_acc, ctx)
        local cleaned = apply_typed_prefix(cleaned_full)
        if cleaned ~= "" then
          state.suggestion = {
            bufnr = ctx.bufnr,
            row = active_req.row,
            col = active_req.col,
            cursor_row = active_req.cursor_row,
            cursor_col = active_req.cursor_col,
            changedtick = active_req.changedtick,
            text = cleaned,
            raw = raw_acc,
          }
          state.extmark_id = M._render(ctx.bufnr, active_req.row, active_req.col, cleaned)
        else
          state.suggestion = nil
          clear_extmark(ctx.bufnr)
        end
      end)
    end,

    on_done = function(result)
      run_on_main(function()
        if req_id ~= state.request_id then
          return
        end
        if not is_still_valid() then
          invalidate_stream()
          return
        end

        state.streaming = false
        state.handle = nil
        state.active_req = nil

        if raw_acc == "" and type(result) == "table" and type(result.content) == "string" then
          raw_acc = result.content
        end

        local cleaned_full = M._clean_completion(raw_acc, ctx)
        if cleaned_full ~= "" then
          cache_set(cache_key, cleaned_full)
        end

        local cleaned = apply_typed_prefix(cleaned_full)
        if cleaned ~= "" then
          state.suggestion = {
            bufnr = ctx.bufnr,
            row = active_req.row,
            col = active_req.col,
            cursor_row = active_req.cursor_row,
            cursor_col = active_req.cursor_col,
            changedtick = active_req.changedtick,
            text = cleaned,
            raw = raw_acc,
          }
          state.extmark_id = M._render(ctx.bufnr, active_req.row, active_req.col, cleaned)
        else
          state.suggestion = nil
          clear_extmark(ctx.bufnr)
        end
      end)
    end,

    on_error = function(err)
      run_on_main(function()
        if req_id ~= state.request_id then
          return
        end
        state.streaming = false
        state.handle = nil
        state.active_req = nil
        state.suggestion = nil
        clear_extmark(ctx.bufnr)

        local root_cfg = config.get()
        if type(root_cfg) == "table" and root_cfg.debug then
          local msg = type(err) == "table" and err.message or tostring(err)
          vim.notify("loom.ghost: " .. tostring(msg), vim.log.levels.DEBUG)
        end
      end)
    end,
  })

  if cancelled_early then
    if type(handle) == "table" and type(handle.cancel) == "function" then
      pcall(handle.cancel)
    end
    return false
  end

  if state.request_id == req_id and state.streaming then
    state.handle = handle
  end

  return true
end

local function schedule_trigger(bufnr)
  stop_timer()
  if not M.is_enabled() or not is_valid_buffer(bufnr, false) then
    return
  end

  local cfg = get_cfg()
  local debounce_ms = tonumber(cfg.debounce_ms)
  if debounce_ms == nil or debounce_ms < 0 then
    debounce_ms = 150
  end

  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local row, col = get_cursor()
  state.scheduled = {
    bufnr = bufnr,
    changedtick = tick,
    row = row,
    col = col,
  }

  local timer = uv.new_timer()
  state.timer = timer
  timer:start(
    debounce_ms,
    0,
    vim.schedule_wrap(function()
      if state.timer ~= timer then
        return
      end
      stop_timer()

      if not M.is_enabled() then
        return
      end
      if not vim.api.nvim_buf_is_valid(bufnr) or vim.api.nvim_get_current_buf() ~= bufnr then
        return
      end
      if not is_valid_buffer(bufnr, false) then
        return
      end

      local mode = vim.api.nvim_get_mode().mode
      if not mode:match("^i") then
        return
      end

      local cur_tick = vim.api.nvim_buf_get_changedtick(bufnr)
      local cur_row, cur_col = get_cursor()
      if cur_tick ~= tick or cur_row ~= row or cur_col ~= col then
        return
      end

      M.trigger()
    end)
  )
end

local function clear_keymaps()
  for _, lhs in ipairs(state.mapped_keys) do
    pcall(vim.keymap.del, "i", lhs)
  end
  state.mapped_keys = {}
end

local function register_keymaps(keymaps)
  clear_keymaps()
  if type(keymaps) ~= "table" then
    return
  end

  local function track(lhs)
    state.mapped_keys[#state.mapped_keys + 1] = lhs
  end

  if type(keymaps.accept) == "string" and keymaps.accept ~= "" then
    local lhs = keymaps.accept
    vim.keymap.set("i", lhs, function()
      if M.has_suggestion() then
        return "<Cmd>lua require('loom.ghost').accept()<CR>"
      end
      return lhs
    end, {
      expr = true,
      replace_keycodes = true,
      silent = true,
      desc = "Loom: accept ghost suggestion",
    })
    track(lhs)
  end

  if type(keymaps.accept_word) == "string" and keymaps.accept_word ~= "" then
    local lhs = keymaps.accept_word
    vim.keymap.set("i", lhs, function()
      if M.has_suggestion() then
        return "<Cmd>lua require('loom.ghost').accept_word()<CR>"
      end
      return lhs
    end, {
      expr = true,
      replace_keycodes = true,
      silent = true,
      desc = "Loom: accept next word of ghost suggestion",
    })
    track(lhs)
  end

  if type(keymaps.accept_line) == "string" and keymaps.accept_line ~= "" then
    local lhs = keymaps.accept_line
    vim.keymap.set("i", lhs, function()
      if M.has_suggestion() then
        return "<Cmd>lua require('loom.ghost').accept_line()<CR>"
      end
      return lhs
    end, {
      expr = true,
      replace_keycodes = true,
      silent = true,
      desc = "Loom: accept next line of ghost suggestion",
    })
    track(lhs)
  end

  if type(keymaps.dismiss) == "string" and keymaps.dismiss ~= "" then
    local lhs = keymaps.dismiss
    vim.keymap.set("i", lhs, function()
      if M.has_suggestion() or state.streaming or state.timer ~= nil then
        return "<Cmd>lua require('loom.ghost').dismiss()<CR>"
      end
      return lhs
    end, {
      expr = true,
      replace_keycodes = true,
      silent = true,
      desc = "Loom: dismiss ghost suggestion",
    })
    track(lhs)
  end

  if type(keymaps.trigger) == "string" and keymaps.trigger ~= "" then
    local lhs = keymaps.trigger
    vim.keymap.set("i", lhs, function()
      M.trigger({ manual = true })
    end, {
      silent = true,
      desc = "Loom: trigger ghost completion",
    })
    track(lhs)
  end
end

local function try_type_through(bufnr, tick, row, col)
  local s = state.suggestion
  if not s or s.bufnr ~= bufnr or type(s.text) ~= "string" or s.text == "" then
    return false
  end

  local prev_row, prev_col = s.row, s.col
  local typed = nil

  if row == prev_row and col > prev_col then
    local line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ""
    if col <= #line then
      typed = line:sub(prev_col + 1, col)
    end
  elseif row == prev_row + 1 then
    local lines = vim.api.nvim_buf_get_lines(bufnr, prev_row, row + 1, false)
    if #lines == 2 then
      local prev_tail = lines[1]:sub(prev_col + 1)
      local new_head = lines[2]:sub(1, col)
      typed = prev_tail .. "\n" .. new_head
    end
  end

  if not typed or typed == "" or #typed > #s.text then
    return false
  end
  if s.text:sub(1, #typed) ~= typed then
    return false
  end

  local rest = s.text:sub(#typed + 1)
  if rest == "" then
    M.clear(bufnr)
    return true
  end

  s.row = row
  s.col = col
  s.cursor_row = row
  s.cursor_col = col
  s.changedtick = tick
  s.text = rest
  s.raw = rest

  if state.streaming and state.active_req and state.active_req.req_id == state.request_id then
    state.active_req.row = row
    state.active_req.col = col
    state.active_req.cursor_row = row
    state.active_req.cursor_col = col
    state.active_req.changedtick = tick
    state.active_req.typed_prefix = state.active_req.typed_prefix .. typed
  end

  state.extmark_id = M._render(bufnr, row, col, rest)
  return true
end

--- Setup ghost-text autocmds and insert-mode keymaps.
---@param opts table|nil Optional overrides on top of `config.get().ghost`
function M.setup(opts)
  M.clear()
  state.buffer_sessions = {}
  state.opts = type(opts) == "table" and vim.deepcopy(opts) or {}

  local cfg = get_cfg()
  state.enabled = cfg.enabled ~= false

  local group = vim.api.nvim_create_augroup("LoomGhost", { clear = true })

  vim.api.nvim_create_autocmd({ "InsertLeave", "BufLeave" }, {
    group = group,
    callback = function(ev)
      M.clear(ev.buf)
    end,
  })

  vim.api.nvim_create_autocmd("TextChangedI", {
    group = group,
    callback = function(ev)
      if state.suppress_autocmds then
        return
      end

      local bufnr = ev.buf
      if not vim.api.nvim_buf_is_valid(bufnr) or bufnr ~= vim.api.nvim_get_current_buf() then
        return
      end

      local tick = vim.api.nvim_buf_get_changedtick(bufnr)
      local row, col = get_cursor()

      if is_same_pos(state.suggestion, bufnr, tick, row, col) then
        return
      end
      if is_same_pos(state.last_accepted, bufnr, tick, row, col) then
        return
      end
      if try_type_through(bufnr, tick, row, col) then
        return
      end

      M.clear(bufnr)
      if M.is_enabled() and is_valid_buffer(bufnr, false) then
        schedule_trigger(bufnr)
      end
    end,
  })

  vim.api.nvim_create_autocmd("CursorMovedI", {
    group = group,
    callback = function(ev)
      if state.suppress_autocmds then
        return
      end

      local bufnr = ev.buf
      if not vim.api.nvim_buf_is_valid(bufnr) or bufnr ~= vim.api.nvim_get_current_buf() then
        return
      end

      local tick = vim.api.nvim_buf_get_changedtick(bufnr)
      local row, col = get_cursor()

      if is_same_pos(state.scheduled, bufnr, tick, row, col) then
        return
      end
      if is_same_pos(state.suggestion, bufnr, tick, row, col) then
        return
      end
      if is_same_pos(state.last_accepted, bufnr, tick, row, col) then
        return
      end
      if try_type_through(bufnr, tick, row, col) then
        return
      end

      M.clear(bufnr)
    end,
  })

  register_keymaps(cfg.keymaps)
end

return M
