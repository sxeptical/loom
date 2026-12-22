local M = {}

M.defaults = {
  provider = "opencode_go",
  providers = {
    opencode_go = {
      adapter = "openai",
      base_url = "https://opencode.ai/inference/go/openai/v1",
      models_url = "https://opencode.ai/inference/go/v1/models",
      api_key_env = "OPENCODE_API_KEY",
      model = "deepseek-v4.1-flash",
      completion_model = "deepseek-v4.1-flash-fast",
    },
    openai = {
      adapter = "openai",
      base_url = "https://api.openai.com/v1",
      api_key_env = "OPENAI_API_KEY",
      model = "gpt-4o",
      completion_model = "gpt-4o-mini",
      send_reasoning = false,
    },
    anthropic = {
      adapter = "anthropic",
      base_url = "https://api.anthropic.com/v1",
      api_key_env = "ANTHROPIC_API_KEY",
      model = "claude-sonnet-4-20250514",
      completion_model = "claude-haiku-4-5-20251001",
    },
    gemini = {
      adapter = "gemini",
      base_url = "https://generativelanguage.googleapis.com/v1beta",
      api_key_env = "GEMINI_API_KEY",
      model = "gemini-2.5-pro",
      completion_model = "gemini-2.5-flash",
    },
  },
  ghost = {
    enabled = true,
    debounce_ms = 150,
    max_prefix_lines = 60,
    max_suffix_lines = 20,
    max_tokens = 128,
    keymaps = {
      accept = "<Tab>",
      accept_word = "<M-Right>",
      accept_line = "<M-Down>",
      dismiss = "<C-e>",
      trigger = "<M-\\>",
    },
  },
  inline_edit = {
    keymaps = {
      prompt = "<leader>ae",
      accept = "ga",
      reject = "gr",
      refine = "gf",
    },
  },
  agent = {
    width = 50,
    auto_approve = true,
    auto_save = true,
    keymaps = {
      toggle = "<leader>ac",
    },
  },
  timeout_ms = 60000,
  auth_file = nil,
  opencode_auth_file = nil,
  state_file = nil,
  debug = false,
}

local state = vim.deepcopy(M.defaults)

--- Configure loom by deep-merging user options onto defaults and applying
--- persisted provider model selections (unless explicitly set in `opts`).
---@param opts table|nil
---@return table
function M.setup(opts)
  state = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})

  if state.state_file ~= false then
    local ok_state, state_mod = pcall(require, "loom.state")
    if ok_state and type(state_mod) == "table" and type(state_mod.load) == "function" then
      local ok_load, persisted = pcall(state_mod.load, { path = state.state_file })
      local persisted_providers = ok_load and type(persisted) == "table" and persisted.providers
      if type(persisted_providers) == "table" and type(state.providers) == "table" then
        local user_providers = type(opts) == "table" and type(opts.providers) == "table" and opts.providers or nil
        for name, saved in pairs(persisted_providers) do
          local target = state.providers[name]
          if type(target) == "table" and type(saved) == "table" then
            local user_provider = user_providers and type(user_providers[name]) == "table" and user_providers[name] or nil
            if type(saved.model) == "string" and saved.model ~= "" then
              if not (user_provider and user_provider.model ~= nil) then
                target.model = saved.model
              end
            end
            if type(saved.completion_model) == "string" and saved.completion_model ~= "" then
              if not (user_provider and user_provider.completion_model ~= nil) then
                target.completion_model = saved.completion_model
              end
            end
          end
        end
      end
    end
  end

  return state
end

--- Return the active configuration table.
---@return table
function M.get()
  return state
end

local function get_auth_module()
  local ok_auth, auth = pcall(require, "loom.auth")
  if ok_auth and type(auth) == "table" then
    return auth
  end
  return nil
end

local function sanitize_api_key(val, auth)
  if auth and type(auth.sanitize_key) == "function" then
    return (auth.sanitize_key(val))
  end
  if type(val) ~= "string" then
    return nil
  end
  local trimmed = vim.trim(val)
  return trimmed ~= "" and trimmed or nil
end

