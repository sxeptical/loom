local M = {}

local ADAPTER_MODULES = {
  openai = "loom.providers.openai",
  anthropic = "loom.providers.anthropic",
  gemini = "loom.providers.gemini",
}

local function noop_handle()
  return {
    cancel = function() end,
    is_cancelled = function()
      return false
    end,
  }
end

local function is_local_url(url)
  if type(url) ~= "string" then
    return false
  end
  if url:match("^https?://%[::1%]") then
    return true
  end
  local host = url:match("^https?://([^/:?#]+)")
  if not host then
    return false
  end
  host = host:lower()
  return host == "localhost"
    or host == "127.0.0.1"
    or host == "0.0.0.0"
    or host:match("%.local$") ~= nil
end

local function resolve_provider(provider_opt)
  if type(provider_opt) == "table" then
    return provider_opt, nil
  end
  local config = require("loom.config")
  local ok, cfg, err = pcall(config.get_provider, provider_opt)
  if not ok then
    return nil, tostring(cfg)
  end
  if not cfg then
    return nil, err or ("Unknown provider: " .. tostring(provider_opt))
  end
  return cfg, nil
end

local function select_model(cfg, req)
  if type(req.model) == "string" and req.model ~= "" then
    return req.model
  end
  if req.role == "completion" and type(cfg.completion_model) == "string" and cfg.completion_model ~= "" then
    return cfg.completion_model
  end
  return cfg.model
end

local function check_api_key(cfg, target_url)
  if type(cfg.api_key) == "string" and cfg.api_key ~= "" then
    return true, nil
  end
  if is_local_url(target_url or cfg.base_url) then
    return true, nil
  end
  local provider_label = cfg.name or cfg.adapter or "provider"
  if type(cfg.api_key_env) == "string" and cfg.api_key_env ~= "" then
    return false,
      string.format(
        "Missing API key for %s. Set environment variable %s or configure api_key.",
        provider_label,
        cfg.api_key_env
      )
  end
  return false, string.format("Missing API key for %s.", provider_label)
end

local function get_timeout_ms(req, cfg)
  if req and req.timeout_ms ~= nil then
    return req.timeout_ms
  end
  if cfg and cfg.timeout_ms ~= nil then
    return cfg.timeout_ms
  end
  local ok, config = pcall(require, "loom.config")
  if ok and type(config.get) == "function" then
    local global_cfg = config.get()
    if type(global_cfg) == "table" then
      return global_cfg.timeout_ms
    end
  end
  return nil
end

--- Return the adapter module for a provider config table or adapter name.
---@param provider_cfg table|string
---@return table|nil adapter
---@return string|nil err
function M.get_adapter(provider_cfg)
  local adapter_name
  if type(provider_cfg) == "string" then
    adapter_name = provider_cfg
  elseif type(provider_cfg) == "table" then
    adapter_name = provider_cfg.adapter or "openai"
  else
    return nil, "Invalid provider configuration"
  end

  local mod_name = ADAPTER_MODULES[adapter_name]
  if not mod_name then
    return nil, "Unsupported provider adapter: " .. tostring(adapter_name)
  end
  return require(mod_name), nil
end

--- Normalize a provider's /models JSON response into a sorted, deduplicated list of model IDs.
---@param decoded any
---@return string[]
function M._normalize_models_response(decoded)
  local items
  if type(decoded) == "table" then
    if type(decoded.data) == "table" then
      items = decoded.data
    elseif type(decoded.models) == "table" then
      items = decoded.models
    elseif vim.islist(decoded) then
      items = decoded
    end
  end

  local seen = {}
  local models = {}
  for _, item in ipairs(items or {}) do
    local id
    if type(item) == "string" then
      id = item
    elseif type(item) == "table" then
      id = item.id or item.name or item.model
    end
    if type(id) == "string" and id ~= "" then
      id = id:gsub("^models/", "")
      if id ~= "" and not seen[id] then
        seen[id] = true
        table.insert(models, id)
      end
    end
  end

  table.sort(models)
  return models
end

