local config = require("loom.config")
local context = require("loom.context")
local loop = require("loom.agent.loop")

local M = {}

local uv = vim.uv or vim.loop

local CHAT_BUF_NAME = "loom://chat"
local INPUT_BUF_NAME = "loom://input"
local DEFAULT_WIDTH = 50
local INPUT_HEIGHT = 4

local CHAT_UI_NS = vim.api.nvim_create_namespace("loom_chat_ui")
local INPUT_UI_NS = vim.api.nvim_create_namespace("loom_chat_input")
local SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local SPINNER_INTERVAL_MS = 100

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
  welcome_extmark_id = nil,
  spinner_extmark_id = nil,
  spinner_timer = nil,
  spinner_idx = 1,
  activity = nil,
  user_turn_count = 0,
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

  for _, key in ipairs({ "i", "a", "I", "o", "O", "<CR>" }) do
    vim.keymap.set("n", key, function()
      M.focus_input(true)
    end, vim.tbl_extend("force", kopts, { desc = "Loom chat: focus prompt input" }))
  end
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

local function truncate_str(s, max_len)
  if type(s) ~= "string" then
    s = tostring(s or "")
  end
  if #s <= max_len then
    return s
  end
  return s:sub(1, math.max(1, max_len - 3)) .. "..."
end

local function escape_statusline(s)
  return tostring(s or ""):gsub("%%", "%%%%")
end

local function is_buf_empty(buf)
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

local function get_provider_model_labels()
  local provider = config.get_provider()
  local pname = (type(provider) == "table" and type(provider.name) == "string" and provider.name ~= "")
      and provider.name
    or "loom"
  local model = (type(provider) == "table" and type(provider.model) == "string" and provider.model ~= "")
      and provider.model
    or "default"
  return pname, model
end

local function get_active_context_labels()
  local file_label = nil
  local ok_buf, editor_buf = pcall(context.resolve_editor_buf, state.origin_win)
  if ok_buf and is_valid_buf(editor_buf) then
    local name = vim.api.nvim_buf_get_name(editor_buf)
    if type(name) == "string" and name ~= "" then
      local tail = vim.fn.fnamemodify(name, ":t")
      if tail ~= "" then
        file_label = tail
      end
    end
  end

  local project_label = nil
  local ok_root, root = pcall(context.detect_workspace_root, ok_buf and editor_buf or nil, {
    origin_win = state.origin_win,
  })
  if ok_root and type(root) == "string" and root ~= "" then
    local tail = vim.fn.fnamemodify(root, ":t")
    project_label = (tail ~= "") and tail or root
  end

  return file_label, project_label
end

local function build_chat_winbar()
  local _, model_name = get_provider_model_labels()
  local file_label, project_label = get_active_context_labels()

  local model_part = escape_statusline(truncate_str(model_name, 28))
  local mode_badge = config.is_auto_approve()
      and "%#LoomChatAutoBadge#[AUTO]%*"
    or "%#Comment#[ASK]%*"

  local ctx_target = file_label or project_label or ""
  local ctx_part = ""
  if ctx_target ~= "" then
    ctx_part = "  %#Comment#" .. escape_statusline(truncate_str(ctx_target, 24)) .. "%*"
  end

  local activity_part = ""
  if type(state.activity) == "table" then
    if state.activity.kind == "tool" then
      local tname = (type(state.activity.name) == "string" and state.activity.name ~= "")
          and truncate_str(state.activity.name, 16)
        or "tool"
      activity_part = "  %#LoomChatAutoBadge#⚙ " .. escape_statusline(tname) .. "%*"
    else
      local frame = SPINNER_FRAMES[state.spinner_idx] or SPINNER_FRAMES[1]
      activity_part = "  %#LoomChatAssistant#" .. frame .. " thinking%*"
    end
  end

  return string.format(
    " %%#LoomChatWinbar#✦ Loom%%* · %s  %s%s%s ",
    model_part,
    mode_badge,
    ctx_part,
    activity_part
  )
end

local function build_input_winbar()
  local sel_part = ""
  if type(state.pending_selection) == "table" then
    local s = tonumber(state.pending_selection.start_line) or 1
    local e = tonumber(state.pending_selection.end_line) or s
    sel_part = string.format(" %%#LoomChatAutoBadge#[L%d-L%d]%%*", s, e)
  end
  return string.format(
    " %%#LoomChatWinbar#❯ Prompt%%*%s  %%#Comment#(<CR> send · <C-j> newline · A auto · R reset · q close)%%* ",
    sel_part
  )
