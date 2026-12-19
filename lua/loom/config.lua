local M = {}

M.defaults = {
  provider = "opencode_go",
  providers = {
    opencode_go = {
      adapter = "openai",
      base_url = "https://opencode.ai/inference/go/openai/v1",
      models_url = "https://opencode.ai/inference/go/v1/models",
      api_key_env = "OPENCODE_API_KEY",
      model = "kimi-k3",
      completion_model = "glm-5.3-flash",
    },
    openai = {
      adapter = "openai",
      base_url = "https://api.openai.com/v1",
      api_key_env = "OPENAI_API_KEY",
      model = "gpt-4o",
      completion_model = "gpt-4o-mini",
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
    debounce_ms = 300,
    max_prefix_lines = 120,
    max_suffix_lines = 40,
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
    keymaps = {
      toggle = "<leader>ac",
    },
  },
  timeout_ms = 60000,
  debug = false,
}

local state = vim.deepcopy(M.defaults)

--- Configure loom.nvim by deep-merging user options onto defaults.
---@param opts table|nil
---@return table
function M.setup(opts)
  state = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  return state
end

--- Return the active configuration table.
---@return table
function M.get()
  return state
end

--- Resolve a provider configuration by name (defaults to active provider).
--- Resolves `api_key` from explicit string, function, or `vim.env[cfg.api_key_env]`.
---@param name string|nil
---@return table|nil, string|nil
function M.get_provider(name)
  local provider_name = name or state.provider
  local raw = state.providers and state.providers[provider_name]
  if type(raw) ~= "table" then
    return nil, string.format("loom.nvim: unknown provider %q", tostring(provider_name))
  end

  local resolved = vim.deepcopy(raw)
  resolved.name = provider_name

  if type(resolved.base_url) == "string" then
    resolved.base_url = (resolved.base_url:gsub("/+$", ""))
  end
  if type(resolved.models_url) == "string" then
    resolved.models_url = (resolved.models_url:gsub("/+$", ""))
  end

  local api_key = nil
  if type(raw.api_key) == "function" then
    local ok, val = pcall(raw.api_key)
    if ok and type(val) == "string" and val ~= "" then
      api_key = val
    end
  elseif type(raw.api_key) == "string" and raw.api_key ~= "" then
    api_key = raw.api_key
  end

  if not api_key and type(raw.api_key_env) == "string" and raw.api_key_env ~= "" then
    local env_val = vim.env[raw.api_key_env]
    if type(env_val) == "string" and env_val ~= "" then
      api_key = env_val
    end
  end

  resolved.api_key = api_key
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
    return false, "loom.nvim: model must be a non-empty string"
  end

  local pname = provider_name or state.provider
  local provider = state.providers and state.providers[pname]
  if type(provider) ~= "table" then
    return false, string.format("loom.nvim: unknown provider %q", tostring(pname))
  end

  if role == "completion" then
    provider.completion_model = model
  elseif role == "all" then
    provider.model = model
    provider.completion_model = model
  else
    provider.model = model
  end

  return true
end

return M
