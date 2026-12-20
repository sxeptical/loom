local config = require("loom.config")
local context = require("loom.context")
local loop = require("loom.agent.loop")

local M = {}

local CHAT_BUF_NAME = "loom://chat"
local INPUT_BUF_NAME = "loom://input"
local DEFAULT_WIDTH = 50
local INPUT_HEIGHT = 4

local state = {
  opts = {},
  mapped_keys = {},
  chat_buf = nil,
  chat_win = nil,
  input_buf = nil,
  input_win = nil,
  origin_win = nil,
  pending_selection = nil,
  resetting = false,
  on_cancel_hook = nil,
}

local function run_on_main(fn)
  if vim.in_fast_event() then
    vim.schedule(fn)
  else
    fn()
  end
end

local function get_agent_cfg()
  local cfg = config.get()
  local agent_cfg = (type(cfg) == "table" and type(cfg.agent) == "table") and cfg.agent or {}
  if state.opts and next(state.opts) ~= nil then
    return vim.tbl_deep_extend("force", vim.deepcopy(agent_cfg), state.opts)
  end
  return agent_cfg
end

local function get_sidebar_width()
  local agent_cfg = get_agent_cfg()
  local raw = tonumber(agent_cfg.width) or DEFAULT_WIDTH
  local width = math.floor(raw)
  local max_cols = math.max(10, (vim.o.columns or 80) - 4)
  if width < 10 then
    width = 10
  end
  if width > max_cols then
    width = max_cols
  end
  return width
end

local function is_valid_win(win)
  return type(win) == "number" and vim.api.nvim_win_is_valid(win)
end

local function is_valid_buf(buf)
  return type(buf) == "number" and vim.api.nvim_buf_is_valid(buf)
end

local function normalize_bufnr(bufnr)
  if not bufnr or bufnr == 0 then
    return vim.api.nvim_get_current_buf()
  end
  return bufnr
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

local function format_selection_label(ctx)
  local path = (type(ctx.filepath) == "string" and ctx.filepath ~= "")
      and vim.fn.fnamemodify(ctx.filepath, ":.")
    or "[No Name]"
  return string.format("_Attached selection: %s L%d-L%d_", path, ctx.start_line, ctx.end_line)
end