end

local function refresh_winbars()
  if is_valid_win(state.chat_win) then
    pcall(function()
      vim.wo[state.chat_win].winbar = build_chat_winbar()
    end)
  end
  if is_valid_win(state.input_win) then
    pcall(function()
      vim.wo[state.input_win].winbar = build_input_winbar()
    end)
  end
end

local function clear_welcome()
  if state.welcome_extmark_id and is_valid_buf(state.chat_buf) then
    pcall(vim.api.nvim_buf_del_extmark, state.chat_buf, CHAT_UI_NS, state.welcome_extmark_id)
  end
  state.welcome_extmark_id = nil
end

local function render_welcome()
  if not is_valid_buf(state.chat_buf) then
    return
  end
  if not is_buf_empty(state.chat_buf) then
    clear_welcome()
    return
  end
  clear_welcome()

  local pname, model_name = get_provider_model_labels()
  local file_label, project_label = get_active_context_labels()
  local div_w = math.max(20, math.min(38, get_sidebar_width() - 6))

  local virt_lines = {
    { { "", "LoomChatNormal" } },
    {
      { "  ✦ Loom", "LoomChatWinbar" },
      { string.format("  ·  %s / %s", pname, model_name), "Comment" },
    },
    { { "  " .. string.rep("─", div_w), "LoomChatDivider" } },
    {
      { "  Workspace: ", "Comment" },
      { (project_label and project_label ~= "") and project_label or ".", "LoomChatUser" },
    },
  }
  if file_label and file_label ~= "" then
    virt_lines[#virt_lines + 1] = {
      { "  Active:    ", "Comment" },
      { file_label, "LoomChatAssistant" },
    }
  end
  virt_lines[#virt_lines + 1] = { { "", "LoomChatNormal" } }
  virt_lines[#virt_lines + 1] = { { "  Shortcuts", "LoomChatWinbar" } }
  virt_lines[#virt_lines + 1] = {
    { "  <CR>", "LoomChatUser" },
    { " send  ·  ", "Comment" },
    { "<C-j>", "LoomChatUser" },
    { " newline", "Comment" },
  }
  virt_lines[#virt_lines + 1] = {
    { "  A", "LoomChatUser" },
    { " auto mode  ·  ", "Comment" },
    { "R", "LoomChatUser" },
    { " reset  ·  ", "Comment" },
    { "q", "LoomChatUser" },
    { " close", "Comment" },
  }

  local ok, id = pcall(vim.api.nvim_buf_set_extmark, state.chat_buf, CHAT_UI_NS, 0, 0, {
    virt_lines = virt_lines,
    virt_lines_above = false,
  })
  if ok then
    state.welcome_extmark_id = id
  end
end

local function update_input_placeholder()
  if not is_valid_buf(state.input_buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(state.input_buf, INPUT_UI_NS, 0, -1)
  if not is_buf_empty(state.input_buf) then
    return
  end
  local file_label = get_active_context_labels()
  local text = (file_label and file_label ~= "")
      and ("Ask Loom about " .. file_label .. "...")
    or "Ask Loom anything..."
  pcall(vim.api.nvim_buf_set_extmark, state.input_buf, INPUT_UI_NS, 0, 0, {
    virt_text = { { text, "LoomChatPlaceholder" } },
    virt_text_pos = "overlay",
    hl_mode = "combine",
  })
end

local function clear_spinner_extmark()
  if state.spinner_extmark_id and is_valid_buf(state.chat_buf) then
    pcall(vim.api.nvim_buf_del_extmark, state.chat_buf, CHAT_UI_NS, state.spinner_extmark_id)
  end
  state.spinner_extmark_id = nil
end

local function render_activity_extmark()
  clear_spinner_extmark()
  if type(state.activity) ~= "table" or not is_valid_buf(state.chat_buf) then
    return
  end
  local last_row = math.max(0, vim.api.nvim_buf_line_count(state.chat_buf) - 1)
  local virt_lines
  if state.activity.kind == "tool" then
    local label = string.format("⚙ Running %s...", tostring(state.activity.name or "tool"))
    virt_lines = { { { label, "LoomChatAutoBadge" } } }
  else
    local frame = SPINNER_FRAMES[state.spinner_idx] or SPINNER_FRAMES[1]
    virt_lines = { { { frame .. " Loom is thinking...", "LoomChatAssistant" } } }
  end
  local ok, id = pcall(vim.api.nvim_buf_set_extmark, state.chat_buf, CHAT_UI_NS, last_row, 0, {
    virt_lines = virt_lines,
    virt_lines_above = false,
  })
  if ok then
    state.spinner_extmark_id = id
  end
end

local function stop_spinner_timer()
  local timer = state.spinner_timer
  state.spinner_timer = nil
  if timer then
    pcall(timer.stop, timer)
    if type(timer.is_closing) == "function" then
      local ok_closing, closing = pcall(timer.is_closing, timer)
      if not (ok_closing and closing) then
        pcall(timer.close, timer)
      end
    else
      pcall(timer.close, timer)
    end
  end
end

local function stop_activity()
  state.activity = nil
  stop_spinner_timer()
  clear_spinner_extmark()
  refresh_winbars()
end

local function start_activity(kind, tool_name)
  state.activity = { kind = kind or "thinking", name = tool_name }
  render_activity_extmark()
  refresh_winbars()

  if not state.spinner_timer and uv and type(uv.new_timer) == "function" then
    local timer = uv.new_timer()
    if timer then
      state.spinner_timer = timer
      timer:start(
        SPINNER_INTERVAL_MS,
        SPINNER_INTERVAL_MS,
        vim.schedule_wrap(function()
          if state.spinner_timer ~= timer or type(state.activity) ~= "table" or not is_valid_buf(state.chat_buf) then
            stop_activity()
            return
          end
          state.spinner_idx = (state.spinner_idx % #SPINNER_FRAMES) + 1
          render_activity_extmark()
          refresh_winbars()
        end)
      )
    end
  end
end

local function style_chat_line(row, kind, opts)
  if type(row) ~= "number" or not is_valid_buf(state.chat_buf) then
    return nil
  end
  opts = opts or {}
  if type(opts.prev_extmark_id) == "number" then
    pcall(vim.api.nvim_buf_del_extmark, state.chat_buf, CHAT_UI_NS, opts.prev_extmark_id)
  end

  local count = vim.api.nvim_buf_line_count(state.chat_buf)
  if row < 0 or row >= count then
    return nil
  end

  local ext_opts = nil
  if kind == "user" then
    ext_opts = {
      line_hl_group = "LoomChatUser",
      virt_text = { { " ❯", "LoomChatUser" } },
      virt_text_pos = "eol",
    }
    if opts.divider then
      local div_w = math.max(16, get_sidebar_width() - 4)
      ext_opts.virt_lines = { { { string.rep("─", div_w), "LoomChatDivider" } } }
      ext_opts.virt_lines_above = true
    end
  elseif kind == "assistant" then
    ext_opts = {
      line_hl_group = "LoomChatAssistant",
      virt_text = { { " ✦", "LoomChatAssistant" } },
      virt_text_pos = "eol",
    }
  elseif kind == "tool_start" then
    ext_opts = {
      line_hl_group = "LoomChatTool",
      virt_text = { { " ⚙", "LoomChatAutoBadge" } },
      virt_text_pos = "eol",
    }
  elseif kind == "tool_ok" then
    ext_opts = {
      line_hl_group = "LoomChatTool",
      virt_text = { { " ✓", "LoomChatToolOk" } },
      virt_text_pos = "eol",
    }
  elseif kind == "tool_err" then
    ext_opts = {
      line_hl_group = "LoomChatTool",
      virt_text = { { " ✗", "LoomChatToolErr" } },
      virt_text_pos = "eol",
    }
  elseif kind == "error" then
    ext_opts = {
      line_hl_group = "LoomChatToolErr",
      virt_text = { { " ✗", "LoomChatToolErr" } },
      virt_text_pos = "eol",
    }
  elseif kind == "note" then
    ext_opts = {
      line_hl_group = "Comment",
    }
  end

  if not ext_opts then
    return nil
  end
  local ok, id = pcall(vim.api.nvim_buf_set_extmark, state.chat_buf, CHAT_UI_NS, row, 0, ext_opts)
  return ok and id or nil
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

  local group = vim.api.nvim_create_augroup("LoomChatLifecycle_" .. buf, { clear = true })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = buf,
    callback = function()
      stop_activity()
      state.welcome_extmark_id = nil
      state.spinner_extmark_id = nil
    end,
  })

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

  local group = vim.api.nvim_create_augroup("LoomChatInputPlaceholder_" .. buf, { clear = true })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = group,
    buffer = buf,
    callback = function()
      update_input_placeholder()
    end,
  })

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
  return is_buf_empty(buf)
