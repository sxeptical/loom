local config = require("loom.config")

local M = {}

M._setup_done = false

local function load_optional(modname)
  local ok, mod = pcall(require, modname)
  if ok then
    return mod
  end
  local escaped = modname:gsub("%.", "%%.")
  if type(mod) == "string" and mod:find("module '" .. escaped .. "' not found", 1, false) then
    return nil
  end
  error(mod)
end

local function apply_highlights()
  vim.api.nvim_set_hl(0, "LoomGhost", { link = "Comment", default = true })
  vim.api.nvim_set_hl(0, "LoomDiffAdd", { link = "DiffAdd", default = true })
  vim.api.nvim_set_hl(0, "LoomDiffDelete", { link = "DiffDelete", default = true })
  vim.api.nvim_set_hl(0, "LoomStatus", { link = "StatusLine", default = true })
  vim.api.nvim_set_hl(0, "LoomPromptBorder", { link = "FloatBorder", default = true })
  vim.api.nvim_set_hl(0, "LoomPromptTitle", { link = "Title", default = true })
  vim.api.nvim_set_hl(0, "LoomActiveModel", { link = "DiagnosticOk", default = true })
  vim.api.nvim_set_hl(0, "LoomActiveBadge", { link = "DiagnosticOk", default = true })
  vim.api.nvim_set_hl(0, "LoomPickerFilter", { link = "Search", default = true })
  vim.api.nvim_set_hl(0, "LoomSelection", { link = "Visual", default = true })
  vim.api.nvim_set_hl(0, "LoomReviewAccept", { link = "DiagnosticOk", default = true })
  vim.api.nvim_set_hl(0, "LoomReviewReject", { link = "DiagnosticError", default = true })
  vim.api.nvim_set_hl(0, "LoomReviewRefine", { link = "DiagnosticInfo", default = true })
  vim.api.nvim_set_hl(0, "LoomChatNormal", { link = "NormalFloat", default = true })
  vim.api.nvim_set_hl(0, "LoomChatWinbar", { link = "Title", default = true })
  vim.api.nvim_set_hl(0, "LoomChatUser", { link = "Function", default = true })
  vim.api.nvim_set_hl(0, "LoomChatAssistant", { link = "DiagnosticOk", default = true })
  vim.api.nvim_set_hl(0, "LoomChatTool", { link = "Comment", default = true })
  vim.api.nvim_set_hl(0, "LoomChatToolOk", { link = "DiagnosticOk", default = true })
  vim.api.nvim_set_hl(0, "LoomChatToolErr", { link = "DiagnosticError", default = true })
  vim.api.nvim_set_hl(0, "LoomChatDivider", { link = "FloatBorder", default = true })
  vim.api.nvim_set_hl(0, "LoomChatPlaceholder", { link = "Comment", default = true })
  vim.api.nvim_set_hl(0, "LoomChatAutoBadge", { link = "DiagnosticWarn", default = true })
end

function M._setup_highlights()
  apply_highlights()
  local group = vim.api.nvim_create_augroup("LoomHighlights", { clear = true })
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = group,
    callback = apply_highlights,
  })
end

local function get_ghost_status()
  local ghost = load_optional("loom.ghost")
  if ghost and type(ghost.status) == "function" then
    return ghost.status()
  end
  local cfg = config.get()
  return (cfg.ghost and cfg.ghost.enabled) and "idle" or "disabled"
end

local function get_edit_status()
  local inline_edit = load_optional("loom.inline_edit")
  if inline_edit and type(inline_edit.status) == "function" then
    return inline_edit.status()
  end
  return "idle"
end

local function get_agent_status()
  local agent_loop = load_optional("loom.agent.loop")
  if agent_loop and type(agent_loop.status) == "function" then
    return agent_loop.status()
  end
  return "idle"
end

