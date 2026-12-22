local M = {}

local uv = vim.uv or vim.loop
local default_opencode_session_id = nil
local fallback_counter = 0

local ADAPTER_MODULES = {
  openai = "loom.providers.openai",
  anthropic = "loom.providers.anthropic",
  gemini = "loom.providers.gemini",
}

local function random_hex(num_bytes)
  if uv and type(uv.random) == "function" then
    local ok, bytes = pcall(uv.random, num_bytes)
    if ok and type(bytes) == "string" and #bytes == num_bytes then
      return (bytes:gsub(".", function(c)
        return string.format("%02x", string.byte(c))
      end))
    end
  end

  fallback_counter = fallback_counter + 1
  local hr = (uv and type(uv.hrtime) == "function") and uv.hrtime() or (os.time() * 1000000)
  local parts = {}
  local state = hr + fallback_counter * 2654435761
  for i = 1, num_bytes do
    local b = (math.random(0, 255) + (state % 256)) % 256
    state = math.floor(state / 16) + i * 37
    parts[i] = string.format("%02x", b)
  end
  return table.concat(parts)
end

--- Generate a random unique session or request ID (e.g., `loom_<32-hex>`).
---@param prefix string|nil Optional prefix (defaults to `"loom"`)
---@return string
function M.new_session_id(prefix)
  local pfx = (type(prefix) == "string" and prefix ~= "") and prefix or "loom"
  return pfx .. "_" .. random_hex(16)
end

local function is_opencode_request(cfg, url)
  if type(cfg) == "table" and cfg.name == "opencode_go" then
    return true
  end
  if type(url) ~= "string" or url == "" then
    return false
  end
  local authority = url:match("^https?://([^/?#]+)")
  if not authority then
    return false
  end
  authority = authority:gsub("^.*@", "")
  local host = authority:match("^([^:]+)")
  if not host then
    return false
  end
  host = host:lower()
  return host == "opencode.ai" or host:match("%.opencode%.ai$") ~= nil
end

M._is_opencode_request = is_opencode_request

local function set_header_if_missing(headers, name, value)
  local target = tostring(name):lower()
  for k, v in pairs(headers) do
    if tostring(k):lower() == target then
      if v ~= nil and tostring(v) ~= "" then
        return
      end
      headers[k] = nil
    end
  end
  headers[name] = value
end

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

local function merge_headers(base, overrides)
  if type(overrides) ~= "table" then
    return base
  end
  for k, v in pairs(overrides) do
    local lk = tostring(k):lower()
    for existing_k in pairs(base) do
      if tostring(existing_k):lower() == lk and existing_k ~= k then
        base[existing_k] = nil
      end
    end
    base[k] = v
  end
  return base
end

local function enrich_auth_error(err, cfg)
  if type(err) ~= "table" then
    return err
  end
  if err.status ~= 401 and err.status ~= 403 then
    return err
  end

  local provider_label = (type(cfg) == "table" and (cfg.name or cfg.adapter)) or "unknown"
  local key_source = (type(cfg) == "table" and cfg.api_key_source) or "none"
  local base_msg = type(err.message) == "string" and err.message or tostring(err.message or ("HTTP " .. tostring(err.status)))

  local enriched = vim.tbl_extend("force", {}, err)
  enriched.provider = provider_label
  enriched.api_key_source = key_source
  if not base_msg:find("key_source=", 1, true) then
    enriched.message = string.format(
      "%s (provider=%s, key_source=%s; check :LoomStatus or :LoomAuth)",
      base_msg,
      provider_label,
      key_source
    )
  end
  return enriched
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
---@param req table { messages, model?, role?, tools?, temperature?, max_tokens?, stop?, provider?, session_id? }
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

  -- Identifies who produced a reply. Provider tables passed in directly may have no name.
  local origin = string.format("%s|%s", cfg.name or "", cfg.base_url or "")
  local resolved_req = vim.tbl_extend("force", {}, req, { model = model, origin = origin })
  local build_ok, built = pcall(adapter.build_request, cfg, resolved_req)
  if not build_ok then
    return fail(tostring(built))
  end
  if type(built) ~= "table" then
    return fail("Provider adapter returned invalid request")
  end
  if is_opencode_request(cfg, built.url) then
    built.headers = built.headers or {}
    local session_id = req.session_id
    if type(session_id) ~= "string" or session_id == "" then
      if not default_opencode_session_id then
        default_opencode_session_id = M.new_session_id("loom")
      end
      session_id = default_opencode_session_id
    end
    set_header_if_missing(built.headers, "x-opencode-session", session_id)
    set_header_if_missing(built.headers, "x-opencode-request", M.new_session_id("req"))
    set_header_if_missing(built.headers, "x-opencode-client", "loom")
  end

  -- The first result is final. Stop the request then: a server may keep the connection open.
  local settled = false
  local handle = nil
  local function settle()
    if settled then
      return false
    end
    settled = true
    if type(handle) == "table" and type(handle.cancel) == "function" then
      handle.cancel()
    end
    return true
  end
  local function on_error(err)
    if settle() and callbacks.on_error then
      callbacks.on_error(err)
    end
  end
  local handler = adapter.create_stream_handler(vim.tbl_extend("force", callbacks, {
    on_done = function(res)
      if not settle() then
        return
      end
      if type(res) == "table" then
        res.origin = origin
      end
      if callbacks.on_done then
        callbacks.on_done(res)
      end
    end,
    on_error = on_error,
  }))

  local http = require("loom.http")
  local stream_ok, stream_handle = pcall(http.stream_request, {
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
      on_error(enrich_auth_error(err, cfg))
    end,
  })
  if not stream_ok then
    if settled then
      error(stream_handle, 0)
    end
    on_error({ message = tostring(stream_handle) })
    return noop_handle()
  end
  handle = stream_handle
  if settled and type(handle) == "table" and type(handle.cancel) == "function" then
    handle.cancel()
  end
  return handle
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
    ["Accept"] = "application/json",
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
      headers["Authorization"] = "Bearer " .. cfg.api_key
    end
  end
  merge_headers(headers, cfg.headers)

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
        callbacks.on_error(enrich_auth_error(err, cfg))
      end
    end,
  })
end

return M
