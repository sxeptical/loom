local uv = vim.uv or vim.loop

local M = {}

local DIR_MODE = tonumber("700", 8)
local FILE_MODE = tonumber("600", 8)

local function get_config()
  return require("loom.config")
end

local function trim_non_empty(val)
  if type(val) ~= "string" then
    return nil
  end
  local trimmed = vim.trim(val)
  if trimmed == "" then
    return nil
  end
  return trimmed
end

local function expand_home(path)
  if type(path) == "string" and path:sub(1, 1) == "~" then
    return vim.fn.expand(path)
  end
  return path
end

local function read_json_table(file_path)
  if type(file_path) ~= "string" or file_path == "" then
    return {}
  end

  local fd = uv.fs_open(file_path, "r", tonumber("666", 8))
  if not fd then
    return {}
  end

  local stat = uv.fs_fstat(fd)
  if not stat or stat.type ~= "file" or (stat.size or 0) <= 0 then
    pcall(uv.fs_close, fd)
    return {}
  end

  local raw = uv.fs_read(fd, stat.size, 0)
  pcall(uv.fs_close, fd)

  if type(raw) ~= "string" or vim.trim(raw) == "" then
    return {}
  end

  local ok, decoded = pcall(vim.json.decode, raw)
  if not ok or type(decoded) ~= "table" then
    return {}
  end
  if vim.islist(decoded) and #decoded > 0 then
    return {}
  end

  return decoded
end

local function extract_opencode_key(entry)
  if type(entry) == "string" then
    return trim_non_empty(entry)
  end
  if type(entry) == "table" then
    return trim_non_empty(entry.key)
      or trim_non_empty(entry.api_key)
      or trim_non_empty(entry.apiKey)
      or trim_non_empty(entry.token)
  end
  return nil
end

