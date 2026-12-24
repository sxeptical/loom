local config = require("loom.config")
local context = require("loom.context")
local providers = require("loom.providers")

local uv = vim.uv or vim.loop

local M = {}

local DEFAULT_MAX_TURNS = 10

local default_session = nil

local function run_on_main(fn)
  if vim.in_fast_event() then
    vim.schedule(fn)
  else
    fn()
  end
end

local function get_origin_win()
  local ui = package.loaded["loom.agent.ui"]
  if type(ui) == "table" and type(ui.get_origin_win) == "function" then
    local origin_win = ui.get_origin_win()
    if origin_win and vim.api.nvim_win_is_valid(origin_win) then
      return origin_win
    end
  end
  return nil
end

local function normalize_path(path)
  if type(path) ~= "string" or path == "" then
    return ""
  end
  local norm = vim.fs.normalize(path)
  if #norm > 1 then
    norm = norm:gsub("/+$", "")
    if norm == "" then
      norm = "/"
    end
  end
  return norm
end

local function canonical_path(path)
  local norm = normalize_path(path)
  if norm == "" then
    return ""
  end
  local real = uv.fs_realpath(norm)
  if real then
    return normalize_path(real)
  end
  return norm
end

local function format_path_for_cwd(filepath, cwd)
  if type(filepath) ~= "string" or filepath == "" then
    return "[No Name]", false
  end

  local abs_path = normalize_path(vim.fn.fnamemodify(filepath, ":p"))
  local root_norm = (type(cwd) == "string" and cwd ~= "") and normalize_path(vim.fn.fnamemodify(cwd, ":p")) or ""
  if root_norm == "" then
    return abs_path, false
  end

  if abs_path == root_norm then
    return ".", false
  end
  if root_norm == "/" then
    if abs_path:sub(1, 1) == "/" then
      return abs_path:sub(2), false
    end
  elseif abs_path:sub(1, #root_norm + 1) == (root_norm .. "/") then
    return abs_path:sub(#root_norm + 2), false
  end

  local canon = canonical_path(abs_path)
  local root_canon = canonical_path(root_norm)
  if root_canon ~= "" then
    if canon == root_canon then
      return ".", false
    end
    if root_canon == "/" then
      if canon:sub(1, 1) == "/" then
        return canon:sub(2), false
      end
    elseif canon:sub(1, #root_canon + 1) == (root_canon .. "/") then
      return canon:sub(#root_canon + 2), false
    end
  end

  return abs_path, true
end

local function get_active_editor_info(opts, origin_win)
  if type(opts) == "table" and type(opts.get_context) == "function" then
    local ok, ctx = pcall(opts.get_context)
    if ok and type(ctx) == "table" then
      return ctx
    end
  end

  local bufnr, win = context.resolve_editor_buf(origin_win)
  if not bufnr then
    return nil
  end

  local cursor_line = 1
  local target_win = win
  if not (target_win and vim.api.nvim_win_is_valid(target_win)) then
    local bwin = vim.fn.bufwinid(bufnr)
    if type(bwin) == "number" and bwin ~= -1 and vim.api.nvim_win_is_valid(bwin) then
      target_win = bwin
    end
  end
  if target_win and vim.api.nvim_win_is_valid(target_win) then
    local ok_pos, pos = pcall(vim.api.nvim_win_get_cursor, target_win)
    if ok_pos and type(pos) == "table" and type(pos[1]) == "number" then
      cursor_line = pos[1]
    end
  end

  local line_count = vim.api.nvim_buf_is_loaded(bufnr) and vim.api.nvim_buf_line_count(bufnr) or 0

  return {
    bufnr = bufnr,
    win = target_win,
    filepath = vim.api.nvim_buf_get_name(bufnr),
    filetype = vim.bo[bufnr].filetype or "",
    cursor_line = cursor_line,
    line_count = line_count,
    modified = vim.bo[bufnr].modified == true,
  }
end

local function build_system_prompt(cwd, origin_win, editor_info, custom_prompt)
  if type(custom_prompt) == "function" then
    local ok, text = pcall(custom_prompt, { cwd = cwd, origin_win = origin_win, editor = editor_info })
    if ok and type(text) == "string" and text ~= "" then
      return text
    end
  elseif type(custom_prompt) == "string" and custom_prompt ~= "" then
    return custom_prompt
  end

  local lines = {
    "You are Loom, an interactive coding agent running inside Neovim.",
    "Use the available tools to read files, search the codebase, inspect diagnostics, stage buffer edits, and run commands when needed.",
    "Inspect relevant files before making changes. Use edit_buffer to propose code edits as inline diff reviews.",
    "Keep responses concise, accurate, and directly focused on the user's request.",
    "",
    "Workspace root: " .. tostring(cwd),
  }

  local active_bufnr = nil
  if type(editor_info) == "table" then
    active_bufnr = editor_info.bufnr
    local filepath = type(editor_info.filepath) == "string" and editor_info.filepath or ""
    local filetype = type(editor_info.filetype) == "string" and editor_info.filetype or ""
    local display_path, outside_cwd = format_path_for_cwd(filepath, cwd)

    local meta = {}
    if filetype ~= "" then
      meta[#meta + 1] = filetype
    end
    if type(editor_info.cursor_line) == "number" then
      meta[#meta + 1] = string.format("L%d", editor_info.cursor_line)
    end
    if type(editor_info.line_count) == "number" then
      meta[#meta + 1] = string.format("%d lines", editor_info.line_count)
    end
    if editor_info.modified == true then
      meta[#meta + 1] = "modified"
    end
    if outside_cwd then
      meta[#meta + 1] = "outside workspace root"
    end

    if #meta > 0 then
      lines[#lines + 1] = string.format("Active file: %s (%s)", display_path, table.concat(meta, ", "))
    else
      lines[#lines + 1] = string.format("Active file: %s", display_path)
    end
  end

  local open_bufs = context.get_open_buffers(cwd)
  local other_paths = {}
  for _, info in ipairs(open_bufs) do
    if info.bufnr ~= active_bufnr and type(info.path) == "string" and info.path ~= "" then
      local label = (type(info.relpath) == "string" and info.relpath ~= "") and info.relpath or info.path
      if info.modified then
        label = label .. " [modified]"
      end
      other_paths[#other_paths + 1] = label
    end
  end

  if #other_paths > 0 then
    lines[#lines + 1] = "Other open buffers:"
    for _, p in ipairs(other_paths) do
      lines[#lines + 1] = "- " .. p
    end
  end

  lines[#lines + 1] = ""
  lines[#lines + 1] =
    "When the user asks to add, edit, refactor, or explain code without naming a file, assume they mean the active file above and use read_file / edit_buffer on it directly."

  return table.concat(lines, "\n")
end

local function cancel_handle(handle)
  if type(handle) == "table" and type(handle.cancel) == "function" then
    pcall(handle.cancel)
  elseif type(handle) == "function" then
    pcall(handle)
  end
end

--- Create a stateful multi-turn interactive agent session.
---@param opts table|nil { cwd?, max_turns?, model?, provider?, confirm_fn?, auto_approve?, temperature?, max_tokens?, tools?, system_prompt?, get_context?, session_id? }
---@return table session
function M.create_session(opts)
  opts = opts or {}

  local messages = {}
  local status = "idle"
  local active_stream = nil
  local active_tool_handle = nil
  local active_callbacks = nil
  local cancelled = false
  local run_id = 0
  local session_id = (type(opts.session_id) == "string" and opts.session_id ~= "")
      and opts.session_id
    or providers.new_session_id("chat")

  local session = {
    messages = messages,
    session_id = session_id,
  }

  local function is_active(id)
    return (not cancelled) and (run_id == id) and (status ~= "idle")
  end

  local function resolve_cwd(origin_win)
    if type(opts.cwd) == "function" then
      local ok, val = pcall(opts.cwd)
      if ok and type(val) == "string" and val ~= "" then
        return val
      end
    elseif type(opts.cwd) == "string" and opts.cwd ~= "" then
      return opts.cwd
    end
    return context.detect_workspace_root(nil, { origin_win = origin_win })
  end

  local function resolve_max_turns()
    local cfg = config.get()
    local cfg_max = type(cfg) == "table" and type(cfg.agent) == "table" and cfg.agent.max_turns or nil
    local raw = opts.max_turns ~= nil and opts.max_turns or (cfg_max ~= nil and cfg_max or DEFAULT_MAX_TURNS)
    local n = math.floor(tonumber(raw) or DEFAULT_MAX_TURNS)
    if n < 1 then
      n = 1
    end
    return n
  end

  local function resolve_tools()
    if type(opts.tools) == "table" then
      return opts.tools
    end
    return require("loom.agent.tools")
  end

  local function build_full_messages(cwd, origin_win)
    local editor_info = get_active_editor_info(opts, origin_win)
    local sys_prompt = build_system_prompt(cwd, origin_win, editor_info, opts.system_prompt)
    local full = {
      { role = "system", content = sys_prompt },
    }
    for i = 1, #messages do
      full[#full + 1] = messages[i]
    end
    return full
  end

  --- Give every unanswered tool call of the last assistant message a result.
  --- Providers reject the whole conversation when a tool call has no matching result.
  local function answer_pending_tool_calls(text)
    local answered = 0
    for i = #messages, 1, -1 do
      local msg = messages[i]
      if msg.role == "tool" then
        answered = answered + 1
      elseif msg.role == "assistant" and type(msg.tool_calls) == "table" then
        for j = answered + 1, #msg.tool_calls do
          local tc = msg.tool_calls[j]
          messages[#messages + 1] = { role = "tool", tool_call_id = tc.id, name = tc.name, content = text }
        end
        return
      else
        return
      end
    end
  end

  local function finish_idle(id, fn, ...)
    if not is_active(id) then
      return
    end
    status = "idle"
    active_stream = nil
    active_tool_handle = nil
    active_callbacks = nil
    if type(fn) == "function" then
      fn(...)
    end
  end

  local function run_turn(id, turn, max_turns, callbacks, turn_cwd, origin_win)
    if not is_active(id) then
      return
    end

    status = "running"
    local cwd = turn_cwd or resolve_cwd(origin_win)
    local full_messages = build_full_messages(cwd, origin_win)

    local tools_mod = resolve_tools()
    local tool_defs = type(tools_mod.definitions) == "function" and tools_mod.definitions() or {}

    local req = {
      role = "chat",
      messages = full_messages,
      tools = tool_defs,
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

    local stream_settled = false

    local function execute_tool_calls(tool_calls)
      status = "tool"
      local idx = 0

      local function step()
        while true do
          if not is_active(id) then
            return
          end

          idx = idx + 1
          if idx > #tool_calls then
            run_turn(id, turn + 1, max_turns, callbacks, cwd, origin_win)
            return
          end

          local tc = tool_calls[idx]
          if type(callbacks.on_tool_start) == "function" then
            callbacks.on_tool_start(tc)
          end
          if not is_active(id) then
            return
          end

          local tool_opts = {
            cwd = cwd,
            confirm_fn = opts.confirm_fn,
          }
          if type(opts.auto_approve) == "boolean" then
            tool_opts.auto_approve = opts.auto_approve
          end
          local effective_origin_win = (origin_win and vim.api.nvim_win_is_valid(origin_win)) and origin_win
            or get_origin_win()
          if effective_origin_win then
            tool_opts.origin_win = effective_origin_win
          end

          local cb_called = false
          local sync_done = false
          local in_sync_call = true

          local function on_tool_result(result_str, is_err)
            if cb_called then
              return
            end
            cb_called = true

            local function apply_result()
              if not is_active(id) then
                return
              end

              active_tool_handle = nil

              local res_text
              if result_str == nil then
                res_text = ""
              elseif type(result_str) == "string" then
                res_text = result_str
              else
                res_text = tostring(result_str)
              end
              local err_flag = is_err == true

              messages[#messages + 1] = {
                role = "tool",
                tool_call_id = tc.id,
                name = tc.name,
                content = res_text,
              }

              if type(callbacks.on_tool_end) == "function" then
                callbacks.on_tool_end(tc, res_text, err_flag)
              end

              if not is_active(id) then
                return
              end

              if in_sync_call then
                sync_done = true
              else
                step()
              end
            end

            run_on_main(apply_result)
          end

          local ok_exec, exec_res = pcall(tools_mod.execute, tc, tool_opts, on_tool_result)
          in_sync_call = false

          if not ok_exec and not cb_called then
            on_tool_result("Tool execution error: " .. tostring(exec_res), true)
            if not is_active(id) then
              return
            end
            -- Error path ran synchronously while in_sync_call was false, so step() already continued.
            return
          end

          if ok_exec and not cb_called then
            if is_active(id) then
              active_tool_handle = exec_res
            else
              cancel_handle(exec_res)
            end
          end

          if not sync_done then
            -- Tool is completing asynchronously; step() will resume from on_tool_result.
            return
          end
        end
      end

      step()
    end

    local stream_callbacks = {
      on_token = function(delta)
        run_on_main(function()
          if not is_active(id) then
            return
          end
          if type(callbacks.on_token) == "function" then
            callbacks.on_token(delta)
          end
        end)
      end,

      on_reasoning = function(delta)
        run_on_main(function()
          if not is_active(id) then
            return
          end
          if type(callbacks.on_reasoning) == "function" then
            callbacks.on_reasoning(delta)
          end
        end)
      end,

      on_done = function(res)
        run_on_main(function()
          if stream_settled or not is_active(id) then
            return
          end
          stream_settled = true
          active_stream = nil

          res = type(res) == "table" and res or {}
          local tool_calls = type(res.tool_calls) == "table" and res.tool_calls or {}

          messages[#messages + 1] = {
            role = "assistant",
            content = res.content or "",
            reasoning_content = res.reasoning_content,
            origin = res.origin,
            tool_calls = (#tool_calls > 0) and tool_calls or nil,
          }

          if #tool_calls > 0 and turn < max_turns then
            execute_tool_calls(tool_calls)
          else
            if #tool_calls > 0 then
              answer_pending_tool_calls(
                string.format("Not executed: the limit of %d turns per message was reached.", max_turns)
              )
              res.turn_limit = max_turns
            end
            finish_idle(id, callbacks.on_done, res)
          end
        end)
      end,

      on_error = function(err)
        run_on_main(function()
          -- curl can still report a dropped connection after the reply was complete.
          if stream_settled or not is_active(id) then
            return
          end
          stream_settled = true
          finish_idle(id, callbacks.on_error, err)
        end)
      end,
    }

    -- A malformed provider setting can make this throw, which must not leave the run hanging.
    local ok, handle = pcall(providers.stream, req, stream_callbacks)
    if not ok then
      if stream_settled then
        error(handle, 0)
      end
      stream_callbacks.on_error({ message = tostring(handle) })
      return
    end

    if not stream_settled then
      if is_active(id) then
        active_stream = handle
      else
        cancel_handle(handle)
      end
    end
  end

  --- Return current session status: "idle" | "running" | "tool".
  ---@return string
  function session.status()
    return status
  end

  --- Send a user message and run the multi-turn agent loop.
  --- Supports both `session.send(text, cbs)` and `session:send(text, cbs)`.
  ---@param a any
  ---@param b any
  ---@param c any
  ---@return boolean accepted
  function session.send(a, b, c)
    local user_text, callbacks
    if a == session then
      user_text, callbacks = b, c
    else
      user_text, callbacks = a, b
    end

    if status ~= "idle" then
      return false
    end
    if type(user_text) ~= "string" or vim.trim(user_text) == "" then
      return false
    end

    callbacks = type(callbacks) == "table" and callbacks or {}

    messages[#messages + 1] = {
      role = "user",
      content = user_text,
    }

    run_id = run_id + 1
    local my_id = run_id
    cancelled = false
    status = "running"
    active_stream = nil
    active_tool_handle = nil
    active_callbacks = callbacks

    local max_turns = resolve_max_turns()
    local origin_win = get_origin_win()
    local turn_cwd = resolve_cwd(origin_win)
    run_turn(my_id, 1, max_turns, callbacks, turn_cwd, origin_win)

    return true
  end

  --- Cancel any active LLM stream or in-flight tool execution cleanly.
  function session.stop()
    local was_active = status ~= "idle"
    local handle = active_stream
    local tool_handle = active_tool_handle
    local cb = active_callbacks

    run_id = run_id + 1
    cancelled = true
    active_stream = nil
    active_tool_handle = nil
    active_callbacks = nil
    status = "idle"

    cancel_handle(handle)
    cancel_handle(tool_handle)
    if was_active then
      answer_pending_tool_calls("Stopped by the user. This call may have run partially or not at all.")
    end

    if was_active and type(cb) == "table" and type(cb.on_cancel) == "function" then
      cb.on_cancel()
    end
  end

  --- Stop any active run and clear conversation history.
  function session.reset()
    session.stop()
    for i = #messages, 1, -1 do
      messages[i] = nil
    end
    session_id = providers.new_session_id("chat")
    session.session_id = session_id
  end

  --- Return the current conversation session ID.
  ---@return string
  function session.get_session_id()
    return session_id
  end

  --- Return a deep copy of conversation messages.
  ---@return table[]
  function session.get_messages()
    return vim.deepcopy(messages)
  end

  return session
end

--- Return the singleton default agent session (creating it lazily if needed).
---@param opts table|nil
---@return table session
function M.default(opts)
  if not default_session then
    default_session = M.create_session(opts)
  end
  return default_session
end

--- Return the default session's status: "idle" | "running" | "tool".
---@return string
function M.status()
  if not default_session then
    return "idle"
  end
  return default_session.status()
end

--- Send a message through the default agent session.
---@param user_text string
---@param callbacks table|nil
---@return boolean
function M.send(user_text, callbacks)
  return M.default().send(user_text, callbacks)
end

--- Stop the active run on the default agent session.
function M.stop()
  if default_session then
    default_session.stop()
  end
end

--- Reset the default agent session (stops any active run and clears messages).
function M.reset()
  if default_session then
    default_session.reset()
  end
end

return M