local function format_selection_context(ctx)
  local filepath = (type(ctx.filepath) == "string" and ctx.filepath ~= "") and ctx.filepath or "unnamed"
  local filetype = (type(ctx.filetype) == "string" and ctx.filetype ~= "") and ctx.filetype or ""
  local parts = {}
  if filetype ~= "" then
    parts[#parts + 1] = string.format("File: %s (%s) L%d-L%d", filepath, filetype, ctx.start_line, ctx.end_line)
  else
    parts[#parts + 1] = string.format("File: %s L%d-L%d", filepath, ctx.start_line, ctx.end_line)
  end
  parts[#parts + 1] = string.format("```%s\n%s\n```", filetype, tostring(ctx.selected or ""))
  if type(ctx.diagnostics) == "table" and #ctx.diagnostics > 0 then
    local formatted_diags = context.format_diagnostics(ctx.diagnostics)
    if formatted_diags ~= "" then
      parts[#parts + 1] = "LSP Diagnostics:\n" .. formatted_diags
    end
  end
  return table.concat(parts, "\n\n")
end

local function stop_insert_if_needed()
  local ok_mode, info = pcall(vim.api.nvim_get_mode)
  if ok_mode and type(info) == "table" and type(info.mode) == "string" then
    local m = info.mode:sub(1, 1)
    if m == "i" or m == "R" then
      pcall(vim.cmd, "stopinsert")
    end
  end
end

local function find_named_scratch_buf(name)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) then
      local bname = vim.api.nvim_buf_get_name(buf)
      if bname == name or bname:sub(-#name) == name then
        if vim.bo[buf].buftype == "nofile" then
          return buf
        end
      end
    end
  end
  return nil
end

local function attach_chat_keymaps(buf)
  local kopts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "q", function()
    M.close()
  end, vim.tbl_extend("force", kopts, { desc = "Loom chat: close sidebar" }))

  vim.keymap.set("n", "R", function()
    M.reset()
  end, vim.tbl_extend("force", kopts, { desc = "Loom chat: reset session" }))

  vim.keymap.set("n", "<C-c>", function()
    M.stop()
  end, vim.tbl_extend("force", kopts, { desc = "Loom chat: stop generation" }))

  vim.keymap.set("n", "A", function()
    M.toggle_auto_approve()
  end, vim.tbl_extend("force", kopts, { desc = "Loom chat: toggle auto-approve mode" }))
end

local function attach_input_keymaps(buf)
  local kopts = { buffer = buf, silent = true, nowait = true }

  vim.keymap.set({ "n", "i" }, "<CR>", function()
    M.send()
  end, vim.tbl_extend("force", kopts, { desc = "Loom chat: send prompt" }))

  vim.keymap.set("i", "<C-j>", "<CR>", vim.tbl_extend("force", kopts, { desc = "Loom chat: insert newline" }))
  vim.keymap.set("i", "<S-CR>", "<CR>", vim.tbl_extend("force", kopts, { desc = "Loom chat: insert newline" }))

  vim.keymap.set({ "n", "i" }, "<C-c>", function()
    M.stop()
  end, vim.tbl_extend("force", kopts, { desc = "Loom chat: stop generation" }))

  vim.keymap.set("n", "q", function()
    M.close()
  end, vim.tbl_extend("force", kopts, { desc = "Loom chat: close sidebar" }))
end

local function ensure_chat_buf()
  if not is_valid_buf(state.chat_buf) then
    local existing = find_named_scratch_buf(CHAT_BUF_NAME)
    if existing then
      state.chat_buf = existing
    else
      local buf = vim.api.nvim_create_buf(false, true)
      pcall(vim.api.nvim_buf_set_name, buf, CHAT_BUF_NAME)
      state.chat_buf = buf
    end
  end

  local buf = state.chat_buf
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].buflisted = false
  vim.bo[buf].swapfile = false
  vim.bo[buf].undofile = false
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false

  attach_chat_keymaps(buf)
  return buf
end

local function ensure_input_buf()
  if not is_valid_buf(state.input_buf) then
    local existing = find_named_scratch_buf(INPUT_BUF_NAME)
    if existing then
      state.input_buf = existing
    else
      local buf = vim.api.nvim_create_buf(false, true)
      pcall(vim.api.nvim_buf_set_name, buf, INPUT_BUF_NAME)
      state.input_buf = buf
    end
  end

  local buf = state.input_buf
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].buflisted = false
  vim.bo[buf].swapfile = false
  vim.bo[buf].undofile = false
  vim.bo[buf].filetype = "loom-chat-input"
  vim.bo[buf].modifiable = true
  vim.bo[buf].modified = false

  attach_input_keymaps(buf)
  return buf
end

local function with_writable_chat(fn)
  local buf = state.chat_buf
  if not is_valid_buf(buf) then
    return nil
  end
  local prev_mod = vim.bo[buf].modifiable
  vim.bo[buf].modifiable = true
  local ok, res = pcall(fn, buf)
  if is_valid_buf(buf) then
    vim.bo[buf].modifiable = prev_mod
    vim.bo[buf].modified = false
  end
  if not ok then
    error(res)
  end
  return res
end

local function scroll_chat_bottom()
  if not is_valid_win(state.chat_win) or not is_valid_buf(state.chat_buf) then
    return
  end
  local count = vim.api.nvim_buf_line_count(state.chat_buf)
  if count > 0 then
    pcall(vim.api.nvim_win_set_cursor, state.chat_win, { count, 0 })
  end
end

local function is_chat_empty(buf)
  local count = vim.api.nvim_buf_line_count(buf)
  if count == 0 then
    return true
  end
  if count == 1 then
    local first = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ""
    return first == ""
  end
  return false
end

local function append_chat_block(lines, ensure_blank_before)
  if type(lines) ~= "table" or #lines == 0 then
    return nil
  end
  local start_row = with_writable_chat(function(buf)
    if is_chat_empty(buf) then
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      return 0
    end
    local count = vim.api.nvim_buf_line_count(buf)
    local last = vim.api.nvim_buf_get_lines(buf, count - 1, count, false)[1] or ""
    local to_add = {}
    local offset = 0
    if ensure_blank_before and last ~= "" then
      to_add[#to_add + 1] = ""
      offset = 1
    end
    for i = 1, #lines do
      to_add[#to_add + 1] = lines[i]
    end
    vim.api.nvim_buf_set_lines(buf, count, count, false, to_add)
    return count + offset
  end)
  scroll_chat_bottom()
  return start_row
end

local function append_stream_delta(delta)
  if type(delta) ~= "string" or delta == "" then
    return
  end
  local normalized = delta:gsub("\r\n", "\n"):gsub("\r", "\n")
  local parts = vim.split(normalized, "\n", { plain = true })

  with_writable_chat(function(buf)
    local count = vim.api.nvim_buf_line_count(buf)
    if count == 0 then
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, parts)
      return
    end
    local last_idx = count - 1
    local last_line = vim.api.nvim_buf_get_lines(buf, last_idx, count, false)[1] or ""
    local replacement = { last_line .. parts[1] }
    for i = 2, #parts do
      replacement[#replacement + 1] = parts[i]
    end
    vim.api.nvim_buf_set_lines(buf, last_idx, count, false, replacement)
  end)
  scroll_chat_bottom()
end

local function truncate_str(s, max_len)
  if type(s) ~= "string" then
    s = tostring(s or "")
  end
  if #s <= max_len then
    return s
  end
  return s:sub(1, math.max(1, max_len - 3)) .. "..."
end

local function format_tool_args(tc)
  if type(tc) ~= "table" then
    return ""
  end
  local args = tc.arguments
  if type(args) == "string" and args ~= "" then
    local ok, decoded = pcall(vim.json.decode, args)
    if ok and type(decoded) == "table" then
      args = decoded
    end
  elseif type(args) ~= "table" and type(tc.raw_arguments) == "string" and tc.raw_arguments ~= "" then
    local ok, decoded = pcall(vim.json.decode, tc.raw_arguments)
    if ok and type(decoded) == "table" then
      args = decoded
    end
  end

  if type(args) ~= "table" or next(args) == nil then
    return ""
  end

  local keys = {}
  for k in pairs(args) do
    keys[#keys + 1] = tostring(k)
  end
  table.sort(keys)

  local parts = {}
  for _, k in ipairs(keys) do
    local v = args[k]
    local val_str
    if type(v) == "string" then
      local single = v:gsub("\r\n", "\\n"):gsub("\n", "\\n")
      val_str = string.format("%q", truncate_str(single, 32))
    elseif type(v) == "number" or type(v) == "boolean" then
      val_str = tostring(v)
    elseif type(v) == "table" then
      local ok_enc, enc = pcall(vim.json.encode, v)
      val_str = truncate_str(ok_enc and enc or "{...}", 32)
    else
      val_str = tostring(v)
    end
    parts[#parts + 1] = k .. "=" .. val_str
  end

  return truncate_str(table.concat(parts, ", "), 80)
end

local function format_tool_summary(result_str, is_err)
  local text = type(result_str) == "string" and result_str or tostring(result_str or "")
  text = text:gsub("\r\n", "\n"):gsub("\r", "\n")

  local first_line = ""
  for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
    local trimmed = vim.trim(line)
    if trimmed ~= "" then
      first_line = trimmed
      break
    end
  end

  if first_line == "" then
    return is_err and "error" or "ok"
  end

  local summary = truncate_str(first_line, 80)
  if is_err and not summary:lower():find("error", 1, true) then
    summary = "error: " .. summary
  end
  return summary
end

local function apply_sidebar_win_opts(chat_win, input_win)
  vim.wo[chat_win].wrap = true
  vim.wo[chat_win].linebreak = true
  vim.wo[chat_win].number = false
  vim.wo[chat_win].relativenumber = false
  vim.wo[chat_win].signcolumn = "no"
  vim.wo[chat_win].foldcolumn = "0"
  vim.wo[chat_win].winfixwidth = true
  vim.wo[chat_win].cursorline = false
  vim.wo[chat_win].spell = false

  vim.wo[input_win].wrap = true
  vim.wo[input_win].linebreak = true
  vim.wo[input_win].number = false
  vim.wo[input_win].relativenumber = false
  vim.wo[input_win].signcolumn = "no"
  vim.wo[input_win].foldcolumn = "0"
  vim.wo[input_win].winfixwidth = true
  vim.wo[input_win].winfixheight = true
  vim.wo[input_win].cursorline = false
  vim.wo[input_win].spell = false
end

--- Return the recorded editor window from before the sidebar opened, if still valid.
---@return integer|nil
function M.get_origin_win()
  if is_valid_win(state.origin_win) then
    return state.origin_win
  end
  return nil
end

--- Return true if the 2-pane agent sidebar is currently open.
---@return boolean
function M.is_open()
  return is_valid_win(state.chat_win) and is_valid_win(state.input_win)
end

--- Open the right-side 2-pane agent sidebar (or focus the input pane if already open).
---@return table { chat_buf, chat_win, input_buf, input_win }
function M.open()
  if M.is_open() then
    pcall(vim.api.nvim_set_current_win, state.input_win)
    return {
      chat_buf = state.chat_buf,
      chat_win = state.chat_win,
      input_buf = state.input_buf,
      input_win = state.input_win,
    }
  end

  -- Clean up any partially orphaned pane before creating a fresh 2-pane split.
  if is_valid_win(state.input_win) then
    pcall(vim.api.nvim_win_close, state.input_win, true)
  end
  if is_valid_win(state.chat_win) then
    pcall(vim.api.nvim_win_close, state.chat_win, true)
  end
  state.chat_win = nil
  state.input_win = nil

  local cur_win = vim.api.nvim_get_current_win()
  if is_valid_win(cur_win) then
    state.origin_win = cur_win
  end

  local chat_buf = ensure_chat_buf()
  local input_buf = ensure_input_buf()
  local width = get_sidebar_width()

  vim.cmd("botright " .. tostring(width) .. "vsplit")
  local chat_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(chat_win, chat_buf)

  vim.cmd("belowright " .. tostring(INPUT_HEIGHT) .. "split")
  local input_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(input_win, input_buf)

  apply_sidebar_win_opts(chat_win, input_win)
  pcall(vim.api.nvim_win_set_width, chat_win, width)
  pcall(vim.api.nvim_win_set_height, input_win, INPUT_HEIGHT)

  state.chat_win = chat_win
  state.input_win = input_win

  scroll_chat_bottom()
  pcall(vim.api.nvim_set_current_win, input_win)

  return {
    chat_buf = chat_buf,
    chat_win = chat_win,
    input_buf = input_buf,
    input_win = input_win,
  }
end

--- Close the sidebar windows while keeping conversation history and transcript intact.
function M.close()
  local cur_win = vim.api.nvim_get_current_win()
  if cur_win == state.input_win or cur_win == state.chat_win then
    stop_insert_if_needed()
  end

  local input_win = state.input_win
  local chat_win = state.chat_win
  state.input_win = nil
  state.chat_win = nil

  if is_valid_win(input_win) then
    pcall(vim.api.nvim_win_close, input_win, true)
  end
  if is_valid_win(chat_win) then
    pcall(vim.api.nvim_win_close, chat_win, true)
  end

  if is_valid_win(state.origin_win) then
    pcall(vim.api.nvim_set_current_win, state.origin_win)
  end
end

--- Toggle the agent sidebar open or closed.
function M.toggle()
  if M.is_open() then
    M.close()
  else
    M.open()
  end
end

--- Capture a line range or active visual selection, open the agent sidebar,
--- attach the selection context for the next prompt, and optionally send `opts.prompt`.
---@param opts table|nil { bufnr?, start_line?, end_line?, prompt? }
---@return table|nil sidebar_info
function M.open_with_selection(opts)
  opts = opts or {}
  local bufnr = normalize_bufnr(opts.bufnr)
  if not is_valid_buf(bufnr) then
    return nil
  end

  local start_line = opts.start_line
  local end_line = opts.end_line
  local in_visual = is_visual_mode()

  if start_line == nil and bufnr == vim.api.nvim_get_current_buf() and in_visual then
    local l1 = vim.fn.line("v")
    local l2 = vim.fn.line(".")
    start_line = math.min(l1, l2)
    end_line = math.max(l1, l2)
  end

  if in_visual then
    exit_visual_mode()
  end

  if start_line == nil then
    local cur_line = 1
    if bufnr == vim.api.nvim_get_current_buf() then
      cur_line = vim.api.nvim_win_get_cursor(0)[1]
    else
      local win = vim.fn.bufwinid(bufnr)
      if is_valid_win(win) then
        cur_line = vim.api.nvim_win_get_cursor(win)[1]
      end
    end
    start_line = cur_line
    end_line = cur_line
  elseif end_line == nil then
    end_line = start_line
  end

  local cur_win = vim.api.nvim_get_current_win()
  if is_valid_win(cur_win) and cur_win ~= state.chat_win and cur_win ~= state.input_win then
    state.origin_win = cur_win
  end

  local ctx = context.get_range_context(bufnr, start_line, end_line)
  local info = M.open()
  state.pending_selection = ctx

  append_chat_block({ format_selection_label(ctx) }, true)

  local prompt = type(opts.prompt) == "string" and vim.trim(opts.prompt) or ""
  if prompt ~= "" then
    M.send(prompt)
  end

  if type(info) == "table" then
    info.selection = ctx
  end
  return info
end

--- Send a prompt (or the trimmed contents of `input_buf`) through `loop.default()`.
--- Opens the sidebar if closed, streams assistant output and tool logs into `chat_buf`.
---@param prompt string|nil
---@return boolean sent
function M.send(prompt)
  local from_input_buf = prompt == nil
  local text

  if from_input_buf then
    if not is_valid_buf(state.input_buf) then
      return false
    end
    local lines = vim.api.nvim_buf_get_lines(state.input_buf, 0, -1, false)
    text = vim.trim(table.concat(lines, "\n"))
  else
    if type(prompt) ~= "string" then
      return false
    end
    text = vim.trim(prompt)
  end

  if text == "" then
    return false
  end

  if not M.is_open() then
    M.open()
  end

  local session = loop.default()
  if session.status() ~= "idle" then
    vim.notify("loom: agent is already running", vim.log.levels.WARN)
    return false
  end

  if from_input_buf and is_valid_buf(state.input_buf) then
    vim.api.nvim_buf_set_lines(state.input_buf, 0, -1, false, { "" })
    if is_valid_win(state.input_win) then
      pcall(vim.api.nvim_win_set_cursor, state.input_win, { 1, 0 })
    end
  end

  local pending = state.pending_selection
  state.pending_selection = nil
  local payload = pending and (format_selection_context(pending) .. "\n\n" .. text) or text

  -- Append user turn to transcript
  local user_lines = { "## You" }
  local normalized_prompt = text:gsub("\r\n", "\n"):gsub("\r", "\n")
  for _, line in ipairs(vim.split(normalized_prompt, "\n", { plain = true })) do
    user_lines[#user_lines + 1] = line
  end
  append_chat_block(user_lines, true)

  local assistant_header_written = false
  local streaming_active_line = false
  local has_streamed_tokens = false
  local pending_tool_row = nil

  local function ensure_streaming_slot()
    if not assistant_header_written then
      append_chat_block({ "## Loom", "" }, true)
      assistant_header_written = true
      streaming_active_line = true
    elseif not streaming_active_line then
      append_chat_block({ "" }, true)
      streaming_active_line = true
    end
  end

  local ok = session.send(payload, {
    on_token = function(delta)
      run_on_main(function()
        if type(delta) ~= "string" or delta == "" then
          return
        end
        has_streamed_tokens = true
        ensure_streaming_slot()
        append_stream_delta(delta)
      end)
    end,

    on_tool_start = function(tc)
      run_on_main(function()
        streaming_active_line = false
        local name = (type(tc) == "table" and tc.name) or "tool"
        local args_str = format_tool_args(tc)
        local line = string.format("> Tool: %s(%s) ...", name, args_str)
        pending_tool_row = append_chat_block({ line }, true)
      end)
    end,

    on_tool_end = function(tc, result_str, is_err)
      run_on_main(function()
        streaming_active_line = false
        has_streamed_tokens = false
        local name = (type(tc) == "table" and tc.name) or "tool"
        local args_str = format_tool_args(tc)
        local summary = format_tool_summary(result_str, is_err)
        local line = string.format("> Tool: %s(%s) -> %s", name, args_str, summary)

        local replaced = false
        if type(pending_tool_row) == "number" and is_valid_buf(state.chat_buf) then
          local row = pending_tool_row
          pending_tool_row = nil
          with_writable_chat(function(buf)
            local count = vim.api.nvim_buf_line_count(buf)
            if row >= 0 and row < count then
              local existing = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
              if existing:sub(1, 8) == "> Tool: " then
                vim.api.nvim_buf_set_lines(buf, row, row + 1, false, { line })
                replaced = true
              end
            end
          end)
        end

        if replaced then
          scroll_chat_bottom()
        else
          append_chat_block({ line }, true)
        end
      end)
    end,

    on_done = function(res)
      run_on_main(function()
        if not has_streamed_tokens and type(res) == "table" and type(res.content) == "string" and res.content ~= "" then
          ensure_streaming_slot()
          append_stream_delta(res.content)
        end
        streaming_active_line = false
        scroll_chat_bottom()
      end)
    end,

    on_error = function(err)
      run_on_main(function()
        streaming_active_line = false
        local msg = type(err) == "table" and (err.message or vim.inspect(err)) or tostring(err)
        append_chat_block({ "> Error: " .. tostring(msg) }, true)
      end)
    end,

    on_cancel = function()
      run_on_main(function()
        streaming_active_line = false
        if state.resetting then
          return
        end
        if is_valid_buf(state.chat_buf) then
          append_chat_block({ "_Stopped._" }, true)
        end
        if type(state.on_cancel_hook) == "function" then
          state.on_cancel_hook()
        end
      end)
    end,
  })

  return ok
end

--- Toggle agent auto-approve mode and append a status note to the chat transcript.
---@return boolean enabled
function M.toggle_auto_approve()
  local enabled = config.set_auto_approve(not config.is_auto_approve())
  if is_valid_buf(state.chat_buf) then
    local note = enabled and "_Auto mode: ON (commands & edits auto-approved)_" or "_Auto mode: OFF_"
    append_chat_block({ note }, true)
  end
  return enabled
end

--- Stop the active agent run and append a `_Stopped._` note to the transcript.
function M.stop()
  local cancel_noted = false
  state.on_cancel_hook = function()
    cancel_noted = true
  end

  loop.stop()
  state.on_cancel_hook = nil

  if not cancel_noted and is_valid_buf(state.chat_buf) then
    append_chat_block({ "_Stopped._" }, true)
  end
end

--- Reset the agent loop session and clear the transcript buffer.
function M.reset()
  state.pending_selection = nil
  state.resetting = true
  local ok, err = pcall(loop.reset)
  state.resetting = false

  if is_valid_buf(state.chat_buf) then
    with_writable_chat(function(buf)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
    end)
    scroll_chat_bottom()
  end

  if not ok then
    error(err)
  end
end

--- Return current sidebar and agent state snapshot.
---@return table { open, chat_buf, chat_win, input_buf, input_win, status }
function M.get_state()
  return {
    open = M.is_open(),
    chat_buf = is_valid_buf(state.chat_buf) and state.chat_buf or nil,
    chat_win = is_valid_win(state.chat_win) and state.chat_win or nil,
    input_buf = is_valid_buf(state.input_buf) and state.input_buf or nil,
    input_win = is_valid_win(state.input_win) and state.input_win or nil,
    pending_selection = state.pending_selection,
    status = loop.status(),
  }
end

local function clear_keymaps()
  for _, entry in ipairs(state.mapped_keys) do
    pcall(vim.keymap.del, entry.mode, entry.lhs)
  end
  state.mapped_keys = {}
end

--- Register normal-mode and visual-mode keymaps for the agent chat sidebar.
---@param opts table|nil Optional overrides on top of `config.get().agent`
function M.setup(opts)
  clear_keymaps()
  state.opts = type(opts) == "table" and vim.deepcopy(opts) or {}

  local agent_cfg = get_agent_cfg()
  local keymaps = type(agent_cfg.keymaps) == "table" and agent_cfg.keymaps or {}
  local lhs = keymaps.toggle
  if lhs == nil then
    lhs = "<leader>ac"
  end

  if type(lhs) == "string" and lhs ~= "" then
    vim.keymap.set("n", lhs, function()
      M.toggle()
    end, {
      silent = true,
      desc = "Loom: toggle agent chat sidebar",
    })
    state.mapped_keys[#state.mapped_keys + 1] = { mode = "n", lhs = lhs }

    vim.keymap.set("x", lhs, function()
      local bufnr = vim.api.nvim_get_current_buf()
      local l1 = vim.fn.line("v")
      local l2 = vim.fn.line(".")
      exit_visual_mode()
      M.open_with_selection({
        bufnr = bufnr,
        start_line = math.min(l1, l2),
        end_line = math.max(l1, l2),
      })
    end, {
      silent = true,
      desc = "Loom: open agent chat with visual selection",
    })
    state.mapped_keys[#state.mapped_keys + 1] = { mode = "x", lhs = lhs }
  end
end

return M