local function ordered_provider_names()
  local cfg = get_config().get()
  local providers = cfg.providers or {}
  local active = cfg.provider

  local names = {}
  local seen = {}
  if type(active) == "string" and type(providers[active]) == "table" then
    names[#names + 1] = active
    seen[active] = true
  end

  local rest = {}
  for name, def in pairs(providers) do
    if not seen[name] and type(def) == "table" then
      rest[#rest + 1] = name
    end
  end
  table.sort(rest)

  for _, name in ipairs(rest) do
    names[#names + 1] = name
  end

  return names
end

local function resolve_provider_key_source(provider_name, opts)
  local cfg = get_config().get()
  local raw = cfg.providers and cfg.providers[provider_name]

  if type(opts) == "table" and (opts.path ~= nil or opts.opencode_auth_file ~= nil) then
    if type(raw) == "table" then
      if type(raw.api_key) == "function" then
        local ok, val = pcall(raw.api_key)
        if ok and type(val) == "string" and val ~= "" then
          return true, "config"
        end
      elseif type(raw.api_key) == "string" and raw.api_key ~= "" then
        return true, "config"
      end

      if type(raw.api_key_env) == "string" and raw.api_key_env ~= "" then
        local env_val = vim.env[raw.api_key_env]
        if type(env_val) == "string" and env_val ~= "" then
          return true, "env"
        end
      end
    end

    local key, source = M.get(provider_name, opts)
    if key then
      return true, source
    end
    return false, nil
  end

  local provider = get_config().get_provider(provider_name)
  if provider and provider.api_key then
    return true, provider.api_key_source
  end
  return false, nil
end

local function format_status_label(provider_name, opts)
  local has_key, source = resolve_provider_key_source(provider_name, opts)
  if has_key then
    return string.format("configured (%s)", source or "unknown")
  end
  return "not set"
end

--- Return the resolved loom auth file path.
---@param opts table|nil
---@return string
function M.path(opts)
  if type(opts) == "table" and type(opts.path) == "string" and opts.path ~= "" then
    return expand_home(opts.path)
  end

  local cfg = get_config().get()
  if type(cfg.auth_file) == "string" and cfg.auth_file ~= "" then
    return expand_home(cfg.auth_file)
  end

  return vim.fs.joinpath(vim.fn.stdpath("data"), "loom", "auth.json")
end

--- Return the resolved OpenCode CLI auth file path.
---@param opts table|nil
---@return string
function M.opencode_path(opts)
  if type(opts) == "table" and type(opts.opencode_auth_file) == "string" and opts.opencode_auth_file ~= "" then
    return expand_home(opts.opencode_auth_file)
  end

  local cfg = get_config().get()
  if type(cfg.opencode_auth_file) == "string" and cfg.opencode_auth_file ~= "" then
    return expand_home(cfg.opencode_auth_file)
  end

  local xdg_data = vim.env.XDG_DATA_HOME
  if type(xdg_data) ~= "string" or xdg_data == "" then
    xdg_data = vim.fs.joinpath(vim.env.HOME or "", ".local/share")
  end
  return vim.fs.joinpath(xdg_data, "opencode", "auth.json")
end

--- Read loom auth.json safely. Returns `{}` if missing or malformed.
---@param opts table|nil
---@return table
function M.load(opts)
  return read_json_table(M.path(opts))
end

--- Persist auth data to auth.json with 0700 parent directory and 0600 file permissions.
---@param data table
---@param opts table|nil
---@return boolean, string|nil
function M.save(data, opts)
  if type(data) ~= "table" then
    return false, "loom: auth data must be a table"
  end

  local file_path = M.path(opts)
  local dir = vim.fs.dirname(file_path)
  if type(dir) ~= "string" or dir == "" then
    return false, "loom: invalid auth file path"
  end

  local dir_stat = uv.fs_stat(dir)
  if not dir_stat then
    local ok_mkdir = pcall(vim.fn.mkdir, dir, "p", DIR_MODE)
    dir_stat = uv.fs_stat(dir)
    if not ok_mkdir or not dir_stat or dir_stat.type ~= "directory" then
      return false, "loom: failed to create auth directory"
    end
    pcall(uv.fs_chmod, dir, DIR_MODE)
  elseif dir_stat.type ~= "directory" then
    return false, "loom: auth directory path is not a directory"
  end

  local payload = next(data) == nil and vim.empty_dict() or data
  local ok_encode, encoded = pcall(vim.json.encode, payload)
  if not ok_encode or type(encoded) ~= "string" then
    return false, "loom: failed to encode auth data"
  end

  local tmp_path = string.format("%s.tmp.%d.%d", file_path, uv.os_getpid(), uv.hrtime())
  local fd = uv.fs_open(tmp_path, "w", FILE_MODE)
  if not fd then
    return false, "loom: failed to open auth file for writing"
  end

  pcall(uv.fs_chmod, tmp_path, FILE_MODE)

  local content = encoded .. "\n"
  local written = uv.fs_write(fd, content, -1)
  local closed = uv.fs_close(fd)
  if not written or written < #content or not closed then
    pcall(uv.fs_unlink, tmp_path)
    return false, "loom: failed to write auth file"
  end

  local renamed = uv.fs_rename(tmp_path, file_path)
  if not renamed then
    pcall(uv.fs_unlink, tmp_path)
    return false, "loom: failed to replace auth file"
  end

  local chmod_ok = uv.fs_chmod(file_path, FILE_MODE)
  if not chmod_ok then
    return false, "loom: failed to enforce 0600 permissions on auth file"
  end

  return true, nil
end

--- Resolve a stored API key for `provider_name`.
--- Checks loom's auth.json first, then falls back to OpenCode CLI auth.json for `opencode_go`.
---@param provider_name string
---@param opts table|nil
---@return string|nil, string|nil
function M.get(provider_name, opts)
  local pname = trim_non_empty(provider_name)
  if not pname then
    return nil, nil
  end

  local data = M.load(opts)
  local entry = data[pname]
  local key
  if type(entry) == "table" then
    key = trim_non_empty(entry.api_key)
  elseif type(entry) == "string" then
    key = trim_non_empty(entry)
  end
  if key then
    return key, "auth_file"
  end

  if pname == "opencode_go" then
    local oc_data = read_json_table(M.opencode_path(opts))
    for _, candidate in ipairs({ "opencode-go", "opencode_go", "opencode" }) do
      local oc_key = extract_opencode_key(oc_data[candidate])
      if oc_key then
        return oc_key, "opencode_cli"
      end
    end
  end

  return nil, nil
end

--- Validate and store an API key for `provider_name` in auth.json.
---@param provider_name string
---@param api_key string
---@param opts table|nil
---@return boolean, string|nil
function M.set(provider_name, api_key, opts)
  local pname = trim_non_empty(provider_name)
  if not pname then
    return false, "loom: provider name must be a non-empty string"
  end

  local trimmed = trim_non_empty(api_key)
  if not trimmed then
    return false, "loom: API key must be a non-empty string"
  end

  local data = M.load(opts)
  data[pname] = {
    api_key = trimmed,
    updated_at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
  }
  return M.save(data, opts)
end

--- Remove a stored API key for `provider_name` from auth.json.
---@param provider_name string
---@param opts table|nil
---@return boolean, string|nil
function M.delete(provider_name, opts)
  local pname = trim_non_empty(provider_name)
  if not pname then
    return false, "loom: provider name must be a non-empty string"
  end

  local data = M.load(opts)
  data[pname] = nil
  return M.save(data, opts)
end

--- Clear all stored API keys from auth.json.
---@param opts table|nil
---@return boolean, string|nil
function M.clear(opts)
  return M.save({}, opts)
end

--- Interactively prompt for a provider (if omitted) and API key, saving it securely.
---@param provider_name string|nil
---@param opts table|nil
---@return boolean|nil, string|nil
function M.prompt_set(provider_name, opts)
  opts = opts or {}

  local function prompt_for_provider(provider)
    local prompt = "Loom API key for " .. provider .. ": "
    local input_fn = type(opts.input_fn) == "function" and opts.input_fn or vim.fn.inputsecret

    local ok_in, raw_key = pcall(input_fn, prompt)
    if not ok_in or type(raw_key) ~= "string" then
      vim.notify("loom: cancelled API key entry for " .. provider, vim.log.levels.INFO)
      return false, "cancelled"
    end

    local trimmed = trim_non_empty(raw_key)
    if not trimmed then
      vim.notify("loom: cancelled API key entry for " .. provider, vim.log.levels.INFO)
      return false, "cancelled"
    end

    local ok_set, err = M.set(provider, trimmed, opts)
    if not ok_set then
      vim.notify(err or ("loom: failed to save API key for " .. provider), vim.log.levels.ERROR)
      return false, err
    end

    vim.notify(
      string.format("loom: saved API key for %s", provider),
      vim.log.levels.INFO
    )
    return true, nil
  end

  local explicit = trim_non_empty(provider_name)
  if explicit then
    return prompt_for_provider(explicit)
  end

  local names = ordered_provider_names()
  if #names == 0 then
    local msg = "loom: no providers configured"
    vim.notify(msg, vim.log.levels.ERROR)
    return false, msg
  end

  local active = get_config().get().provider
  local result_ok, result_err = nil, nil

  vim.ui.select(names, {
    prompt = "Loom auth: select provider",
    format_item = function(name)
      local status = format_status_label(name, opts)
      if name == active then
        return string.format("%s [active] - %s", name, status)
      end
      return string.format("%s - %s", name, status)
    end,
  }, function(choice)
    if not choice then
      return
    end
    result_ok, result_err = prompt_for_provider(choice)
  end)

  return result_ok, result_err
end

--- Build status lines listing each configured provider's auth state without exposing keys.
---@param opts table|nil
---@return string[]
function M.status_lines(opts)
  local cfg = get_config().get()
  local active = cfg.provider
  local names = ordered_provider_names()

  local lines = {
    "loom auth status:",
    string.format("  auth_file: %s", M.path(opts)),
  }

  for _, name in ipairs(names) do
    local marker = (name == active) and "*" or " "
    local label = format_status_label(name, opts)
    lines[#lines + 1] = string.format("  %s %-14s %s", marker, name .. ":", label)
  end

  return lines
end

--- Display provider authentication status via `vim.notify` without exposing raw keys.
---@param opts table|nil
---@return string
function M.show_status(opts)
  local summary = table.concat(M.status_lines(opts), "\n")
  vim.notify(summary, vim.log.levels.INFO)
  return summary
end

return M
