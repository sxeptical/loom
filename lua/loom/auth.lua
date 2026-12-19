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

local function strip_matching_quotes(val)
  local s = val
  while #s >= 2 do
    local first = s:sub(1, 1)
    local last = s:sub(-1, -1)
    if (first == '"' and last == '"') or (first == "'" and last == "'") then
      s = vim.trim(s:sub(2, -2))
    else
      break
    end
  end
  return s
end

--- Sanitize and validate an API key string.
--- Strips bracketed-paste / ANSI CSI escapes, invisible Unicode chars (BOM,
--- ZWSP, ZWNJ, ZWJ, WJ, NBSP), surrounding whitespace/matching quotes, and an
--- accidental leading `Bearer ` prefix. Rejects empty keys or keys containing
--- internal whitespace or ASCII control characters.
---@param raw any
---@return string|nil, string|nil
function M.sanitize_key(raw)
  if type(raw) ~= "string" then
    return nil, "loom: API key must be a non-empty string"
  end

  local s = raw
  -- Strip bracketed paste sequences explicitly and any ANSI CSI escape sequences.
  s = s:gsub("\27%[200~", "")
  s = s:gsub("\27%[201~", "")
  s = s:gsub("\27%[[0-9;?]*[ -/]*[@-~]", "")

  -- Strip invisible Unicode chars often copied from web consoles.
  s = s:gsub("\239\187\191", "") -- UTF-8 BOM / U+FEFF
  s = s:gsub("\226\128\139", "") -- ZWSP / U+200B
  s = s:gsub("\226\128\140", "") -- ZWNJ / U+200C
  s = s:gsub("\226\128\141", "") -- ZWJ / U+200D
  s = s:gsub("\226\129\160", "") -- Word Joiner / U+2060
  s = s:gsub("\194\160", " ") -- NBSP / U+00A0 -> ASCII space for trimming/validation

  s = vim.trim(s)
  s = strip_matching_quotes(s)
  s = s:gsub("^[Bb][Ee][Aa][Rr][Ee][Rr]%s+", "")
  s = vim.trim(s)
  s = strip_matching_quotes(s)

  if s == "" then
    return nil, "loom: API key must be a non-empty string"
  end

  if s:find("[%z\1-\31\127]") then
    return nil, "loom: API key contains invalid control characters"
  end

  if s:find("%s") then
    return nil, "loom: API key must not contain whitespace"
  end

  return s, nil
end

--- Return a safe masked representation of an API key (never exposing the raw key).
---@param key string|nil
---@return string
function M.mask_key(key)
  if type(key) ~= "string" or key == "" then
    return "<empty>"
  end
  local len = #key
  if len >= 12 then
    return string.format("%s...%s (%d chars)", key:sub(1, 6), key:sub(-4), len)
  end
  return string.format("*** (%d chars)", len)
end

