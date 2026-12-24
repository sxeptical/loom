local config = require("loom.config")

local M = {}

local uv = vim.uv or vim.loop

--- Optional transport override for offline testing.
--- May be:
--- - `nil` (default): uses `vim.system` with `curl`.
--- - `function(cmd, sys_opts, on_exit)`: replaces `vim.system` spawn directly.
--- - `table`: may provide `spawn(cmd, sys_opts, on_exit)`, `stream_request(opts)`,
---   and/or `request_json(opts)`.
---@type table|function|nil
M._transport = nil

local UTF8_BOM = "\239\187\191"
local CURL_TIMEOUT_EXIT = 28

--- Create an incremental Server-Sent Events (SSE) parser.
--- Handles arbitrary chunk boundaries (including `\r\n` split across chunks),
--- multi-line `data:`, `event:`, and ignores `:` comments.
--- Dispatches `{ event = string|nil, data = string }` to `on_event`.
---@param on_event fun(ev: { event: string|nil, data: string })
---@return { feed: fun(chunk: string|nil), finish: fun() }
function M.create_sse_parser(on_event)
  local buf = ""
  local bom_checked = false
  local current_event = nil
  local data_lines = {}

  local function dispatch()
    if #data_lines > 0 then
      local ev = {
        event = current_event,
        data = table.concat(data_lines, "\n"),
      }
      current_event = nil
      data_lines = {}
      if on_event then
        on_event(ev)
      end
    else
      current_event = nil
    end
  end

  local function process_line(line)
    if line == "" then
      dispatch()
      return
    end

    -- Ignore SSE comments starting with ':'
    if line:sub(1, 1) == ":" then
      return
    end

    local colon = line:find(":", 1, true)
    local field, value
    if colon then
      field = line:sub(1, colon - 1)
      value = line:sub(colon + 1)
      if value:sub(1, 1) == " " then
        value = value:sub(2)
      end
    else
      field = line
      value = ""
    end

    if field == "data" then
      data_lines[#data_lines + 1] = value
    elseif field == "event" then
      current_event = value ~= "" and value or nil
    end
  end

  local function process_buffer(is_final)
    if not bom_checked then
      if #buf >= 3 then
        if buf:sub(1, 3) == UTF8_BOM then
          buf = buf:sub(4)
        end
        bom_checked = true
      elseif is_final then
        bom_checked = true
      elseif UTF8_BOM:sub(1, #buf) == buf then
        -- Wait for more bytes in case this is a split UTF-8 BOM
        return
      else
        bom_checked = true
      end
    end

    while true do
      local cr_pos = buf:find("\r", 1, true)
      local lf_pos = buf:find("\n", 1, true)
      local nl_pos
      local skip = 1

      if cr_pos and (not lf_pos or cr_pos < lf_pos) then
        if cr_pos == #buf and not is_final then
          -- Defer trailing '\r' in case the next chunk begins with '\n'
          break
        end
        nl_pos = cr_pos
        if buf:sub(cr_pos + 1, cr_pos + 1) == "\n" then
          skip = 2
        end
      elseif lf_pos then
        nl_pos = lf_pos
        skip = 1
      else
        break
      end

      local line = buf:sub(1, nl_pos - 1)
      buf = buf:sub(nl_pos + skip)
      process_line(line)
    end
  end

  return {
    feed = function(chunk)
      if type(chunk) ~= "string" or chunk == "" then
        return
      end
      buf = buf .. chunk
      process_buffer(false)
    end,
    finish = function()
      process_buffer(true)
      if buf ~= "" then
        local trailing = buf
        buf = ""
        process_line(trailing)
      end
      dispatch()
    end,
  }
end

local function find_header_end(buf)
  local crlf_s, crlf_e = buf:find("\r\n\r\n", 1, true)
  local lf_s, lf_e = buf:find("\n\n", 1, true)
  if crlf_s and (not lf_s or crlf_s < lf_s) then
    return crlf_s, crlf_e
  elseif lf_s then
    return lf_s, lf_e
  end
  return nil, nil
end

local function is_intermediate_response(status, reason)
  if not status then
    return false
  end
  if status >= 100 and status < 200 then
    return true
  end
  if status == 200 and type(reason) == "string" and reason:lower():find("connection established", 1, true) then
    return true
  end
  return false
end

local function parse_header_block(block)
  local status = nil
  local reason = ""
  local headers = {}

  for line in (block .. "\n"):gmatch("(.-)\r?\n") do
    if status == nil then
      if line ~= "" then
        local code_str, reason_str = line:match("^HTTP/[%d%.]+%s+(%d%d%d)%s*(.*)$")
        if code_str then
          status = tonumber(code_str)
          reason = reason_str or ""
        end
      end
    elseif line ~= "" then
      local k, v = line:match("^([^:]+):%s*(.-)%s*$")
      if k then
        local lk = k:lower()
        if headers[lk] then
          headers[lk] = headers[lk] .. ", " .. v
        else
          headers[lk] = v
        end
      end
    end
  end

  return status, reason, headers
end

--- Create an incremental HTTP header parser for `curl -i` output.
--- Skips intermediate blocks (`100 Continue`, proxy `200 Connection established`)
--- and emits the final status, headers, and any initial body bytes.
---@return table
local function create_header_parser()
  local buf = ""
  local done = false
  local status = nil
  local headers = {}

  return {
    is_done = function()
      return done
    end,
    get_status = function()
      return status
    end,
    get_headers = function()
      return headers
    end,
    --- Feed stdout bytes. Returns `(headers_just_completed_or_done, body_chunk)`.
    ---@param chunk string
    ---@return boolean, string|nil
    feed = function(chunk)
      if done then
        return true, chunk
      end
      buf = buf .. chunk

      while not done do
        local s, e = find_header_end(buf)
        if not s then
          return false, nil
        end

        local block = buf:sub(1, s - 1)
        buf = buf:sub(e + 1)

        local code, reason, parsed_headers = parse_header_block(block)
        if is_intermediate_response(code, reason) then
          -- Discard informational/proxy header block and continue to next block
        else
          status = code
          headers = parsed_headers
          done = true
          local rest = buf
          buf = ""
          return true, rest ~= "" and rest or nil
        end
      end

      return true, nil
    end,
    --- Finalize if EOF occurred before a header terminator.
    finalize = function()
      if done or buf == "" then
        return
      end
      local code, reason, parsed_headers = parse_header_block(buf)
      if code and not is_intermediate_response(code, reason) then
        status = code
        headers = parsed_headers
        done = true
        buf = ""
      end
    end,
  }
end

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function get_spawn_fn()
  if type(M._transport) == "function" then
    return M._transport
  end
  if type(M._transport) == "table" and type(M._transport.spawn) == "function" then
    return M._transport.spawn
  end
  return vim.system
end

-- curl limits the length of a config line: 10 MiB in current versions, much less in older ones.
local MAX_CONFIG_BODY_BYTES = 64 * 1024

-- Requests in progress. curl outlives Neovim, so they have to be cancelled before it exits.
local active = {}

vim.api.nvim_create_autocmd("VimLeavePre", {
  group = vim.api.nvim_create_augroup("LoomHttp", { clear = true }),
  callback = function()
    for handle in pairs(active) do
      handle.cancel()
    end
  end,
})

--- Write a large request body to a private (0600) temporary file.
---@return string|nil path
---@return string|nil err
local function write_body_file(body)
  -- Neovim removes its own temp directory on exit, but it can't be looked up in a fast event.
  local dir = vim.in_fast_event() and uv.os_tmpdir() or vim.fs.dirname(vim.fn.tempname())
  local fd, path = uv.fs_mkstemp(dir .. "/loom-XXXXXX")
  if not fd then
    return nil, tostring(path)
  end
  local offset = 0
  while offset < #body do
    local written, err = uv.fs_write(fd, body:sub(offset + 1), offset)
    if not written then
      uv.fs_close(fd)
      uv.fs_unlink(path)
      return nil, tostring(err)
    end
    offset = offset + written
  end
  uv.fs_close(fd)
  return path, nil
end

--- Quote a value for a curl config file (`curl -K`).
local CURL_CONFIG_ESCAPES = {
  ["\\"] = "\\\\",
  ['"'] = '\\"',
  ["\n"] = "\\n",
  ["\r"] = "\\r",
  ["\t"] = "\\t",
  ["\v"] = "\\v",
}

local function curl_config_line(option, value)
  return string.format('%s = "%s"\n', option, (value:gsub('[\\"\n\r\t\v]', CURL_CONFIG_ESCAPES)))
end

local function resolve_timeout_ms(opts)
  local cfg = config.get()
  return math.max(1000, math.ceil(opts.timeout_ms or (cfg and cfg.timeout_ms) or 60000))
end

--- Build the curl argv plus the config text to feed on stdin.
--- Headers and body travel via `-K -` rather than argv, because argv is visible
--- to every local process (`ps`) and headers carry the API key.
---@return string[]|nil cmd
---@return string|nil stdin
---@return string|nil err
---@return fun()|nil cleanup call once the request is over
local function build_curl_request(opts, streaming)
  if type(opts) ~= "table" or type(opts.url) ~= "string" or opts.url == "" then
    return nil, nil, "loom.http: opts.url must be a non-empty string"
  end

  local timeout_s = tostring(math.ceil(resolve_timeout_ms(opts) / 1000))
  local method = opts.method or (streaming and "POST" or (opts.body ~= nil and "POST" or "GET"))

  local body_str = nil
  local body_is_table = type(opts.body) == "table"
  if body_is_table then
    local ok, encoded = pcall(vim.json.encode, opts.body)
    if not ok then
      return nil, nil, "loom.http: failed to JSON-encode request body: " .. tostring(encoded)
    end
    body_str = encoded
  elseif type(opts.body) == "string" then
    body_str = opts.body
  elseif opts.body ~= nil then
    return nil, nil, "loom.http: opts.body must be a table, string, or nil"
  end

  local cmd = { "curl", "-sS" }
  if streaming then
    cmd[#cmd + 1] = "-N"
    cmd[#cmd + 1] = "--no-buffer"
  end
  if streaming then
    -- Unlike `-i`, this passes the headers on at once instead of with the first body byte.
    vim.list_extend(cmd, { "-D", "-" })
    -- A healthy stream may run for minutes, so stream_request() limits silence instead. The
    -- explicit 0 overrides a max-time from the user's .curlrc.
    vim.list_extend(cmd, { "--connect-timeout", timeout_s, "--max-time", "0" })
  else
    vim.list_extend(cmd, { "-i", "--max-time", timeout_s })
  end
  -- Suppress proxy CONNECT response headers (which may say "200 OK" instead of
  -- "Connection established") so they are not parsed as the origin response.
  -- Requires curl >= 7.54.0.
  cmd[#cmd + 1] = "--suppress-connect-headers"
  cmd[#cmd + 1] = "-X"
  cmd[#cmd + 1] = method

  local headers_by_lower = {}
  local header_names_by_lower = {}
  if type(opts.headers) == "table" then
    local raw_keys = vim.tbl_keys(opts.headers)
    table.sort(raw_keys, function(a, b)
      local la, lb = a:lower(), b:lower()
      if la == lb then
        return a > b
      end
      return la < lb
    end)
    for _, k in ipairs(raw_keys) do
      local v = opts.headers[k]
      if v ~= nil then
        local lk = k:lower()
        header_names_by_lower[lk] = k
        headers_by_lower[lk] = tostring(v)
      end
    end
  end
  if body_is_table and not headers_by_lower["content-type"] then
    header_names_by_lower["content-type"] = "Content-Type"
    headers_by_lower["content-type"] = "application/json"
  end

  local sorted_lowers = vim.tbl_keys(headers_by_lower)
  table.sort(sorted_lowers)
  local stdin_parts = {}
  for _, lk in ipairs(sorted_lowers) do
    local header = header_names_by_lower[lk] .. ": " .. headers_by_lower[lk]
    if header:find("\0", 1, true) then
      return nil, nil, "loom.http: header " .. lk .. " contains a NUL byte"
    end
    stdin_parts[#stdin_parts + 1] = curl_config_line("header", header)
  end
  local function cleanup() end
  if body_str ~= nil then
    if #body_str > MAX_CONFIG_BODY_BYTES or body_str:find("\0", 1, true) then
      local path, write_err = write_body_file(body_str)
      if not path then
        return nil, nil, "loom.http: failed to write the request body: " .. write_err
      end
      cleanup = function()
        uv.fs_unlink(path)
      end
      stdin_parts[#stdin_parts + 1] = curl_config_line("data-binary", "@" .. path)
    else
      stdin_parts[#stdin_parts + 1] = curl_config_line("data-raw", body_str)
    end
  end

  local stdin = nil
  if #stdin_parts > 0 then
    stdin = table.concat(stdin_parts)
    cmd[#cmd + 1] = "-K"
    cmd[#cmd + 1] = "-"
  end

  cmd[#cmd + 1] = opts.url

  return cmd, stdin, nil, cleanup
end

local function make_scheduler(is_cancelled_fn)
  return function(fn, ...)
    if is_cancelled_fn() or not fn then
      return
    end
    local args = { ... }
    local argc = select("#", ...)
    vim.schedule(function()
      if is_cancelled_fn() then
        return
      end
      fn(unpack(args, 1, argc))
    end)
  end
end

--- Stream an HTTP SSE request using curl and `vim.system`.
---@param opts table { url, method?, headers?, body?, timeout_ms?, on_sse?, on_done?, on_error? }
---@return { cancel: fun(), is_cancelled: fun(): boolean }
function M.stream_request(opts)
  if type(M._transport) == "table" and type(M._transport.stream_request) == "function" then
    return M._transport.stream_request(opts)
  end

  local cancelled = false
  local finished = false
  local proc = nil
  local release = function() end

  local function is_cancelled()
    return cancelled
  end

  local function cancel()
    if cancelled then
      return
    end
    cancelled = true
    release()
    if proc and type(proc.kill) == "function" then
      pcall(proc.kill, proc, 15)
    end
  end

  local handle = {
    cancel = cancel,
    is_cancelled = is_cancelled,
  }

  local schedule_call = make_scheduler(is_cancelled)

  local cmd, stdin, build_err, cleanup = build_curl_request(opts, true)
  if build_err then
    schedule_call(opts and opts.on_error, { status = 0, message = build_err })
    return handle
  end

  local header_parser = create_header_parser()
  local sse_parser = M.create_sse_parser(function(ev)
    schedule_call(opts.on_sse, ev)
  end)

  local timeout_ms = resolve_timeout_ms(opts)
  local restart_idle_timer
  local mode = "headers" -- "headers" | "sse" | "error"
  local error_body_chunks = {}
  local stderr_chunks = {}

  local function handle_body_chunk(chunk)
    if not chunk or chunk == "" then
      return
    end
    if mode == "sse" then
      sse_parser.feed(chunk)
    elseif mode == "error" then
      error_body_chunks[#error_body_chunks + 1] = chunk
    end
  end

  local sys_opts = {
    stdin = stdin,
    text = false,
    stdout = function(err, data)
      if cancelled or err or not data then
        return
      end
      restart_idle_timer()
      if mode == "headers" then
        local done, body_chunk = header_parser.feed(data)
        if done then
          local status = header_parser.get_status()
          if status and status >= 200 and status < 300 then
            mode = "sse"
          else
            mode = "error"
          end
          handle_body_chunk(body_chunk)
        end
      else
        handle_body_chunk(data)
      end
    end,
    stderr = function(err, data)
      if cancelled or err or not data then
        return
      end
      stderr_chunks[#stderr_chunks + 1] = data
    end,
  }

  local idle_timer = uv.new_timer()
  local timed_out = false
  active[handle] = true
  release = function()
    active[handle] = nil
    if not idle_timer:is_closing() then
      idle_timer:close()
    end
    cleanup()
  end
  restart_idle_timer = function()
    if idle_timer:is_closing() then
      return
    end
    idle_timer:start(timeout_ms, 0, function()
      timed_out = true
      if proc and type(proc.kill) == "function" then
        pcall(proc.kill, proc, 15)
      end
    end)
  end

  local on_exit = function(res)
    release()
    if cancelled or finished then
      return
    end
    finished = true

    local exit_code = timed_out and CURL_TIMEOUT_EXIT or res and res.code or 0
    local stderr_msg = trim(table.concat(stderr_chunks))
    if exit_code == CURL_TIMEOUT_EXIT then
      stderr_msg = trim("timed out waiting for data (see timeout_ms). " .. stderr_msg)
    end

    if mode == "headers" then
      header_parser.finalize()
      if header_parser.is_done() then
        local status = header_parser.get_status()
        if status and status >= 200 and status < 300 then
          mode = "sse"
        else
          mode = "error"
        end
      end
    end

    local status = header_parser.get_status()
    local resp_headers = header_parser.get_headers()

    if mode == "error" then
      local body = table.concat(error_body_chunks)
      if body == "" then
        body = stderr_msg ~= "" and stderr_msg or ("HTTP error " .. tostring(status or 0))
      end
      schedule_call(opts.on_error, {
        status = status or 0,
        message = body,
        headers = resp_headers,
      })
      return
    end

    if mode == "sse" then
      if exit_code ~= 0 then
        local msg = stderr_msg ~= "" and stderr_msg or ("stream failed (curl exit " .. tostring(exit_code) .. ")")
        schedule_call(opts.on_error, {
          status = status or 0,
          code = exit_code,
          message = msg,
          headers = resp_headers,
        })
        return
      end
      sse_parser.finish()
      schedule_call(opts.on_done, {
        status = status,
        headers = resp_headers,
      })
      return
    end

    -- Never completed headers (e.g. connection failure / timeout / empty response)
    local msg = stderr_msg ~= "" and stderr_msg
      or (exit_code ~= 0 and ("curl exited with code " .. tostring(exit_code)) or "empty HTTP response")
    schedule_call(opts.on_error, {
      status = status or 0,
      code = exit_code,
      message = msg,
    })
  end

  local spawn = get_spawn_fn()
  restart_idle_timer()
  local ok, spawned = pcall(spawn, cmd, sys_opts, on_exit)
  if not ok then
    release()
    schedule_call(opts.on_error, {
      status = 0,
      message = "loom.http: failed to spawn curl: " .. tostring(spawned),
    })
    return handle
  end

  proc = spawned
  if cancelled and proc and type(proc.kill) == "function" then
    pcall(proc.kill, proc, 15)
  end

  return handle
end

--- Perform a non-streaming JSON HTTP request using curl and `vim.system`.
--- Calls `on_done(decoded, status)` on 2xx or `on_error(err)` on failure.
---@param opts table { url, method?, headers?, body?, timeout_ms?, on_done?, on_error? }
---@return { cancel: fun(), is_cancelled: fun(): boolean }
function M.request_json(opts)
  if type(M._transport) == "table" and type(M._transport.request_json) == "function" then
    return M._transport.request_json(opts)
  end

  local cancelled = false
  local finished = false
  local proc = nil
  local release = function() end

  local function is_cancelled()
    return cancelled
  end

  local function cancel()
    if cancelled then
      return
    end
    cancelled = true
    release()
    if proc and type(proc.kill) == "function" then
      pcall(proc.kill, proc, 15)
    end
  end

  local handle = {
    cancel = cancel,
    is_cancelled = is_cancelled,
  }

  local schedule_call = make_scheduler(is_cancelled)

  local cmd, stdin, build_err, cleanup = build_curl_request(opts, false)
  if build_err then
    schedule_call(opts and opts.on_error, { status = 0, message = build_err })
    return handle
  end

  active[handle] = true
  release = function()
    active[handle] = nil
    cleanup()
  end
  local header_parser = create_header_parser()
  local body_chunks = {}
  local stderr_chunks = {}

  local sys_opts = {
    stdin = stdin,
    text = false,
    stdout = function(err, data)
      if cancelled or err or not data then
        return
      end
      if not header_parser.is_done() then
        local done, rest = header_parser.feed(data)
        if done and rest and rest ~= "" then
          body_chunks[#body_chunks + 1] = rest
        end
      else
        body_chunks[#body_chunks + 1] = data
      end
    end,
    stderr = function(err, data)
      if cancelled or err or not data then
        return
      end
      stderr_chunks[#stderr_chunks + 1] = data
    end,
  }

  local on_exit = function(res)
    release()
    if cancelled or finished then
      return
    end
    finished = true

    local exit_code = res and res.code or 0
    local stderr_msg = trim(table.concat(stderr_chunks))

    if not header_parser.is_done() then
      header_parser.finalize()
    end

    local status = header_parser.get_status()
    local resp_headers = header_parser.get_headers()
    local body = table.concat(body_chunks)

    if not status then
      local msg = stderr_msg ~= "" and stderr_msg
        or (exit_code ~= 0 and ("curl exited with code " .. tostring(exit_code)) or "empty HTTP response")
      schedule_call(opts.on_error, {
        status = 0,
        code = exit_code,
        message = msg,
      })
      return
    end

    if status < 200 or status >= 300 then
      local msg = body ~= "" and body or (stderr_msg ~= "" and stderr_msg or ("HTTP error " .. tostring(status)))
      schedule_call(opts.on_error, {
        status = status,
        message = msg,
        headers = resp_headers,
      })
      return
    end

    if exit_code ~= 0 then
      local msg = stderr_msg ~= "" and stderr_msg or ("request failed (curl exit " .. tostring(exit_code) .. ")")
      schedule_call(opts.on_error, {
        status = status,
        code = exit_code,
        message = msg,
        headers = resp_headers,
      })
      return
    end

    vim.schedule(function()
      if cancelled then
        return
      end
      if body == "" then
        if opts.on_done then
          opts.on_done(nil, status)
        end
        return
      end
      local ok, decoded = pcall(vim.json.decode, body)
      if not ok then
        if opts.on_error then
          opts.on_error({
            status = status,
            message = "loom.http: failed to JSON-decode response: " .. tostring(decoded),
            body = body,
          })
        end
        return
      end
      if opts.on_done then
        opts.on_done(decoded, status)
      end
    end)
  end

  local spawn = get_spawn_fn()
  local ok, spawned = pcall(spawn, cmd, sys_opts, on_exit)
  if not ok then
    release()
    schedule_call(opts.on_error, {
      status = 0,
      message = "loom.http: failed to spawn curl: " .. tostring(spawned),
    })
    return handle
  end

  proc = spawned
  if cancelled and proc and type(proc.kill) == "function" then
    pcall(proc.kill, proc, 15)
  end

  return handle
end

return M