end

local function append_chat_block(lines, ensure_blank_before)
  if type(lines) ~= "table" or #lines == 0 then
    return nil
  end
  -- nvim_buf_set_lines throws on embedded newlines, which provider errors often contain.
  local text = table.concat(lines, "\n"):gsub("\r\n?", "\n")
  lines = vim.split(text, "\n", { plain = true })
  clear_welcome()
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
  if type(state.activity) == "table" then
    render_activity_extmark()
  end
  scroll_chat_bottom()
  return start_row
end

local function append_stream_delta(delta)
  if type(delta) ~= "string" or delta == "" then
    return
  end
  clear_welcome()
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
  if type(state.activity) == "table" then
    render_activity_extmark()
  end
  scroll_chat_bottom()
end

--- Format a tool log entry, which must stay on one row so it can be replaced when the tool ends.
local function format_tool_line(name, args_str, suffix)
  return (string.format("> Tool: %s(%s) %s", name, args_str, suffix):gsub("[\r\n]+", " "))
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
  local winhl = "Normal:LoomChatNormal,NormalNC:LoomChatNormal"

  vim.wo[chat_win].wrap = true
  vim.wo[chat_win].linebreak = true
  vim.wo[chat_win].number = false
  vim.wo[chat_win].relativenumber = false
  vim.wo[chat_win].signcolumn = "no"
  vim.wo[chat_win].foldcolumn = "0"
  vim.wo[chat_win].winfixwidth = true
  vim.wo[chat_win].cursorline = false
  vim.wo[chat_win].spell = false
  vim.wo[chat_win].fillchars = "eob: "
  vim.wo[chat_win].statuscolumn = " "
  vim.wo[chat_win].winhighlight = winhl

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
  vim.wo[input_win].fillchars = "eob: "
  vim.wo[input_win].statuscolumn = " "
  vim.wo[input_win].winhighlight = winhl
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

