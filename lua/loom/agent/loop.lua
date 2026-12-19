local config = require("loom.config")
local providers = require("loom.providers")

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

local function is_editor_buf(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  local bt = vim.bo[bufnr].buftype or ""
  if bt ~= "" then
    return false
  end
  local ft = vim.bo[bufnr].filetype or ""
  if ft == "loom-chat-input" or ft == "loom-prompt" then
    return false
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name:match("^loom://") then
    return false
  end
  return true
end

local function get_active_editor_info(opts)
  if type(opts) == "table" and type(opts.get_context) == "function" then
    local ok, ctx = pcall(opts.get_context)
    if ok and type(ctx) == "table" then
      return ctx
    end
  end

  local cur_buf = vim.api.nvim_get_current_buf()
  if is_editor_buf(cur_buf) then
    return {
      bufnr = cur_buf,
      filepath = vim.api.nvim_buf_get_name(cur_buf),
      filetype = vim.bo[cur_buf].filetype or "",
    }
  end

  -- If currently focused in the agent sidebar, prefer the recorded origin window.
  local ui = package.loaded["loom.agent.ui"]
  if type(ui) == "table" and type(ui.get_origin_win) == "function" then
    local origin_win = ui.get_origin_win()
    if origin_win and vim.api.nvim_win_is_valid(origin_win) then
      local buf = vim.api.nvim_win_get_buf(origin_win)
      if is_editor_buf(buf) then
        return {
          bufnr = buf,
          filepath = vim.api.nvim_buf_get_name(buf),
          filetype = vim.bo[buf].filetype or "",
        }
      end
    end
  end

  -- Fallback: inspect other windows in the current tabpage for a normal editor buffer.
  local ok_wins, wins = pcall(vim.api.nvim_tabpage_list_wins, 0)
  if ok_wins and type(wins) == "table" then
    for _, win in ipairs(wins) do
      if vim.api.nvim_win_is_valid(win) then
        local buf = vim.api.nvim_win_get_buf(win)
        if is_editor_buf(buf) then
          return {
            bufnr = buf,
            filepath = vim.api.nvim_buf_get_name(buf),
            filetype = vim.bo[buf].filetype or "",
          }
        end
      end
    end
  end

  return nil
end

local function build_system_prompt(cwd, editor_info, custom_prompt)
  if type(custom_prompt) == "function" then
    local ok, text = pcall(custom_prompt, { cwd = cwd, editor = editor_info })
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
    "Workspace cwd: " .. tostring(cwd),
  }

  if type(editor_info) == "table" then
    local filepath = type(editor_info.filepath) == "string" and editor_info.filepath or ""
    local filetype = type(editor_info.filetype) == "string" and editor_info.filetype or ""
    if filepath ~= "" and filetype ~= "" then
      lines[#lines + 1] = string.format("Active file: %s (%s)", filepath, filetype)
    elseif filepath ~= "" then
      lines[#lines + 1] = string.format("Active file: %s", filepath)
    elseif filetype ~= "" then
      lines[#lines + 1] = string.format("Active buffer filetype: %s", filetype)
    end
  end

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

  local function resolve_cwd()
    if type(opts.cwd) == "function" then
      local ok, val = pcall(opts.cwd)
      if ok and type(val) == "string" and val ~= "" then
        return val
      end
    elseif type(opts.cwd) == "string" and opts.cwd ~= "" then
      return opts.cwd
    end
    return vim.fn.getcwd()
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

  local function build_full_messages(cwd)
    local editor_info = get_active_editor_info(opts)
    local sys_prompt = build_system_prompt(cwd, editor_info, opts.system_prompt)
    local full = {
      { role = "system", content = sys_prompt },
    }
    for i = 1, #messages do
      full[#full + 1] = messages[i]
    end
    return full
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

  local function run_turn(id, turn, max_turns, callbacks)
    if not is_active(id) then
      return
    end

    status = "running"
    local cwd = resolve_cwd()
    local full_messages = build_full_messages(cwd)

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
            run_turn(id, turn + 1, max_turns, callbacks)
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
          local ui = package.loaded["loom.agent.ui"]
          if type(ui) == "table" and type(ui.get_origin_win) == "function" then
            local origin_win = ui.get_origin_win()
            if origin_win and vim.api.nvim_win_is_valid(origin_win) then
              tool_opts.origin_win = origin_win
            end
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

    local handle = providers.stream(req, {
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
          if not is_active(id) then
            return
          end
          stream_settled = true
          active_stream = nil

          res = type(res) == "table" and res or {}
          local tool_calls = type(res.tool_calls) == "table" and res.tool_calls or {}

          messages[#messages + 1] = {
            role = "assistant",
            content = res.content or "",
            tool_calls = (#tool_calls > 0) and tool_calls or nil,
          }

          if #tool_calls > 0 and turn < max_turns then
            execute_tool_calls(tool_calls)
          else
            finish_idle(id, callbacks.on_done, res)
          end
        end)
      end,

      on_error = function(err)
        run_on_main(function()
          if not is_active(id) then
            return
          end
          stream_settled = true
          finish_idle(id, callbacks.on_error, err)
        end)
      end,
    })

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
    run_turn(my_id, 1, max_turns, callbacks)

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
