local config = require("loom.config")

local M = {}

M._setup_done = false

local function apply_highlights()
  vim.api.nvim_set_hl(0, "LoomGhost", { link = "Comment", default = true })
  vim.api.nvim_set_hl(0, "LoomDiffAdd", { link = "DiffAdd", default = true })
  vim.api.nvim_set_hl(0, "LoomDiffDelete", { link = "DiffDelete", default = true })
  vim.api.nvim_set_hl(0, "LoomStatus", { link = "StatusLine", default = true })
end

function M._setup_highlights()
  apply_highlights()
  local group = vim.api.nvim_create_augroup("LoomHighlights", { clear = true })
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = group,
    callback = apply_highlights,
  })
end

--- Display active provider, model, and configuration status.
---@return string
function M.status()
  local cfg = config.get()
  local provider, err = config.get_provider()
  if not provider then
    local msg = err or "loom.nvim: no active provider configured"
    vim.notify(msg, vim.log.levels.ERROR)
    return msg
  end

  local key_status
  if provider.api_key then
    key_status = "configured"
  elseif provider.api_key_env then
    key_status = string.format("missing (%s)", provider.api_key_env)
  else
    key_status = "none"
  end

  local lines = {
    string.format("loom.nvim status:"),
    string.format("  provider:         %s (adapter: %s)", provider.name, tostring(provider.adapter)),
    string.format("  model:            %s", tostring(provider.model)),
    string.format("  completion_model: %s", tostring(provider.completion_model)),
    string.format("  base_url:         %s", tostring(provider.base_url)),
    string.format("  api_key:          %s", key_status),
    string.format("  ghost:            %s", (cfg.ghost and cfg.ghost.enabled) and "enabled" or "disabled"),
  }
  local summary = table.concat(lines, "\n")
  vim.notify(summary, vim.log.levels.INFO)
  return summary
end

--- Fetch models for the active provider and prompt the user to select one.
---@param role string|nil "chat" | "completion" | "all"
function M.select_model(role)
  local target_role = (type(role) == "string" and role ~= "") and role or "chat"
  local providers = require("loom.providers")

  providers.list_models({}, {
    on_done = function(models)
      if type(models) ~= "table" or #models == 0 then
        vim.notify("loom.nvim: no models returned by provider", vim.log.levels.WARN)
        return
      end

      local provider = config.get_provider()
      local prompt = string.format(
        "Loom model (%s / %s):",
        provider and provider.name or "default",
        target_role
      )
      vim.ui.select(models, { prompt = prompt }, function(choice)
        if not choice then
          return
        end
        local ok, set_err = config.set_model(choice, target_role)
        if not ok then
          vim.notify(set_err or "loom.nvim: failed to set model", vim.log.levels.ERROR)
          return
        end
        vim.notify(
          string.format("loom.nvim: set %s model to %s", target_role, choice),
          vim.log.levels.INFO
        )
      end)
    end,
    on_error = function(err)
      local msg = type(err) == "table" and err.message or tostring(err)
      vim.notify("loom.nvim: failed to list models: " .. msg, vim.log.levels.ERROR)
    end,
  })
end

function M._register_commands()
  vim.api.nvim_create_user_command("LoomStatus", function()
    M.status()
  end, {
    desc = "Show loom.nvim provider and configuration status",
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
    desc = "List and select an active model for loom.nvim",
    force = true,
  })
end

--- Initialize loom.nvim with optional user configuration overrides.
---@param opts table|nil
---@return table
function M.setup(opts)
  local cfg = config.setup(opts)
  M._setup_highlights()
  M._register_commands()
  M._setup_done = true
  return cfg
end

return M
