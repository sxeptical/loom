local config = require("loom.config")
local context = require("loom.context")
local diff = require("loom.diff")
local providers = require("loom.providers")

local M = {}

local SELECTION_NS = vim.api.nvim_create_namespace("loom_selection")

local state = {
  opts = {},
  mapped_keys = {},
}

local function clear_selection_highlight(bufnr)
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    pcall(vim.api.nvim_buf_clear_namespace, bufnr, SELECTION_NS, 0, -1)
  end
end

local function apply_selection_highlight(bufnr, start_line, end_line)
  clear_selection_highlight(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  vim.api.nvim_set_hl(0, "LoomSelection", { link = "Visual", default = true })
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  if line_count <= 0 then
    return
  end
  local first_row = math.max(0, (start_line or 1) - 1)
  local last_row = math.min(line_count - 1, (end_line or start_line or 1) - 1)
  for row = first_row, last_row do
    pcall(vim.api.nvim_buf_set_extmark, bufnr, SELECTION_NS, row, 0, {
      line_hl_group = "LoomSelection",
    })
  end
end

local function normalize_bufnr(bufnr)
  if not bufnr or bufnr == 0 then
    return vim.api.nvim_get_current_buf()
  end
  return bufnr
end

local function load_optional(modname)
  local ok, mod = pcall(require, modname)
  if ok then
    return mod
  end
  return nil
end

local function get_cfg()
  local cfg = config.get()
  local edit_cfg = (type(cfg) == "table" and type(cfg.inline_edit) == "table") and cfg.inline_edit or {}
  if state.opts and next(state.opts) ~= nil then
    return vim.tbl_deep_extend("force", vim.deepcopy(edit_cfg), state.opts)
  end
  return edit_cfg
end

local function resolve_model_label(opts)
  if type(opts) == "table" and type(opts.model) == "string" and opts.model ~= "" then
    return opts.model
  end
  local provider_opt = type(opts) == "table" and opts.provider or nil
  if type(provider_opt) == "table" and type(provider_opt.model) == "string" and provider_opt.model ~= "" then
    return provider_opt.model
  end
  local ok, provider = pcall(config.get_provider, type(provider_opt) == "string" and provider_opt or nil)
  if ok and type(provider) == "table" and type(provider.model) == "string" and provider.model ~= "" then
    return provider.model
  end
  return "default"
end

local function format_title(prefix, start_line, end_line, model_label)
  local range_label
  if end_line and end_line < start_line then
    range_label = string.format("L%d", start_line)
  elseif end_line and end_line ~= start_line then
    range_label = string.format("L%d-L%d", start_line, end_line)
  else
    range_label = string.format("L%d", start_line)
  end
  return string.format("%s [%s · %s]", prefix, range_label, model_label or "default")
end

local function run_on_main(fn)
  if vim.in_fast_event() then
    vim.schedule(fn)
  else
    fn()
  end
end

local function is_visual_mode()
  local ok, info = pcall(vim.api.nvim_get_mode)
  if not ok or type(info) ~= "table" or type(info.mode) ~= "string" then
    return false
  end
  local m = info.mode:sub(1, 1)
  return m == "v" or m == "V" or m == "\22"
end

local function exit_visual_mode()
  local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
  pcall(vim.api.nvim_feedkeys, esc, "nx", false)
end

local function resolve_target_range(bufnr, opts)
  opts = opts or {}
  local line_count = math.max(1, vim.api.nvim_buf_line_count(bufnr))

  if opts.start_line ~= nil then
    local s = math.max(1, math.floor(tonumber(opts.start_line) or 1))
    local e = opts.end_line ~= nil and math.floor(tonumber(opts.end_line) or s) or s
    if opts.is_insert == true then
      s = math.min(s, line_count + 1)
      return s, s - 1, true
    end
    if e == s - 1 then
      s = math.min(s, line_count + 1)
      return s, s - 1, true
    end
    if s > e then
      s, e = e, s
    end
    s = math.max(1, math.min(s, line_count))
    e = math.max(1, math.min(e, line_count))
    return s, e, false
  end

  if bufnr == vim.api.nvim_get_current_buf() and is_visual_mode() then
    local l1 = vim.fn.line("v")
    local l2 = vim.fn.line(".")
    exit_visual_mode()
    local s = math.max(1, math.min(l1, l2))
    local e = math.min(line_count, math.max(l1, l2))
    return s, e, false
  end

  local cur_line = 1
  if bufnr == vim.api.nvim_get_current_buf() then
    cur_line = vim.api.nvim_win_get_cursor(0)[1]
  else
    local win = vim.fn.bufwinid(bufnr)
    if win and win ~= -1 and vim.api.nvim_win_is_valid(win) then
      cur_line = vim.api.nvim_win_get_cursor(win)[1]
    end
  end
  cur_line = math.max(1, math.min(cur_line, line_count))
  if opts.is_insert == true then
    return cur_line, cur_line - 1, true
  end
  return cur_line, cur_line, false
end

local function collect_insert_context(bufnr, start_line, opts)
  opts = opts or {}
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local s = math.max(1, math.min(math.floor(tonumber(start_line) or 1), line_count + 1))

  local ctx_lines = opts.context_lines or 40
  local max_before = opts.max_before_lines ~= nil and opts.max_before_lines or ctx_lines
  local max_after = opts.max_after_lines ~= nil and opts.max_after_lines or ctx_lines

  local before_lines = {}
  if max_before > 0 and s > 1 then
    local before_start = math.max(0, (s - 1) - max_before)
    before_lines = vim.api.nvim_buf_get_lines(bufnr, before_start, s - 1, false)
  end

  local after_lines = {}
  if max_after > 0 and s <= line_count then
    local after_end = math.min(line_count, (s - 1) + max_after)
    after_lines = vim.api.nvim_buf_get_lines(bufnr, s - 1, after_end, false)
  end

  local diag_line = math.max(1, math.min(s, math.max(1, line_count)))
  local diagnostics = {}
  if opts.include_diagnostics ~= false then
    diagnostics = context.get_diagnostics(bufnr, diag_line, diag_line)
  end

  return {
    bufnr = bufnr,
    changedtick = vim.api.nvim_buf_get_changedtick(bufnr),
    filepath = vim.api.nvim_buf_get_name(bufnr),
    filetype = vim.bo[bufnr].filetype or "",
    indent = context.get_indent_info(bufnr),
    start_line = s,
    end_line = s - 1,
    before = table.concat(before_lines, "\n"),
    selected = "",
    selected_lines = {},
    after = table.concat(after_lines, "\n"),
    diagnostics = diagnostics,
  }
end

local function split_lines_streaming(text)
  if type(text) ~= "string" or text == "" then
    return {}
  end
  return vim.split(text, "\n", { plain = true })
end

local function split_lines_final(text)
  if type(text) ~= "string" or text == "" then
    return {}
  end
  if text:sub(-1) == "\n" then
    text = text:sub(1, -2)
  end
  return vim.split(text, "\n", { plain = true })
end

--- Strip leading and trailing markdown code fences from raw LLM output (including
--- incomplete opening fences mid-stream) without stripping real code indentation.
---@param raw string|nil
---@return string
function M._strip_code_fences(raw)
  if type(raw) ~= "string" or raw == "" then
    return ""
  end

  local text = raw:gsub("\r\n", "\n"):gsub("\r", "\n")

  -- Single-line fenced snippet: ```code```
  local single_line = text:match("^[ \t]*```+([^`\n]+)```+[ \t]*$")
  if single_line ~= nil then
    return single_line
  end

  local had_open_fence = false
  local after_open = text:match("^[ \t]*\n?```+[^\n]*\n(.*)")
  if after_open ~= nil then
    text = after_open
    had_open_fence = true
  elseif text:match("^[ \t]*\n?```+[^\n]*$") then
    -- Incomplete opening fence line while streaming (e.g. "```" or "```lua")
    return ""
  end

  if had_open_fence then
    if text:match("^[ \t]*```+[ \t]*\n*$") then
      return ""
    end
    local before_close = text:match("^(.*)\n[ \t]*```+[ \t]*\n*$")
    if before_close ~= nil then
      text = before_close
    else
      local inline_close = text:match("^(.*)```+[ \t]*\n*$")
      if inline_close ~= nil then
        text = inline_close
      end
    end
  else
    local before_close = text:match("^(.*)\n[ \t]*```+[ \t]*\n*$")
    if before_close ~= nil then
      text = before_close
    end
  end

  return text
end

--- Build system + user messages for an inline code edit or insertion request.
---@param ctx table Context from `context.get_range_context` (or insert context)
---@param prompt string User edit instruction
---@param opts table|nil { is_insert?, previous_prompt?, previous_code?, current_code? }
---@return table[]
function M._build_messages(ctx, prompt, opts)
  ctx = ctx or {}
  opts = opts or {}

  local is_insert = opts.is_insert == true
    or (type(ctx.start_line) == "number" and type(ctx.end_line) == "number" and ctx.end_line < ctx.start_line)

  local system_lines = {
    "You are an expert inline code editor.",
    is_insert
        and "Output ONLY the exact raw code to insert at the target line."
      or "Output ONLY the exact replacement code for the selected lines.",
    "Do not include explanations, commentary, line numbers, or surrounding unchanged code.",
    "Do not wrap the output in markdown code fences or backticks.",
    "Preserve exact indentation, style, and conventions of the surrounding file.",
  }

  local filepath = (type(ctx.filepath) == "string" and ctx.filepath ~= "") and ctx.filepath or "unnamed"
  local filetype = (type(ctx.filetype) == "string" and ctx.filetype ~= "") and ctx.filetype or "text"
  local start_line = ctx.start_line or 1
  local end_line = ctx.end_line or start_line

  local indent_label
  if type(ctx.indent) == "table" then
    local width = tonumber(ctx.indent.width) or 4
    if ctx.indent.style == "tabs" then
      indent_label = string.format("tabs (width %d)", width)
    else
      indent_label = string.format("%d spaces", width)
    end
  end

  local parts = {}
  local meta_lines = { string.format("File: %s (%s)", filepath, filetype) }
  if indent_label then
    meta_lines[#meta_lines + 1] = "Indentation: " .. indent_label
  end
  parts[#parts + 1] = table.concat(meta_lines, "\n")
  if is_insert then
    parts[#parts + 1] = string.format("Insert before line: L%d", start_line)
  else
    parts[#parts + 1] = string.format("Target lines: L%d-L%d", start_line, end_line)
  end

  if type(ctx.before) == "string" and ctx.before ~= "" then
    parts[#parts + 1] = "Context before:\n" .. ctx.before
  end

  if not is_insert then
    parts[#parts + 1] = "Selected code to replace:\n" .. tostring(ctx.selected or "")
  end

  if type(ctx.after) == "string" and ctx.after ~= "" then
    parts[#parts + 1] = "Context after:\n" .. ctx.after
  end

  if type(ctx.diagnostics) == "table" and #ctx.diagnostics > 0 then
    local formatted = context.format_diagnostics(ctx.diagnostics)
    if formatted ~= "" then
      parts[#parts + 1] = "LSP Diagnostics:\n" .. formatted
    end
  end

  local prev_prompt = opts.previous_prompt
  local prev_code = opts.previous_code ~= nil and opts.previous_code or opts.current_code
  if type(prev_prompt) == "string" and prev_prompt ~= "" then
    parts[#parts + 1] = "Previous instruction:\n" .. prev_prompt
  end
  if type(prev_code) == "string" and prev_code ~= "" then
    parts[#parts + 1] = "Previous proposed code:\n" .. prev_code
  end

  parts[#parts + 1] = "Instruction:\n" .. tostring(prompt or "")

  return {
    { role = "system", content = table.concat(system_lines, "\n") },
    { role = "user", content = table.concat(parts, "\n\n") },
  }
end

--- Open the floating edit prompt for the current line, visual selection, or explicit range.
---@param opts table|nil { bufnr?, start_line?, end_line?, model?, provider?, is_insert?, default_text?, start_insert?, session_id?, on_cancel? }
---@return table|nil prompt_handle
function M.open_prompt(opts)
  opts = opts or {}
  local bufnr = normalize_bufnr(opts.bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  if not vim.bo[bufnr].modifiable then
    vim.notify("loom: buffer is not modifiable", vim.log.levels.WARN)
    return nil
  end

  local start_line, end_line, is_insert = resolve_target_range(bufnr, opts)
  local model_label = resolve_model_label(opts)
  local title = opts.title or format_title("Loom Edit", start_line, end_line, model_label)

  local anchor_win = opts.anchor_win
  if not anchor_win then
    if bufnr == vim.api.nvim_get_current_buf() then
      anchor_win = vim.api.nvim_get_current_win()
    else
      local win = vim.fn.bufwinid(bufnr)
      if win and win ~= -1 and vim.api.nvim_win_is_valid(win) then
        anchor_win = win
      end
    end
  end

  if not is_insert and start_line <= end_line then
    apply_selection_highlight(bufnr, start_line, end_line)
  else
    clear_selection_highlight(bufnr)
  end

  local ui_prompt = require("loom.ui.prompt")
  local ok_open, handle = pcall(ui_prompt.open, {
    title = title,
    default_text = opts.default_text,
    anchor_win = anchor_win,
    start_insert = opts.start_insert,
  }, function(text)
    clear_selection_highlight(bufnr)
    local trimmed = vim.trim(text or "")
    if trimmed == "" then
      return
    end
    M.run({
      bufnr = bufnr,
      start_line = start_line,
      end_line = end_line,
      prompt = trimmed,
      model = opts.model,
      provider = opts.provider,
      is_insert = is_insert,
      temperature = opts.temperature,
      max_tokens = opts.max_tokens,
      session_id = opts.session_id,
      on_accept = opts.on_accept,
      on_reject = opts.on_reject,
    })
  end, function()
    clear_selection_highlight(bufnr)
    if type(opts.on_cancel) == "function" then
      opts.on_cancel()
    end
  end)

  if not ok_open then
    clear_selection_highlight(bufnr)
    error(handle)
  end

  if type(handle) == "table" and type(handle.buf) == "number" and vim.api.nvim_buf_is_valid(handle.buf) then
    vim.api.nvim_create_autocmd("BufWipeout", {
      buffer = handle.buf,
      once = true,
      callback = function()
        clear_selection_highlight(bufnr)
      end,
    })
  end

  return handle
end

--- Run a live streaming inline edit against `opts.bufnr` for `[start_line, end_line]`.
---@param opts table { bufnr?, start_line, end_line, prompt, model?, provider?, is_insert?, previous_prompt?, previous_code?, temperature?, max_tokens?, session_id?, on_accept?, on_reject? }
---@return table|nil session
function M.run(opts)
  opts = opts or {}
  local bufnr = normalize_bufnr(opts.bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    vim.notify("loom: invalid buffer for inline edit", vim.log.levels.ERROR)
    return nil
  end
  if not vim.bo[bufnr].modifiable then
    vim.notify("loom: buffer is not modifiable", vim.log.levels.WARN)
    return nil
  end

  local prompt = type(opts.prompt) == "string" and vim.trim(opts.prompt) or ""
  if prompt == "" then
    vim.notify("loom: inline edit prompt cannot be empty", vim.log.levels.WARN)
    return nil
  end

  -- Clean up any existing diff session before collecting context from the buffer
  if diff.has_session(bufnr) then
    diff.reject(bufnr)
  end

  local start_line, end_line, is_insert = resolve_target_range(bufnr, opts)
  local ctx
  if is_insert then
    ctx = collect_insert_context(bufnr, start_line, opts)
  else
    ctx = context.get_range_context(bufnr, start_line, end_line, opts)
    start_line = ctx.start_line
    end_line = ctx.end_line
  end

  local messages = M._build_messages(ctx, prompt, {
    is_insert = is_insert,
    previous_prompt = opts.previous_prompt,
    previous_code = opts.previous_code,
  })

  local session_id = (type(opts.session_id) == "string" and opts.session_id ~= "")
      and opts.session_id
    or providers.new_session_id("edit")

  local session = diff.start_session(bufnr, {
    start_line = start_line,
    end_line = end_line,
    original_lines = ctx.selected_lines,
    prompt = prompt,
    on_accept = opts.on_accept,
    on_reject = opts.on_reject,
    on_refine = function()
      M.refine(bufnr)
    end,
  })
  session.model = opts.model
  session.provider = opts.provider
  session.is_insert = is_insert
  session.session_id = session_id

  local ui_status = load_optional("loom.ui.status")
  if ui_status and type(ui_status.show) == "function" then
    pcall(ui_status.show, bufnr, math.max(0, start_line - 1), {
      text = "Loom: generating...",
      spinner = true,
    })
  end

  local raw_acc = ""
  local received_code = false
  local finished = false

  local req = {
    role = "edit",
    messages = messages,
    session_id = session_id,
  }
  if opts.model ~= nil then
    req.model = opts.model
  end
  if opts.provider ~= nil then
    req.provider = opts.provider
  end
  if opts.temperature ~= nil then
    req.temperature = opts.temperature
  end
  if opts.max_tokens ~= nil then
    req.max_tokens = opts.max_tokens
  end

  local handle = providers.stream(req, {
    on_token = function(token)
      if type(token) ~= "string" or token == "" then
        return
      end
      run_on_main(function()
        if finished or diff.get_session(bufnr) ~= session or not vim.api.nvim_buf_is_valid(bufnr) then
          return
        end
        raw_acc = raw_acc .. token
        local cleaned = M._strip_code_fences(raw_acc)
        if cleaned ~= "" or received_code then
          received_code = true
          diff.update_lines(bufnr, split_lines_streaming(cleaned))
        end
      end)
    end,

    on_done = function(result)
      run_on_main(function()
        if finished or diff.get_session(bufnr) ~= session or not vim.api.nvim_buf_is_valid(bufnr) then
          return
        end
        finished = true

        if raw_acc == "" and type(result) == "table" and type(result.content) == "string" then
          raw_acc = result.content
        end

        local cleaned = M._strip_code_fences(raw_acc)
        diff.update_lines(bufnr, split_lines_final(cleaned))
        diff.finish_streaming(bufnr)
      end)
    end,

    on_error = function(err)
      run_on_main(function()
        if finished or diff.get_session(bufnr) ~= session then
          return
        end
        finished = true

        diff.reject(bufnr)
        if ui_status and type(ui_status.clear) == "function" then
          pcall(ui_status.clear, bufnr)
        end

        local msg = type(err) == "table" and (err.message or vim.inspect(err)) or tostring(err)
        vim.notify("loom: inline edit failed: " .. tostring(msg), vim.log.levels.ERROR)
      end)
    end,
  })

  if not finished and diff.get_session(bufnr) == session then
    diff.set_stream(bufnr, handle)
  end

  return diff.get_session(bufnr)
end

--- Accept the active inline edit in `bufnr` (defaults to current buffer).
---@param bufnr integer|nil
---@return boolean
function M.accept(bufnr)
  return diff.accept(bufnr)
end

--- Reject the active inline edit in `bufnr` (defaults to current buffer), restoring original lines.
---@param bufnr integer|nil
---@return boolean
function M.reject(bufnr)
  return diff.reject(bufnr)
end

--- Refine an active inline edit by capturing the current diff & previous prompt,
--- opening a floating refine prompt, and re-running cleanly against the original baseline.
---@param bufnr integer|table|nil
---@param opts table|nil { prompt?, default_text?, model?, provider?, start_insert?, on_cancel? }
---@return table|nil handle_or_session
function M.refine(bufnr, opts)
  if type(bufnr) == "table" and opts == nil then
    opts = bufnr
    bufnr = opts.bufnr
  end
  opts = opts or {}
  bufnr = normalize_bufnr(bufnr)

  local session = diff.get_session(bufnr)
  if not session then
    vim.notify("loom: no active inline edit to refine", vim.log.levels.WARN)
    return nil
  end

  local orig_start = session.start_line
  local orig_end = session.end_line
  local is_insert = session.is_insert == true or (orig_end == orig_start - 1)
  local prev_prompt = session.prompt
  local prev_code = table.concat(session.current_lines or {}, "\n")
  local model = opts.model ~= nil and opts.model or session.model
  local provider = opts.provider ~= nil and opts.provider or session.provider
  local session_id = (type(opts.session_id) == "string" and opts.session_id ~= "")
      and opts.session_id
    or session.session_id
  local on_accept = opts.on_accept ~= nil and opts.on_accept or session.on_accept
  local on_reject = opts.on_reject ~= nil and opts.on_reject or session.on_reject

  local function execute_refine(new_prompt)
    local trimmed = vim.trim(new_prompt or "")
    if trimmed == "" then
      return nil
    end
    -- The prompt may have been open for a while: use where the region is now.
    local current = diff.get_session(bufnr)
    if current == session then
      orig_start, orig_end = current.start_line, current.end_line
    end
    if current then
      diff.reject(bufnr)
      if current.region_lost then
        return nil -- the user was warned; the line numbers point at unrelated text now
      end
    end
    return M.run({
      bufnr = bufnr,
      start_line = orig_start,
      end_line = orig_end,
      is_insert = is_insert,
      prompt = trimmed,
      previous_prompt = prev_prompt,
      previous_code = prev_code,
      model = model,
      provider = provider,
      temperature = opts.temperature,
      max_tokens = opts.max_tokens,
      session_id = session_id,
      on_accept = on_accept,
      on_reject = on_reject,
    })
  end

  if type(opts.prompt) == "string" and vim.trim(opts.prompt) ~= "" then
    return execute_refine(opts.prompt)
  end

  local model_label = resolve_model_label({ model = model, provider = provider })
  local title = opts.title or format_title("Loom Refine", orig_start, orig_end, model_label)

  local anchor_win = opts.anchor_win
  if not anchor_win then
    if bufnr == vim.api.nvim_get_current_buf() then
      anchor_win = vim.api.nvim_get_current_win()
    else
      local win = vim.fn.bufwinid(bufnr)
      if win and win ~= -1 and vim.api.nvim_win_is_valid(win) then
        anchor_win = win
      end
    end
  end

  local ui_prompt = require("loom.ui.prompt")
  return ui_prompt.open({
    title = title,
    default_text = opts.default_text,
    anchor_win = anchor_win,
    start_insert = opts.start_insert,
  }, function(text)
    execute_refine(text)
  end, opts.on_cancel)
end

--- Return current inline edit status for `bufnr`: "idle" | "streaming" | "review".
---@param bufnr integer|nil
---@return string
function M.status(bufnr)
  local session = diff.get_session(bufnr)
  if session and (session.state == "streaming" or session.state == "review") then
    return session.state
  end
  return "idle"
end

local function clear_keymaps()
  for _, entry in ipairs(state.mapped_keys) do
    pcall(vim.keymap.del, entry.mode, entry.lhs)
  end
  state.mapped_keys = {}
end

--- Register normal-mode and visual-mode keymaps for inline prompt-to-edit.
---@param opts table|nil Optional overrides on top of `config.get().inline_edit`
function M.setup(opts)
  clear_keymaps()
  state.opts = type(opts) == "table" and vim.deepcopy(opts) or {}

  local cfg = get_cfg()
  local keymaps = type(cfg.keymaps) == "table" and cfg.keymaps or {}
  local lhs = keymaps.prompt

  if type(lhs) == "string" and lhs ~= "" then
    vim.keymap.set("n", lhs, function()
      M.open_prompt()
    end, {
      silent = true,
      desc = "Loom: inline edit current line",
    })
    state.mapped_keys[#state.mapped_keys + 1] = { mode = "n", lhs = lhs }

    vim.keymap.set("x", lhs, function()
      local bufnr = vim.api.nvim_get_current_buf()
      local l1 = vim.fn.line("v")
      local l2 = vim.fn.line(".")
      exit_visual_mode()
      M.open_prompt({
        bufnr = bufnr,
        start_line = math.min(l1, l2),
        end_line = math.max(l1, l2),
      })
    end, {
      silent = true,
      desc = "Loom: inline edit visual selection",
    })
    state.mapped_keys[#state.mapped_keys + 1] = { mode = "x", lhs = lhs }
  end
end

return M