--- Refresh winbars, welcome card (when empty), and input placeholder.
function M.refresh_ui()
  refresh_winbars()
  if is_valid_buf(state.chat_buf) and is_chat_empty(state.chat_buf) then
    render_welcome()
  end
  update_input_placeholder()
end

--- Focus the chat input pane (opening the sidebar if needed) and optionally enter Insert mode.
---@param start_insert boolean|nil Defaults to true
---@return boolean focused
function M.focus_input(start_insert)
  if not M.is_open() then
    M.open()
  end
  if not is_valid_win(state.input_win) then
    return false
  end
  pcall(vim.api.nvim_set_current_win, state.input_win)
  if start_insert ~= false then
    pcall(vim.cmd, "startinsert!")
  end
  return true
end

--- Open the right-side 2-pane agent sidebar (or focus the input pane if already open).
---@return table { chat_buf, chat_win, input_buf, input_win }
function M.open()
  if M.is_open() then
    M.refresh_ui()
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

  local st = loop.status()
  if st == "tool" then
    start_activity("tool")
  elseif st == "running" then
    start_activity("thinking")
  end

  M.refresh_ui()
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
  stop_activity()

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

  local sel_row = append_chat_block({ format_selection_label(ctx) }, true)
  style_chat_line(sel_row, "note")
  refresh_winbars()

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
    update_input_placeholder()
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
  state.user_turn_count = state.user_turn_count + 1
  local user_row = append_chat_block(user_lines, true)
  style_chat_line(user_row, "user", { divider = state.user_turn_count > 1 })

  local assistant_header_written = false
  local streaming_active_line = false
  local has_streamed_tokens = false
  local pending_tool_row = nil
  local pending_tool_extmark_id = nil

  local function ensure_streaming_slot()
    if not assistant_header_written then
      local asst_row = append_chat_block({ "## Loom", "" }, true)
      style_chat_line(asst_row, "assistant")
      assistant_header_written = true
      streaming_active_line = true
    elseif not streaming_active_line then
      append_chat_block({ "" }, true)
      streaming_active_line = true
    end
  end

  start_activity("thinking")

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
        local line = format_tool_line(name, args_str, "...")
        pending_tool_row = append_chat_block({ line }, true)
        pending_tool_extmark_id = style_chat_line(pending_tool_row, "tool_start")
        start_activity("tool", name)
      end)
    end,

    on_tool_end = function(tc, result_str, is_err)
      run_on_main(function()
        streaming_active_line = false
        has_streamed_tokens = false
        local name = (type(tc) == "table" and tc.name) or "tool"
        local args_str = format_tool_args(tc)
        local summary = format_tool_summary(result_str, is_err)
        local line = format_tool_line(name, args_str, "-> " .. summary)

        local replaced = false
        local styled_row = nil
        local prev_ext = pending_tool_extmark_id
        pending_tool_extmark_id = nil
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
                styled_row = row
              end
            end
          end)
        end

        if replaced then
          style_chat_line(styled_row, is_err and "tool_err" or "tool_ok", { prev_extmark_id = prev_ext })
          scroll_chat_bottom()
        else
          local new_row = append_chat_block({ line }, true)
          style_chat_line(new_row, is_err and "tool_err" or "tool_ok")
        end
        if state.activity ~= nil then
          start_activity("thinking")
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
        stop_activity()
        if type(res) == "table" and res.turn_limit then
          local note = string.format(
            '_Paused: reached the limit of %d turns. Send "continue" to keep going, or raise agent.max_turns._',
            res.turn_limit
          )
          style_chat_line(append_chat_block({ note }, true), "note")
        end
        scroll_chat_bottom()
      end)
    end,

    on_error = function(err)
      run_on_main(function()
        streaming_active_line = false
        stop_activity()
        local msg = type(err) == "table" and (err.message or vim.inspect(err)) or tostring(err)
        local err_row = append_chat_block({ "> Error: " .. tostring(msg) }, true)
        style_chat_line(err_row, "error")
      end)
    end,

    on_cancel = function()
      run_on_main(function()
        streaming_active_line = false
        stop_activity()
        if state.resetting then
          return
        end
        if is_valid_buf(state.chat_buf) then
          local stop_row = append_chat_block({ "_Stopped._" }, true)
          style_chat_line(stop_row, "note")
        end
        if type(state.on_cancel_hook) == "function" then
          state.on_cancel_hook()
        end
      end)
    end,
  })

  if not ok then
    stop_activity()
  end

  return ok