--- Return a concise single-line statusline string (safe to call from statusline/lualine).
---@return string
function M.status()
  local provider = config.get_provider()
  if not provider then
    return "loom: unconfigured"
  end

  local ghost_state = get_ghost_status()
  local edit_state = get_edit_status()
  local agent_state = get_agent_status()
  local key_state = provider.api_key and "configured" or "no-key"

  local parts = {
    "ghost:" .. tostring(ghost_state),
  }
  if edit_state == "streaming" or edit_state == "review" then
    parts[#parts + 1] = "edit:" .. tostring(edit_state)
  end
  if agent_state == "running" or agent_state == "tool" then
    parts[#parts + 1] = "agent:" .. tostring(agent_state)
  end
  if config.is_auto_approve() then
    parts[#parts + 1] = "auto:on"
  end
  parts[#parts + 1] = "key:" .. key_state

  return string.format(
    "loom: %s/%s [%s]",
    provider.name,
    tostring(provider.model),
    table.concat(parts, ", ")
  )
end

--- Display detailed provider, model, and ghost configuration status via `vim.notify`.
---@return string
function M.show_status()
  local provider, err = config.get_provider()
  if not provider then
    local msg = err or "loom: no active provider configured"
    vim.notify(msg, vim.log.levels.ERROR)
    return msg
  end

  local auth = load_optional("loom.auth")
  local key_status
  if provider.api_key then
    if provider.api_key_source then
      key_status = string.format("configured (%s)", provider.api_key_source)
    else
      key_status = "configured"
    end
    if auth and type(auth.mask_key) == "function" then
      key_status = string.format("%s [%s]", key_status, auth.mask_key(provider.api_key))
    end
    if provider.api_key_source == "config" and auth and type(auth.get_stored) == "function" and auth.get_stored(provider.name) then
      key_status = key_status .. " [shadows auth_file]"
    end
  elseif provider.api_key_env then
    key_status = string.format("missing (%s; run :LoomAuth)", provider.api_key_env)
  else
    key_status = "none (run :LoomAuth)"
  end

  local lines = {
    "loom status:",
    string.format("  provider:         %s (adapter: %s)", provider.name, tostring(provider.adapter)),
    string.format("  model:            %s", tostring(provider.model)),
    string.format("  completion_model: %s", tostring(provider.completion_model)),
    string.format("  base_url:         %s", tostring(provider.base_url)),
    string.format("  api_key:          %s", key_status),
    string.format("  ghost:            %s", tostring(get_ghost_status())),
    string.format("  inline_edit:      %s", tostring(get_edit_status())),
    string.format("  agent:            %s", tostring(get_agent_status())),
    string.format("  auto_approve:     %s", config.is_auto_approve() and "on" or "off"),
  }
  local summary = table.concat(lines, "\n")
  vim.notify(summary, vim.log.levels.INFO)
  return summary
end

--- Fetch models for the active provider and open the floating model picker.
---@param role string|nil "chat" | "completion" | "all"
function M.select_model(role)
  local target_role = (type(role) == "string" and role ~= "") and role or "chat"
  local providers = require("loom.providers")

  providers.list_models({}, {
    on_done = function(models)
      if type(models) ~= "table" or #models == 0 then
        vim.notify("loom: no models returned by provider", vim.log.levels.WARN)
        return
      end

      local provider = config.get_provider()
      local chat_model = provider and provider.model or nil
      local completion_model = provider and provider.completion_model or nil

      local active_id
      if target_role == "completion" then
        active_id = completion_model
      elseif target_role == "all" then
        active_id = chat_model or completion_model
      else
        active_id = chat_model
      end

      local items = {}
      for _, model_id in ipairs(models) do
        local is_active = false
        local badge = nil
        if target_role == "completion" then
          if model_id == completion_model then
            is_active = true
            badge = "[active]"
          elseif chat_model and model_id == chat_model then
            badge = "[chat]"
          end
        elseif target_role == "all" then
          if chat_model and completion_model and chat_model == completion_model and model_id == chat_model then
            is_active = true
            badge = "[active]"
          elseif chat_model and model_id == chat_model then
            is_active = true
            badge = "[chat]"
          elseif completion_model and model_id == completion_model then
            is_active = true
            badge = "[completion]"
          end
        else
          if model_id == chat_model then
            is_active = true
            badge = "[active]"
          elseif completion_model and model_id == completion_model then
            badge = "[completion]"
          end
        end

        items[#items + 1] = {
          id = model_id,
          label = model_id,
          active = is_active,
          badge = badge,
        }
      end

      local title = string.format(
        "Loom Models (%s · %s)",
        provider and provider.name or "default",
        target_role
      )
      local picker = require("loom.ui.picker")
      picker.open(items, {
        title = title,
        active_id = active_id,
      }, function(choice)
        if not choice then
          return
        end
        local ok, set_err = config.set_model(choice, target_role)
        if not ok then
          vim.notify(set_err or "loom: failed to set model", vim.log.levels.ERROR)
          return
        end
        local agent_ui = package.loaded["loom.agent.ui"]
        if type(agent_ui) == "table" and type(agent_ui.refresh_ui) == "function" then
          pcall(agent_ui.refresh_ui)
        end
        vim.notify(
          string.format("loom: set %s model to %s", target_role, choice),
          vim.log.levels.INFO
        )
      end)
    end,
    on_error = function(err)
      local msg = type(err) == "table" and err.message or tostring(err)
      if type(err) == "table" and (err.status == 401 or err.status == 403) and not msg:find("key_source=", 1, true) then
        local provider = config.get_provider()
        local pname = err.provider or (provider and provider.name) or "unknown"
        local source = err.api_key_source or (provider and provider.api_key_source) or "none"
        msg = string.format("%s (provider=%s, key_source=%s; check :LoomStatus or :LoomAuth)", msg, pname, source)
      end
      vim.notify("loom: failed to list models: " .. msg, vim.log.levels.ERROR)
    end,
  })
end

function M._register_commands()
  vim.api.nvim_create_user_command("LoomAuth", function(cmd_opts)
    local auth = require("loom.auth")
    local fargs = cmd_opts.fargs or {}
    local sub = fargs[1]

    if not sub or sub == "" then
      auth.prompt_set()
      return
    end

    if sub == "status" then
      auth.show_status()
      return
    end

    if sub == "logout" or sub == "clear" then
      local target = fargs[2]
      if target == "all" then
        local ok, err = auth.clear()
        if not ok then
          vim.notify(err or "loom: failed to clear stored API keys", vim.log.levels.ERROR)
          return
        end
        vim.notify("loom: cleared all stored API keys", vim.log.levels.INFO)
        return
      end

      local provider_name = (type(target) == "string" and target ~= "") and target or config.get().provider
      local ok, err = auth.delete(provider_name)
      if not ok then
        vim.notify(err or "loom: failed to remove stored API key", vim.log.levels.ERROR)
        return
      end
      vim.notify(
        string.format("loom: removed stored API key for %s", tostring(provider_name)),
        vim.log.levels.INFO
      )
      return
    end

    auth.prompt_set(sub)
  end, {
    nargs = "*",
    complete = function(arg_lead, cmd_line, cursor_pos)
      local before_cursor = (cmd_line or ""):sub(1, cursor_pos or #(cmd_line or ""))
      local tokens = vim.split(before_cursor, "%s+", { trimempty = true })
      local ends_with_space = before_cursor:match("%s$") ~= nil
      local arg_index = ends_with_space and #tokens or (#tokens - 1)

      local cfg = config.get()
      local provider_names = {}
      for name, def in pairs(cfg.providers or {}) do
        if type(def) == "table" then
          provider_names[#provider_names + 1] = name
        end
      end
      table.sort(provider_names)

      local candidates = {}
      if arg_index <= 1 then
        candidates = { "status", "logout", "clear" }
        for _, name in ipairs(provider_names) do
          candidates[#candidates + 1] = name
        end
      elseif arg_index == 2 then
        local first = tokens[2]
        if first == "logout" then
          for _, name in ipairs(provider_names) do
            candidates[#candidates + 1] = name
          end
          candidates[#candidates + 1] = "all"
        elseif first == "clear" then
          candidates[#candidates + 1] = "all"
          for _, name in ipairs(provider_names) do
            candidates[#candidates + 1] = name
          end
        end
      end

      local lead = arg_lead or ""
      return vim.tbl_filter(function(item)
        return vim.startswith(item, lead)
      end, candidates)
    end,
    desc = "Manage locally stored API keys (:LoomAuth [provider|status|logout|clear])",
    force = true,
  })

  vim.api.nvim_create_user_command("LoomStatus", function()
    M.show_status()
  end, {
    desc = "Show loom provider and configuration status",
    force = true,
  })

  vim.api.nvim_create_user_command("LoomModels", function(cmd_opts)
    local role = cmd_opts.args ~= "" and cmd_opts.args or nil
    M.select_model(role)
  end, {
    nargs = "?",
    complete = function()
      return { "chat", "completion", "all" }
    end,
    desc = "List and select an active model for loom",
    force = true,
  })

  vim.api.nvim_create_user_command("LoomToggleGhost", function()
    local ghost = require("loom.ghost")
    local enabled = ghost.toggle()
    vim.notify(
      "loom: ghost text " .. (enabled and "enabled" or "disabled"),
      vim.log.levels.INFO
    )
  end, {
    desc = "Toggle inline ghost-text autocomplete",
    force = true,
  })

  vim.api.nvim_create_user_command("LoomComplete", function(cmd_opts)
    if (cmd_opts.range or 0) > 0 then
      require("loom.inline_edit").run({
        start_line = cmd_opts.line1,
        end_line = cmd_opts.line2,
        prompt = "Complete and finish the selected code or comment cleanly, preserving existing code and matching surrounding style.",
      })
      return
    end
    local ghost = require("loom.ghost")
    ghost.trigger({ manual = true })
  end, {
    range = true,
    desc = "Manually trigger ghost-text completion, or autocomplete a visual range",
    force = true,
  })

  vim.api.nvim_create_user_command("LoomEdit", function(cmd_opts)
    local inline_edit = require("loom.inline_edit")
    local prompt = vim.trim(cmd_opts.args or "")
    if prompt ~= "" then
      inline_edit.run({
        start_line = cmd_opts.line1,
        end_line = cmd_opts.line2,
        prompt = prompt,
      })
    else
      inline_edit.open_prompt({
        start_line = cmd_opts.line1,
        end_line = cmd_opts.line2,
      })
    end
  end, {
    range = true,
    nargs = "*",
    desc = "Inline prompt-to-edit on the current line or visual range",
    force = true,
  })

  vim.api.nvim_create_user_command("LoomAccept", function()
    require("loom.inline_edit").accept()
  end, {
    desc = "Accept the active inline edit diff in the current buffer",
    force = true,
  })

  vim.api.nvim_create_user_command("LoomReject", function()
    require("loom.inline_edit").reject()
  end, {
    desc = "Reject the active inline edit diff and restore original lines",
    force = true,
  })

  vim.api.nvim_create_user_command("LoomRefine", function()
    require("loom.inline_edit").refine()
  end, {
    desc = "Refine the active inline edit with a follow-up prompt",
    force = true,
  })

  vim.api.nvim_create_user_command("LoomChat", function(cmd_opts)
    local agent_ui = require("loom.agent.ui")
    local prompt = vim.trim(cmd_opts.args or "")
    if (cmd_opts.range or 0) > 0 then
      agent_ui.open_with_selection({
        start_line = cmd_opts.line1,
        end_line = cmd_opts.line2,
        prompt = prompt ~= "" and prompt or nil,
      })
      return
    end
    if prompt ~= "" then
      agent_ui.send(prompt)
    else
      agent_ui.toggle()
    end
  end, {
    range = true,
    nargs = "*",
    desc = "Toggle loom agent chat sidebar, send a prompt, or attach a visual selection",
    force = true,
  })

  vim.api.nvim_create_user_command("LoomChatReset", function()
    require("loom.agent.ui").reset()
  end, {
    desc = "Reset the loom agent chat session and transcript",
    force = true,
  })

  vim.api.nvim_create_user_command("LoomChatStop", function()
    require("loom.agent.ui").stop()
  end, {
    desc = "Stop the active loom agent generation",
    force = true,
  })

  vim.api.nvim_create_user_command("LoomAuto", function(cmd_opts)
    local arg = vim.trim(cmd_opts.args or ""):lower()
    local function notify_refresh()
      local agent_ui = package.loaded["loom.agent.ui"]
      if type(agent_ui) == "table" and type(agent_ui.refresh_ui) == "function" then
        pcall(agent_ui.refresh_ui)
      end
    end
    if arg == "" or arg == "toggle" then
      local enabled = config.set_auto_approve(not config.is_auto_approve())
      notify_refresh()
      vim.notify(
        enabled and "loom: auto mode ON (commands & edits auto-approved)" or "loom: auto mode OFF",
        vim.log.levels.INFO
      )
      return
    end
    if arg == "on" then
      config.set_auto_approve(true)
      notify_refresh()
      vim.notify("loom: auto mode ON (commands & edits auto-approved)", vim.log.levels.INFO)
      return
    end
    if arg == "off" then
      config.set_auto_approve(false)
      notify_refresh()
      vim.notify("loom: auto mode OFF", vim.log.levels.INFO)
      return
    end
    if arg == "status" then
      local enabled = config.is_auto_approve()
      vim.notify(
        enabled and "loom: auto mode is ON (commands & edits auto-approved)" or "loom: auto mode is OFF",
        vim.log.levels.INFO
      )
      return
    end
    vim.notify("loom: invalid :LoomAuto argument (expected on|off|toggle|status)", vim.log.levels.WARN)
  end, {
    nargs = "?",
    complete = function(arg_lead)
      local lead = arg_lead or ""
      return vim.tbl_filter(function(item)
        return vim.startswith(item, lead)
      end, { "on", "off", "toggle", "status" })
    end,
    desc = "Toggle or inspect agent auto-approve mode (:LoomAuto [on|off|toggle|status])",
    force = true,
  })
end

--- Initialize loom with optional user configuration overrides.
---@param opts table|nil
---@return table
function M.setup(opts)
  local cfg = config.setup(opts)
  M._setup_highlights()
  M._register_commands()

  local ghost = load_optional("loom.ghost")
  if ghost and type(ghost.setup) == "function" then
    ghost.setup()
  end

  local inline_edit = load_optional("loom.inline_edit")
  if inline_edit and type(inline_edit.setup) == "function" then
    inline_edit.setup()
  end

  local agent_ui = load_optional("loom.agent.ui")
  if agent_ui and type(agent_ui.setup) == "function" then
    agent_ui.setup()
  end

  M._setup_done = true
  return cfg
end

return M
