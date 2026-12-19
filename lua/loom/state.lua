local uv = vim.uv or vim.loop

local M = {}

local DIR_MODE = tonumber("700", 8)
local FILE_MODE = tonumber("644", 8)

local function get_config()
  return require("loom.config")
end

local function expand_home(path)
  if type(path) == "string" and path:sub(1, 1) == "~" then
    return vim.fn.expand(path)
  end
  return path
end

local function is_disabled(opts)
  if type(opts) == "table" and opts.path ~= nil then
    return opts.path == false
  end
  local cfg = get_config().get()
  return type(cfg) == "table" and cfg.state_file == false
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

--- Return the resolved loom state file path.
---@param opts table|nil
---@return string
function M.path(opts)
  if type(opts) == "table" and type(opts.path) == "string" and opts.path ~= "" then
    return expand_home(opts.path)
  end

  local cfg = get_config().get()
  if type(cfg) == "table" and type(cfg.state_file) == "string" and cfg.state_file ~= "" then
    return expand_home(cfg.state_file)
  end

  return vim.fs.joinpath(vim.fn.stdpath("data"), "loom", "state.json")
end

--- Read loom state.json safely. Returns `{}` if missing, malformed, or disabled.
---@param opts table|nil
---@return table
function M.load(opts)
  if is_disabled(opts) then
    return {}
  end
  return read_json_table(M.path(opts))
end

--- Persist state data atomically to state.json via temp file + rename.
---@param data table
---@param opts table|nil
---@return boolean, string|nil
function M.save(data, opts)
  if type(data) ~= "table" then
    return false, "loom: state data must be a table"
  end

  if is_disabled(opts) then
    return false, "loom: state persistence is disabled"
  end

  local file_path = M.path(opts)
  local dir = vim.fs.dirname(file_path)
  if type(dir) ~= "string" or dir == "" then
    return false, "loom: invalid state file path"
  end

  local dir_stat = uv.fs_stat(dir)
  if not dir_stat then
    local ok_mkdir = pcall(vim.fn.mkdir, dir, "p", DIR_MODE)
    dir_stat = uv.fs_stat(dir)
    if not ok_mkdir or not dir_stat or dir_stat.type ~= "directory" then
      return false, "loom: failed to create state directory"
    end
  elseif dir_stat.type ~= "directory" then
    return false, "loom: state directory path is not a directory"
  end

  local payload = next(data) == nil and vim.empty_dict() or data
  local ok_encode, encoded = pcall(vim.json.encode, payload)
  if not ok_encode or type(encoded) ~= "string" then
    return false, "loom: failed to encode state data"
  end

  local tmp_path = string.format("%s.tmp.%d.%d", file_path, uv.os_getpid(), uv.hrtime())
  local fd = uv.fs_open(tmp_path, "w", FILE_MODE)
  if not fd then
    return false, "loom: failed to open state file for writing"
  end

  local content = encoded .. "\n"
  local written = uv.fs_write(fd, content, -1)
  local closed = uv.fs_close(fd)
  if not written or written < #content or not closed then
    pcall(uv.fs_unlink, tmp_path)
    return false, "loom: failed to write state file"
  end

  local renamed = uv.fs_rename(tmp_path, file_path)
  if not renamed then
    pcall(uv.fs_unlink, tmp_path)
    return false, "loom: failed to replace state file"
  end

  return true, nil
end

--- Return persisted model selections for `provider_name`, or `nil` if none exist.
---@param provider_name string
---@param opts table|nil
---@return { model?: string, completion_model?: string }|nil
function M.get_provider_models(provider_name, opts)
  if type(provider_name) ~= "string" or vim.trim(provider_name) == "" then
    return nil
  end

  local data = M.load(opts)
  local providers = data.providers
  if type(providers) ~= "table" then
    return nil
  end

  local entry = providers[provider_name]
  if type(entry) ~= "table" then
    return nil
  end

  local result = {}
  if type(entry.model) == "string" and entry.model ~= "" then
    result.model = entry.model
  end
  if type(entry.completion_model) == "string" and entry.completion_model ~= "" then
    result.completion_model = entry.completion_model
  end

  if next(result) == nil then
    return nil
  end
  return result
end

--- Persist a provider's model selection for a role ("completion", "all", or default "chat"/"edit").
---@param provider_name string
---@param model string
---@param role string|nil
---@param opts table|nil
---@return boolean, string|nil
function M.set_provider_model(provider_name, model, role, opts)
  if type(provider_name) ~= "string" or vim.trim(provider_name) == "" then
    return false, "loom: provider name must be a non-empty string"
  end
  if type(model) ~= "string" or model == "" then
    return false, "loom: model must be a non-empty string"
  end

  if is_disabled(opts) then
    return false, "loom: state persistence is disabled"
  end

  local data = M.load(opts)
  if type(data.providers) ~= "table" or (vim.islist(data.providers) and #data.providers > 0) then
    data.providers = {}
  end
  if type(data.providers[provider_name]) ~= "table" then
    data.providers[provider_name] = {}
  end

  local entry = data.providers[provider_name]
  if role == "completion" then
    entry.completion_model = model
  elseif role == "all" then
    entry.model = model
    entry.completion_model = model
  else
    entry.model = model
  end

  return M.save(data, opts)
end

--- Clear all persisted state from state.json.
---@param opts table|nil
---@return boolean, string|nil
function M.clear(opts)
  if is_disabled(opts) then
    return false, "loom: state persistence is disabled"
  end
  return M.save({}, opts)
end

return M