end

--- Toggle agent auto-approve mode and append a status note to the chat transcript.
---@return boolean enabled
function M.toggle_auto_approve()
  local enabled = config.set_auto_approve(not config.is_auto_approve())
  if is_valid_buf(state.chat_buf) then
    local note = enabled and "_Auto mode: ON (commands & edits auto-approved)_" or "_Auto mode: OFF_"
    local note_row = append_chat_block({ note }, true)
    style_chat_line(note_row, "note")
  end
  refresh_winbars()
  return enabled
end

--- Stop the active agent run and append a `_Stopped._` note to the transcript.
function M.stop()
  stop_activity()
  local cancel_noted = false
  state.on_cancel_hook = function()
    cancel_noted = true
  end

  loop.stop()
  state.on_cancel_hook = nil

  if not cancel_noted and is_valid_buf(state.chat_buf) then
    local stop_row = append_chat_block({ "_Stopped._" }, true)
    style_chat_line(stop_row, "note")
  end
  refresh_winbars()
end

--- Reset the agent loop session and clear the transcript buffer.
function M.reset()
  state.pending_selection = nil
  state.user_turn_count = 0
  stop_activity()
  state.resetting = true
  local ok, err = pcall(loop.reset)
  state.resetting = false

  if is_valid_buf(state.chat_buf) then
    vim.api.nvim_buf_clear_namespace(state.chat_buf, CHAT_UI_NS, 0, -1)
    state.welcome_extmark_id = nil
    state.spinner_extmark_id = nil
    with_writable_chat(function(buf)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
    end)
    render_welcome()
    scroll_chat_bottom()
  end

  refresh_winbars()
  update_input_placeholder()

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
    spinner_active = state.spinner_timer ~= nil,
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