--- Validate and normalize a provider name against configured providers.
--- Normalizes hyphens to underscores when matching a known provider
--- (e.g. `opencode-go` -> `opencode_go`).
---@param provider_name string
---@return string|nil, string|nil
function M.normalize_provider_name(provider_name)
  local pname = trim_non_empty(provider_name)
  if not pname then
    return nil, "loom: provider name must be a non-empty string"
  end

  local cfg = get_config().get()
  local providers = cfg and cfg.providers or {}
  if type(providers[pname]) == "table" then
    return pname, nil
  end

  local normalized = pname:gsub("%-", "_")
  if type(providers[normalized]) == "table" then
    return normalized, nil
  end

  local valid = {}
  for name, def in pairs(providers) do
    if type(def) == "table" then
      valid[#valid + 1] = name
    end
  end
  table.sort(valid)

  if #valid > 0 then
    return nil, string.format("loom: unknown provider %q (valid: %s)", pname, table.concat(valid, ", "))
  end
  return nil, string.format("loom: unknown provider %q", pname)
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
    return (M.sanitize_key(entry))
  end
  if type(entry) == "table" then
    for _, field in ipairs({ "key", "api_key", "apiKey", "token" }) do
      local cleaned = M.sanitize_key(entry[field])
      if cleaned then
        return cleaned
      end
    end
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

local function has_config_key(raw)
  if type(raw) ~= "table" then
    return false
  end
  if type(raw.api_key) == "function" then
    local ok, val = pcall(raw.api_key)
    if ok and M.sanitize_key(val) then
      return true
    end
  elseif type(raw.api_key) == "string" and M.sanitize_key(raw.api_key) then
    return true
  end
  return false
end

local function has_env_key(raw)
  if type(raw) ~= "table" or type(raw.api_key_env) ~= "string" or raw.api_key_env == "" then
    return false, nil
  end
  local env_val = vim.env[raw.api_key_env]
  if M.sanitize_key(env_val) then
    return true, raw.api_key_env
  end
  return false, raw.api_key_env
end

local function resolve_provider_key_source(provider_name, opts)
  local cfg = get_config().get()
  local raw = cfg.providers and cfg.providers[provider_name]

  if type(opts) == "table" and (opts.path ~= nil or opts.opencode_auth_file ~= nil) then
    if has_config_key(raw) then
      return true, "config"
    end

    local stored_key, stored_source = M.get_stored(provider_name, opts)
    if stored_key then
      return true, stored_source
    end

    if has_env_key(raw) then
      return true, "env"
    end

    local oc_key, oc_source = M.get_opencode_cli(provider_name, opts)
    if oc_key then
      return true, oc_source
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
  if not has_key then
    return "not set"
  end

  local label = string.format("configured (%s)", source or "unknown")
  if source == "config" then
    local stored = M.get_stored(provider_name, opts)
    if stored then
      label = label .. " [shadows auth_file]"
    end
  elseif source == "auth_file" then
    local cfg = get_config().get()
    local raw = cfg.providers and cfg.providers[provider_name]
    local env_set, env_name = has_env_key(raw)
    if env_set and env_name then
      label = string.format("%s [overrides env %s]", label, env_name)
    end
  end
  return label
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

--- Resolve a stored API key for `provider_name` from loom's auth.json only.
---@param provider_name string
---@param opts table|nil
---@return string|nil, string|nil
function M.get_stored(provider_name, opts)
  local pname = trim_non_empty(provider_name)
  if not pname then
    return nil, nil
  end

  local data = M.load(opts)
  local entry = data[pname]
  if entry == nil and pname:find("-", 1, true) then
    entry = data[pname:gsub("%-", "_")]
  end

  local raw_key = nil
  if type(entry) == "table" then
    raw_key = entry.api_key
  elseif type(entry) == "string" then
    raw_key = entry
  end

  local key = M.sanitize_key(raw_key)
  if key then
    return key, "auth_file"
  end

  return nil, nil
end

--- Resolve an API key for `opencode_go` from OpenCode CLI's auth.json fallback.
---@param provider_name string
---@param opts table|nil
---@return string|nil, string|nil
function M.get_opencode_cli(provider_name, opts)
  local pname = trim_non_empty(provider_name)
  if not pname then
    return nil, nil
  end
  if pname ~= "opencode_go" and pname:gsub("%-", "_") ~= "opencode_go" then
    return nil, nil
  end

  local oc_data = read_json_table(M.opencode_path(opts))
  for _, candidate in ipairs({ "opencode-go", "opencode_go", "opencode" }) do
    local oc_key = extract_opencode_key(oc_data[candidate])
    if oc_key then
      return oc_key, "opencode_cli"
    end
  end

  return nil, nil
end

--- Resolve a stored API key for `provider_name`.
--- Checks loom's auth.json first, then falls back to OpenCode CLI auth.json for `opencode_go`.
---@param provider_name string
---@param opts table|nil
---@return string|nil, string|nil
function M.get(provider_name, opts)
  local stored_key, stored_source = M.get_stored(provider_name, opts)
  if stored_key then
    return stored_key, stored_source
  end

  return M.get_opencode_cli(provider_name, opts)
end

--- Validate and store an API key for `provider_name` in auth.json.
---@param provider_name string
---@param api_key string
---@param opts table|nil
---@return boolean, string|nil
function M.set(provider_name, api_key, opts)
  local pname, pname_err = M.normalize_provider_name(provider_name)
  if not pname then
    return false, pname_err
  end

  local cleaned, key_err = M.sanitize_key(api_key)
  if not cleaned then
    return false, key_err
  end

  local data = M.load(opts)
  data[pname] = {
    api_key = cleaned,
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
  if data[pname] == nil then
    local normalized = M.normalize_provider_name(pname)
    if normalized then
      pname = normalized
    end
  end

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

    if trim_non_empty(raw_key) == nil then
      vim.notify("loom: cancelled API key entry for " .. provider, vim.log.levels.INFO)
      return false, "cancelled"
    end

    local cleaned, key_err = M.sanitize_key(raw_key)
    if not cleaned then
      if key_err == "loom: API key must be a non-empty string" then
        vim.notify("loom: cancelled API key entry for " .. provider, vim.log.levels.INFO)
        return false, "cancelled"
      end
      vim.notify(key_err or ("loom: invalid API key for " .. provider), vim.log.levels.ERROR)
      return false, key_err
    end

    local ok_set, err = M.set(provider, cleaned, opts)
    if not ok_set then
      vim.notify(err or ("loom: failed to save API key for " .. provider), vim.log.levels.ERROR)
      return false, err
    end

    vim.notify(
      string.format("loom: saved API key for %s (%s)", provider, M.mask_key(cleaned)),
      vim.log.levels.INFO
    )

    local cfg = get_config().get()
    local raw = cfg.providers and cfg.providers[provider]
    if has_config_key(raw) then
      vim.notify(
        string.format(
          "loom: warning: explicit config api_key is set and shadows the saved auth.json key for %s",
          provider
        ),
        vim.log.levels.WARN
      )
    end

    return true, nil
  end

  local explicit = trim_non_empty(provider_name)
  if explicit then
    local normalized, norm_err = M.normalize_provider_name(explicit)
    if not normalized then
      vim.notify(norm_err, vim.log.levels.ERROR)
      return false, norm_err
    end
    return prompt_for_provider(normalized)
  end

  local names = ordered_provider_names()
  if #names == 0 then
    local msg = "loom: no providers configured"
    vim.notify(msg, vim.log.levels.ERROR)
    return false, msg
  end

  local active = get_config().get().provider
  local result_ok, result_err = nil, nil
  local use_injected_input = type(opts.input_fn) == "function"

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
    if use_injected_input then
      result_ok, result_err = prompt_for_provider(choice)
    else
      vim.schedule(function()
        prompt_for_provider(choice)
      end)
    end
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