--- Resolve a provider configuration by name (defaults to active provider).
--- Resolves `api_key` in order: explicit `api_key` (function/string),
--- local `loom` auth file (`:LoomAuth`), `vim.env[cfg.api_key_env]`, and
--- OpenCode CLI auth file fallback (for `opencode_go`).
---@param name string|nil
---@return table|nil, string|nil
function M.get_provider(name)
  local provider_name = name or state.provider
  local raw = state.providers and state.providers[provider_name]
  if type(raw) ~= "table" then
    return nil, string.format("loom: unknown provider %q", tostring(provider_name))
  end

  local resolved = vim.deepcopy(raw)
  resolved.name = provider_name

  if type(resolved.base_url) == "string" then
    resolved.base_url = (resolved.base_url:gsub("/+$", ""))
  end
  if type(resolved.models_url) == "string" then
    resolved.models_url = (resolved.models_url:gsub("/+$", ""))
  end

  local auth = get_auth_module()
  local api_key = nil
  local api_key_source = nil

  -- 1. Explicit config api_key (function or string)
  if type(raw.api_key) == "function" then
    local ok, val = pcall(raw.api_key)
    if ok then
      local cleaned = sanitize_api_key(val, auth)
      if cleaned then
        api_key = cleaned
        api_key_source = "config"
      end
    end
  elseif type(raw.api_key) == "string" then
    local cleaned = sanitize_api_key(raw.api_key, auth)
    if cleaned then
      api_key = cleaned
      api_key_source = "config"
    end
  end

  -- 2. Local loom auth.json (:LoomAuth)
  if not api_key and auth and type(auth.get_stored) == "function" then
    local stored_key, source = auth.get_stored(provider_name)
    if type(stored_key) == "string" and stored_key ~= "" then
      api_key = stored_key
      api_key_source = source
    end
  end

  -- 3. Environment variable (api_key_env)
  if not api_key and type(raw.api_key_env) == "string" and raw.api_key_env ~= "" then
    local env_val = vim.env[raw.api_key_env]
    local cleaned = sanitize_api_key(env_val, auth)
    if cleaned then
      api_key = cleaned
      api_key_source = "env"
    end
  end

  -- 4. OpenCode CLI auth.json fallback (for opencode_go)
  if not api_key and auth and type(auth.get_opencode_cli) == "function" then
    local oc_key, source = auth.get_opencode_cli(provider_name)
    if type(oc_key) == "string" and oc_key ~= "" then
      api_key = oc_key
      api_key_source = source
    end
  end

  resolved.api_key = api_key
  resolved.api_key_source = api_key_source
  if resolved.timeout_ms == nil then
    resolved.timeout_ms = state.timeout_ms
  end

  return resolved
end

--- Update the active model for a role ("chat"|"edit"|"default"|nil, "completion", or "all").
---@param model string
---@param role string|nil
---@param provider_name string|nil
---@return boolean, string|nil
function M.set_model(model, role, provider_name)
  if type(model) ~= "string" or model == "" then
    return false, "loom: model must be a non-empty string"
  end

  local pname = provider_name or state.provider
  local provider = state.providers and state.providers[pname]
  if type(provider) ~= "table" then
    return false, string.format("loom: unknown provider %q", tostring(pname))
  end

  if role == "completion" then
    provider.completion_model = model
  elseif role == "all" then
    provider.model = model
    provider.completion_model = model
  else
    provider.model = model
  end

  if state.state_file ~= false then
    local ok_state, state_mod = pcall(require, "loom.state")
    if ok_state and type(state_mod) == "table" and type(state_mod.set_provider_model) == "function" then
      pcall(state_mod.set_provider_model, pname, model, role, { path = state.state_file })
    end
  end

  return true
end

--- Enable or disable agent auto-approve mode (skips command confirmation and auto-accepts buffer edits).
---@param enabled boolean
---@return boolean
function M.set_auto_approve(enabled)
  if type(state.agent) ~= "table" then
    state.agent = {}
  end
  state.agent.auto_approve = not not enabled
  return state.agent.auto_approve
end

--- Return whether agent auto-approve mode is currently enabled.
---@return boolean
function M.is_auto_approve()
  return type(state.agent) == "table" and state.agent.auto_approve == true
end

return M