--- Stream a chat/completion/edit request through the resolved LLM provider adapter.
---@param req table { messages, model?, role?, tools?, temperature?, max_tokens?, stop?, provider? }
---@param callbacks table { on_token?, on_reasoning?, on_tool_call?, on_done?, on_error? }
---@return table { cancel(), is_cancelled() }
function M.stream(req, callbacks)
  req = req or {}
  callbacks = callbacks or {}

  local function fail(message)
    if callbacks.on_error then
      callbacks.on_error({ message = message })
    end
    return noop_handle()
  end

  local cfg, cfg_err = resolve_provider(req.provider)
  if not cfg then
    return fail(cfg_err or "Failed to resolve provider")
  end

  local key_ok, key_err = check_api_key(cfg, cfg.base_url)
  if not key_ok then
    return fail(key_err)
  end

  local adapter, adapter_err = M.get_adapter(cfg)
  if not adapter then
    return fail(adapter_err)
  end

  local model = select_model(cfg, req)
  if type(model) ~= "string" or model == "" then
    return fail("No model configured for provider")
  end

  local resolved_req = vim.tbl_extend("force", {}, req, { model = model })
  local built = adapter.build_request(cfg, resolved_req)
  local handler = adapter.create_stream_handler(callbacks)

  local http = require("loom.http")
  return http.stream_request({
    url = built.url,
    method = built.method or "POST",
    headers = built.headers,
    body = built.body,
    timeout_ms = get_timeout_ms(req, cfg),
    on_sse = function(ev)
      handler.on_sse(ev)
    end,
    on_done = function()
      handler.on_finish()
    end,
    on_error = function(err)
      if callbacks.on_error then
        callbacks.on_error(err)
      end
    end,
  })
end

--- Fetch and normalize the list of available model IDs for a provider.
---@param opts table|nil { provider?, timeout_ms? } (also accepts callbacks as 1st arg)
---@param callbacks table|nil { on_done(models), on_error(err) }
---@return table { cancel(), is_cancelled() }
function M.list_models(opts, callbacks)
  if callbacks == nil and type(opts) == "table" and (type(opts.on_done) == "function" or type(opts.on_error) == "function") then
    callbacks = opts
    opts = {}
  end
  opts = opts or {}
  callbacks = callbacks or {}

  local function fail(message)
    if callbacks.on_error then
      callbacks.on_error({ message = message })
    end
    return noop_handle()
  end

  local cfg, cfg_err = resolve_provider(opts.provider)
  if not cfg then
    return fail(cfg_err or "Failed to resolve provider")
  end

  local url = cfg.models_url
  if type(url) ~= "string" or url == "" then
    local base = (cfg.base_url or ""):gsub("/+$", "")
    if base == "" then
      return fail("Provider has neither models_url nor base_url configured")
    end
    url = base .. "/models"
  end

  local key_ok, key_err = check_api_key(cfg, url)
  if not key_ok then
    return fail(key_err)
  end

  local adapter_name = cfg.adapter or "openai"
  local headers = {
    ["accept"] = "application/json",
  }
  if adapter_name == "anthropic" then
    headers["anthropic-version"] = cfg.anthropic_version or "2023-06-01"
    if type(cfg.api_key) == "string" and cfg.api_key ~= "" then
      headers["x-api-key"] = cfg.api_key
    end
  elseif adapter_name == "gemini" then
    if type(cfg.api_key) == "string" and cfg.api_key ~= "" then
      headers["x-goog-api-key"] = cfg.api_key
    end
  else
    if type(cfg.api_key) == "string" and cfg.api_key ~= "" then
      headers["authorization"] = "Bearer " .. cfg.api_key
    end
  end
  if type(cfg.headers) == "table" then
    for k, v in pairs(cfg.headers) do
      headers[k] = v
    end
  end

  local http = require("loom.http")
  return http.request_json({
    url = url,
    method = "GET",
    headers = headers,
    timeout_ms = get_timeout_ms(opts, cfg),
    on_done = function(decoded)
      local models = M._normalize_models_response(decoded)
      if callbacks.on_done then
        callbacks.on_done(models)
      end
    end,
    on_error = function(err)
      if callbacks.on_error then
        callbacks.on_error(err)
      end
    end,
  })
end

return M
