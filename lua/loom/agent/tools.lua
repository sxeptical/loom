local config = require("loom.config")
local context = require("loom.context")
local diff = require("loom.diff")

local M = {}

local uv = vim.uv or vim.loop

local JSON_DECODE_OPTS = { luanil = { object = true, array = true } }

local DEFAULT_MAX_READ_LINES = 300
local DEFAULT_MAX_LIST_ENTRIES = 200
local DEFAULT_MAX_LIST_DEPTH = 10
local DEFAULT_MAX_GREP_MATCHES = 100
local DEFAULT_MAX_GREP_PER_FILE = 50
local DEFAULT_GREP_TIMEOUT_MS = 15000
local DEFAULT_CMD_TIMEOUT_MS = 30000
local DEFAULT_MAX_CMD_OUTPUT_BYTES = 8192

local SKIP_ENTRIES = {
  [".git"] = true,
  ["node_modules"] = true,
  [".DS_Store"] = true,
}

local TOOL_DEFINITIONS = {
  {
    name = "read_file",
    description = "Read a file from the workspace (reading unsaved Neovim buffers first, then disk) with 1-indexed line numbers.",
    parameters = {
      type = "object",
      properties = {
        path = {
          type = "string",
          description = "Path to the file, relative to the workspace root.",
        },
        start_line = {
          type = "integer",
          description = "Optional 1-indexed start line number (default: 1).",
        },
        end_line = {
          type = "integer",
          description = "Optional 1-indexed end line number (inclusive).",
        },
      },
      required = { "path" },
    },
  },
  {
    name = "list_files",
    description = "List files under a workspace directory, skipping hidden dotfiles/dotdirs and node_modules.",
    parameters = {
      type = "object",
      properties = {
        dir = {
          type = "string",
          description = "Directory path relative to the workspace root (default: '.').",
        },
        max_depth = {
          type = "integer",
          description = "Optional maximum directory recursion depth (1 = immediate children only).",
        },
      },
    },
  },
  {
    name = "grep",
    description = "Search for a pattern across workspace files and return concise relpath:lnum:line matches.",
    parameters = {
      type = "object",
      properties = {
        pattern = {
          type = "string",
          description = "Search pattern (regular expression).",
        },
        path = {
          type = "string",
          description = "Optional file or directory path relative to the workspace root (default: '.').",
        },
      },
      required = { "pattern" },
    },
  },
  {
    name = "get_diagnostics",
    description = "Read live Neovim diagnostics for a specific file buffer or across all loaded normal buffers.",
    parameters = {
      type = "object",
      properties = {
        path = {
          type = "string",
          description = "Optional file path relative to the workspace root. Omit to inspect all loaded normal buffers.",
        },
      },
    },
  },
  {
    name = "edit_buffer",
    description = "Edit a file through its Neovim buffer, as an inline diff the user can accept or reject. Accepted edits are normally saved to disk; the result says when they are not.",
    parameters = {
      type = "object",
      properties = {
        path = {
          type = "string",
          description = "Path to the target file relative to the workspace root.",
        },
        start_line = {
          type = "integer",
          description = "1-indexed starting line number of the edit.",
        },
        end_line = {
          type = "integer",
          description = "1-indexed inclusive ending line number (set to start_line - 1 for pure insertion before start_line).",
        },
        new_content = {
          type = "string",
          description = "Replacement or inserted text content (use empty string to delete lines).",
        },
      },
      required = { "path", "start_line", "end_line", "new_content" },
    },
  },
  {
    name = "run_command",
    description = "Run a shell command in the workspace after explicit user confirmation.",
    parameters = {
      type = "object",
      properties = {
        command = {
          type = "string",
          description = "Shell command to execute via `sh -c`.",
        },
        cwd = {
          type = "string",
          description = "Optional working directory relative to the workspace root.",
        },
      },
      required = { "command" },
    },
  },
}

--- Return normalized tool definitions compatible with OpenAI, Anthropic, and Gemini providers.
---@return table[]
function M.definitions()
  return vim.deepcopy(TOOL_DEFINITIONS)
end

local function normalize_path(path)
  if type(path) ~= "string" or path == "" then
    return ""
  end
  local norm = vim.fs.normalize(path)
  if #norm > 1 then
    norm = norm:gsub("/+$", "")
    if norm == "" then
      norm = "/"
    end
  end
  return norm
end

local function is_absolute_path(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  local first = path:sub(1, 1)
  if first == "/" or first == "~" then
    return true
  end
  return path:match("^%a:[/\\]") ~= nil
end

--- Canonicalize a path by resolving symlinks on the path or its deepest existing ancestor.
---@param path string
---@return string
local function canonical_path(path)
  local norm = normalize_path(path)
  if norm == "" then
    return ""
  end

  local real = uv.fs_realpath(norm)
  if real then
    return normalize_path(real)
  end

  local tail = {}
  local cur = norm
  while cur ~= "" and cur ~= "/" and not cur:match("^%a:$") do
    local base = vim.fs.basename(cur)
    local parent = vim.fs.dirname(cur)
    if not parent or parent == cur then
      break
    end
    table.insert(tail, 1, base)
    cur = normalize_path(parent)
    local parent_real = uv.fs_realpath(cur)
    if parent_real then
      local joined = normalize_path(parent_real)
      for _, seg in ipairs(tail) do
        if joined == "/" then
          joined = "/" .. seg
        else
          joined = joined .. "/" .. seg
        end
      end
      return normalize_path(joined)
    end
  end

  return norm
end

local function is_within_root(target_canon, root_canon)
  if target_canon == root_canon then
    return true
  end
  if root_canon == "/" then
    return target_canon:sub(1, 1) == "/"
  end
  return target_canon:sub(1, #root_canon + 1) == (root_canon .. "/")
end

local function make_relpath(target_canon, root_canon)
  if target_canon == root_canon then
    return "."
  end
  if is_within_root(target_canon, root_canon) then
    if root_canon == "/" then
      return target_canon:sub(2)
    end
    return target_canon:sub(#root_canon + 2)
  end
  return target_canon
end

local function get_workspace_root(opts)
  local raw_cwd = (type(opts) == "table" and type(opts.cwd) == "string" and opts.cwd ~= "")
      and opts.cwd
    or vim.fn.getcwd()
  local root_abs = normalize_path(vim.fn.fnamemodify(raw_cwd, ":p"))
  local root_canon = canonical_path(root_abs)
  return root_abs, root_canon
end

--- Resolve `raw_path` against workspace root and enforce containment unless `opts.allow_outside_cwd == true`.
---@param raw_path string
---@param opts table|nil
---@return table|nil resolved { abs, canon, rel, root_abs, root_canon }
---@return string|nil err
local function resolve_workspace_path(raw_path, opts)
  opts = opts or {}
  if type(raw_path) ~= "string" or raw_path == "" then
    return nil, "Path must be a non-empty string."
  end
  if raw_path:find("\0", 1, true) then
    return nil, "Invalid path: contains null byte."
  end

  local root_abs, root_canon = get_workspace_root(opts)
  local candidate
  if is_absolute_path(raw_path) then
    candidate = normalize_path(raw_path)
  else
    candidate = normalize_path(root_abs .. "/" .. raw_path)
  end

  local target_canon = canonical_path(candidate)
  if opts.allow_outside_cwd ~= true and not is_within_root(target_canon, root_canon) then
    return nil, string.format("Path %q is outside workspace root %q.", raw_path, root_abs)
  end

  return {
    abs = candidate,
    canon = target_canon,
    rel = make_relpath(target_canon, root_canon),
    root_abs = root_abs,
    root_canon = root_canon,
  }, nil
end

local function find_loaded_buffer(target_canon, target_abs)
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) then
      local name = vim.api.nvim_buf_get_name(bufnr)
      if name ~= "" then
        local b_abs = normalize_path(vim.fn.fnamemodify(name, ":p"))
        if b_abs == target_abs or b_abs == target_canon or canonical_path(b_abs) == target_canon then
          return bufnr
        end
      end
    end
  end
  return nil
end

local function is_normal_loaded_buf(bufnr)
  if type(bufnr) ~= "number" or not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
    return false
  end
  if (vim.bo[bufnr].buftype or "") ~= "" then
    return false
  end
  local ft = vim.bo[bufnr].filetype or ""
  if ft == "loom-chat-input" or ft == "loom-prompt" then
    return false
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" or name:match("^loom://") then
    return false
  end
  return true
end

local function resolve_open_buffer_target(raw_path, opts)
  if type(raw_path) ~= "string" or raw_path == "" or raw_path:find("\0", 1, true) then
    return nil
  end

  local root_abs, root_canon = get_workspace_root(opts)

  local function make_resolved(bufnr)
    local bname = vim.api.nvim_buf_get_name(bufnr)
    local b_abs = normalize_path(vim.fn.fnamemodify(bname, ":p"))
    local b_canon = canonical_path(b_abs)
    return {
      abs = b_abs,
      canon = b_canon,
      rel = make_relpath(b_canon, root_canon),
      root_abs = root_abs,
      root_canon = root_canon,
      bufnr = bufnr,
    }
  end

  if is_absolute_path(raw_path) then
    local cand_abs = normalize_path(vim.fn.fnamemodify(raw_path, ":p"))
    local cand_canon = canonical_path(cand_abs)
    for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
      if is_normal_loaded_buf(bufnr) then
        local bname = vim.api.nvim_buf_get_name(bufnr)
        local b_abs = normalize_path(vim.fn.fnamemodify(bname, ":p"))
        if b_abs == cand_abs or b_abs == cand_canon or canonical_path(b_abs) == cand_canon then
          return make_resolved(bufnr)
        end
      end
    end
  end

  if not raw_path:find("/", 1, true) and not raw_path:find("\\", 1, true) then
    local active_buf = context.resolve_editor_buf(type(opts) == "table" and opts.origin_win or nil)
    if active_buf and is_normal_loaded_buf(active_buf) then
      local bname = vim.api.nvim_buf_get_name(active_buf)
      if vim.fs.basename(bname) == raw_path then
        return make_resolved(active_buf)
      end
    end
  end

  return nil
end

local function parse_integer(val, field_name)
  local n = tonumber(val)
  if n == nil or n ~= math.floor(n) then
    return nil, string.format("Field %q must be an integer.", field_name)
  end
  return math.floor(n), nil
end

local function split_edit_lines(text)
  if text == "" then
    return {}
  end
  local normalized = text:gsub("\r\n", "\n"):gsub("\r", "\n")
  if normalized:sub(-1) == "\n" then
    normalized = normalized:sub(1, -2)
  end
  return vim.split(normalized, "\n", { plain = true })
end

local function collect_files_recursive(dir_canon, root_canon, max_depth, max_entries)
  local results = {}
  local truncated = false

  local function walk(current_dir, depth)
    if truncated then
      return
    end

    local entries = {}
    local ok, iter = pcall(vim.fs.dir, current_dir)
    if not ok or not iter then
      return
    end

    for name, entry_type in iter do
      if not SKIP_ENTRIES[name] and name:sub(1, 1) ~= "." then
        entries[#entries + 1] = { name = name, type = entry_type }
      end
    end

    table.sort(entries, function(a, b)
      return a.name < b.name
    end)

    for _, entry in ipairs(entries) do
      if truncated then
        return
      end
      local full_path = current_dir == "/" and ("/" .. entry.name) or (current_dir .. "/" .. entry.name)
      local etype = entry.type
      if etype == "directory" then
        if depth < max_depth then
          walk(full_path, depth + 1)
        end
      elseif etype == "file" then
        if #results >= max_entries then
          truncated = true
          return
        end
        results[#results + 1] = make_relpath(full_path, root_canon)
      elseif etype == "link" then
        local st = uv.fs_stat(full_path)
        if st and st.type == "file" then
          if #results >= max_entries then
            truncated = true
            return
          end
          results[#results + 1] = make_relpath(full_path, root_canon)
        end
      end
    end
  end

  walk(dir_canon, 1)
  table.sort(results)
  return results, truncated
end

local function is_normal_editor_window(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local ok_cfg, cfg = pcall(vim.api.nvim_win_get_config, win)
  if not ok_cfg or type(cfg) ~= "table" or (cfg.relative and cfg.relative ~= "") then
    return false
  end
  local ok_buf, bufnr = pcall(vim.api.nvim_win_get_buf, win)
  if not ok_buf or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  if vim.bo[bufnr].buftype ~= "" then
    return false
  end
  local ft = vim.bo[bufnr].filetype or ""
  if ft:match("^loom") then
    return false
  end
  return true
end

local function focus_buffer_in_editor_window(bufnr, start_line)
  local line_count = math.max(1, vim.api.nvim_buf_line_count(bufnr))
  local target_line = math.max(1, math.min(start_line, line_count))

  local existing_win = nil
  local fallback_win = nil
  local cur_win = nil
  pcall(function()
    cur_win = vim.api.nvim_get_current_win()
  end)

  local ok_wins, wins = pcall(vim.api.nvim_list_wins)
  if not ok_wins or type(wins) ~= "table" then
    return
  end

  for _, win in ipairs(wins) do
    if is_normal_editor_window(win) then
      local wbuf = vim.api.nvim_win_get_buf(win)
      if wbuf == bufnr then
        existing_win = win
        break
      end
      if not fallback_win or win == cur_win then
        fallback_win = win
      end
    end
  end

  local target_win = existing_win or fallback_win
  if not target_win then
    return
  end

  if target_win ~= existing_win then
    pcall(vim.api.nvim_win_set_buf, target_win, bufnr)
  end
  pcall(vim.api.nvim_win_set_cursor, target_win, { target_line, 0 })
end

local function buffer_lines(bufnr)
  return vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
end

local function is_utf8_buffer(bufnr)
  local encoding = vim.bo[bufnr].fileencoding
  return encoding == "" or encoding == "utf-8"
end

--- Compare a buffer with the file on disk. Returns true when no reliable comparison is possible.
local function buffer_matches_disk(bufnr, path)
  local bo = vim.bo[bufnr]
  if not is_utf8_buffer(bufnr) or bo.bomb or bo.fileformat == "mac" then
    return true
  end
  -- Binary mode keeps stray CRs, and getbufline() represents NUL bytes the way readfile() does.
  local ok, disk_lines = pcall(vim.fn.readfile, path, "b")
  if not ok then
    return true
  end
  if disk_lines[#disk_lines] == "" then
    table.remove(disk_lines)
  end
  if #disk_lines == 0 then
    disk_lines = { "" }
  end
  if bo.fileformat == "dos" then
    for i, line in ipairs(disk_lines) do
      if line:sub(-1) ~= "\r" and #disk_lines > 1 then
        return false -- saving would change this line's ending
      end
      disk_lines[i] = line:gsub("\r$", "")
    end
  end
  return vim.deep_equal(disk_lines, vim.fn.getbufline(bufnr, 1, "$"))
end

--- True when the file's line endings were converted since the buffer was read. `:checktime` keeps
--- the old 'fileformat', so the next write would convert them back.
local function line_endings_changed(bufnr, path)
  local bo = vim.bo[bufnr]
  local formats = vim.split(vim.o.fileformats, ",", { plain = true })
  if bo.binary or not is_utf8_buffer(bufnr) or bo.fileformat == "mac" then
    return false
  end
  local ok, disk_lines = pcall(vim.fn.readfile, path, "b")
  if not ok then
    return false
  end
  if disk_lines[#disk_lines] == "" then
    table.remove(disk_lines)
  end
  if #disk_lines == 0 then
    return false
  end
  local on_disk = "dos"
  for _, line in ipairs(disk_lines) do
    if line:sub(-1) ~= "\r" then
      on_disk = "unix"
      break
    end
  end
  return on_disk ~= bo.fileformat and vim.tbl_contains(formats, on_disk)
end

--- Reload an unmodified buffer whose file changed on disk (for example via `run_command`).
---@return boolean changed true when the buffer text is different now
local function sync_clean_buffer(bufnr)
  if vim.bo[bufnr].modified or vim.bo[bufnr].buftype ~= "" or diff.has_session(bufnr) then
    return false
  end
  local path = vim.api.nvim_buf_get_name(bufnr)
  local st = uv.fs_stat(path)
  if not st or st.type ~= "file" then
    return false
  end

  local before = buffer_lines(bufnr)
  local is_blank = #before == 1 and before[1] == ""
  if is_blank or line_endings_changed(bufnr, path) then
    -- For a buffer opened before its file existed, :checktime always asks (W13). There is no
    -- text to lose here, so read the file directly, even an empty one: otherwise :write asks too.
    pcall(vim.api.nvim_buf_call, bufnr, function()
      vim.cmd("silent edit")
    end)
  else
    -- `autoread` makes :checktime reload silently instead of prompting.
    local scope = { buf = bufnr }
    local previous = vim.api.nvim_get_option_value("autoread", scope)
    vim.api.nvim_set_option_value("autoread", true, scope)
    pcall(vim.cmd, "silent! checktime " .. bufnr)
    if vim.api.nvim_buf_is_valid(bufnr) then
      vim.api.nvim_set_option_value("autoread", previous, scope)
    end
  end
  return not vim.api.nvim_buf_is_loaded(bufnr) or not vim.deep_equal(before, buffer_lines(bufnr))
end

--- True when the buffer still shows a file that has since been deleted.
local function is_deleted_on_disk(bufnr)
  if vim.bo[bufnr].modified or vim.bo[bufnr].buftype ~= "" or uv.fs_stat(vim.api.nvim_buf_get_name(bufnr)) then
    return false
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, 2, false)
  return #lines > 1 or (lines[1] or "") ~= ""
end

---@return string? stamp content-and-mtime stamp, "missing", or nil when unreadable or non-regular
local function disk_stamp(path)
  local st, _, stat_code = uv.fs_stat(path)
  if not st then
    return (stat_code == "ENOENT" or stat_code == "ENOTDIR") and "missing" or nil
  end
  if st.type ~= "file" then
    return nil
  end

  local fd, _, open_code = uv.fs_open(path, "r", tonumber("666", 8))
  if not fd then
    return (open_code == "ENOENT" or open_code == "ENOTDIR") and "missing" or nil
  end

  local fst = uv.fs_fstat(fd)
  if not fst or fst.type ~= "file" then
    pcall(uv.fs_close, fd)
    return nil
  end

  local chunks = {}
  local offset = 0
  while true do
    local chunk, read_err = uv.fs_read(fd, 65536, offset)
    if read_err then
      pcall(uv.fs_close, fd)
      return nil
    end
    if not chunk or #chunk == 0 then
      break
    end
    chunks[#chunks + 1] = chunk
    offset = offset + #chunk
  end
  pcall(uv.fs_close, fd)

  local data = table.concat(chunks)
  -- Injectively escape NUL bytes so Vimscript never converts the string to a Blob
  -- (older Neovim sha256() rejects Blobs) while avoiding \0/\1 collisions.
  local safe = data:gsub("\1", "\1\1"):gsub("%z", "\1\2")
  return string.format("file:%d.%d:%d:%s", fst.mtime.sec, fst.mtime.nsec, #data, vim.fn.sha256(safe))
end

--- `:write` replaces characters the file's encoding lacks, damaging the file, so check first.
local function fits_encoding(bufnr)
  if is_utf8_buffer(bufnr) then
    return true
  end
  local encoding = vim.bo[bufnr].fileencoding
  local text = table.concat(buffer_lines(bufnr), "\n")
  local encoded = vim.iconv(text, "utf-8", encoding)
  return encoded ~= nil and vim.iconv(encoded, encoding, "utf-8") == text
end

--- First line of an error, without the Lua and Vim prefixes or the stack trace.
local function short_error(err)
  local line = tostring(err):match("^[^\n]*")
  return (line:gsub("^.*Vim%([%w!]+%):", ""):gsub("^.-(E%d+:)", "%1"))
end

--- Agent edits that were accepted but could not be saved, by buffer. They let a later edit retry the
--- save instead of mistaking the agent's own text for the user's unsaved work.
---@type table<integer, { tick: integer, stamp: string?, in_sync: boolean }>
local unsaved_edits = {}

--- Write an accepted agent edit to disk, unless that could overwrite or publish someone else's changes.
---@param bufnr integer
---@param session table accepted diff session
---@param target table { path, stamp, in_sync, own_unsaved } state just before the edit was staged
---@return table outcome { reason? = why it was not saved, changed? = text differs after saving, warning? }
local function save_accepted_edit(bufnr, session, target)
  local bo = vim.bo[bufnr]
  if bo.buftype ~= "" then
    return { reason = "it is not a regular file buffer" }
  end
  if not bo.modified then
    return {}
  end
  if session.outside_edits or (session.was_modified and not target.own_unsaved) then
    return { reason = "the buffer also has other unsaved changes" }
  end

  local function not_saved(reason)
    unsaved_edits[bufnr] = {
      tick = vim.api.nvim_buf_get_changedtick(bufnr),
      stamp = target.stamp,
      in_sync = target.in_sync,
    }
    return { reason = reason }
  end

  local cfg = config.get()
  if type(cfg.agent) == "table" and cfg.agent.auto_save == false then
    return not_saved("agent.auto_save is off")
  end
  local current_stamp = disk_stamp(target.path)
  if not target.in_sync or not target.stamp or current_stamp ~= target.stamp then
    return not_saved("the file on disk differs from what the buffer was loaded from")
  end
  if bo.readonly then
    return not_saved("the file is read-only")
  end
  if not fits_encoding(bufnr) then
    return not_saved(string.format("the text has characters that %s cannot store", bo.fileencoding))
  end

  local before = buffer_lines(bufnr)
  -- 'confirm' would turn a failing write into a dialog that blocks the editor.
  local confirm = vim.o.confirm
  vim.o.confirm = false
  local ok, err = pcall(vim.api.nvim_buf_call, bufnr, function()
    vim.cmd("silent write ++p")
  end)
  vim.o.confirm = confirm

  -- Judge by the file, not by `ok`: an on-save hook can fail after the write succeeded.
  local loaded = vim.api.nvim_buf_is_loaded(bufnr)
  local written = loaded and not bo.modified
  if not written then
    local after_stamp = disk_stamp(target.path)
    written = after_stamp ~= nil and after_stamp ~= target.stamp
  end
  if not written then
    if not loaded then
      return { reason = "the buffer was closed before it was written" }
    end
    return not_saved(ok and "the write did not complete" or short_error(err))
  end

  unsaved_edits[bufnr] = nil
  if loaded then
    -- Picks up hooks that rewrite the file itself, such as external formatters.
    sync_clean_buffer(bufnr)
  end
  return {
    changed = not vim.api.nvim_buf_is_loaded(bufnr) or not vim.deep_equal(before, buffer_lines(bufnr)),
    warning = not ok and short_error(err) or nil,
  }
end

--- Describe open workspace files whose buffer text is not on disk, for tools that only see the disk.
---@param dir_canon string only mention files at or below this path
---@param root_canon string
---@return string note empty when there is nothing to report
local function unsaved_buffers_note(dir_canon, root_canon)
  if vim.in_fast_event() then
    return ""
  end
  local names = {}
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if is_normal_loaded_buf(bufnr) and vim.bo[bufnr].modified then
      local canon = canonical_path(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":p"))
      if is_within_root(canon, dir_canon) then
        names[#names + 1] = make_relpath(canon, root_canon) .. (diff.has_session(bufnr) and " (edit awaiting review)" or "")
      end
    end
  end
  if #names == 0 then
    return ""
  end
  table.sort(names)
  return "\nNote: this used the versions on disk. These files have unsaved changes in the editor: "
    .. table.concat(names, ", ")
end

local function handle_read_file(args, opts, finish)
  if type(args.path) ~= "string" or args.path == "" then
    return finish("Missing required parameter: path", true)
  end

  local resolved, err = resolve_workspace_path(args.path, opts)
  local loaded_buf = nil
  if resolved then
    loaded_buf = find_loaded_buffer(resolved.canon, resolved.abs)
    if not loaded_buf and not uv.fs_stat(resolved.canon) then
      local open_target = resolve_open_buffer_target(args.path, opts)
      if open_target then
        resolved = open_target
        loaded_buf = open_target.bufnr
      end
    end
  else
    local open_target = resolve_open_buffer_target(args.path, opts)
    if open_target then
      resolved = open_target
      loaded_buf = open_target.bufnr
    else
      return finish(err, true)
    end
  end

  local start_line = 1
  if args.start_line ~= nil then
    local parsed, perr = parse_integer(args.start_line, "start_line")
    if not parsed then
      return finish(perr, true)
    end
    start_line = math.max(1, parsed)
  end

  local end_line = nil
  if args.end_line ~= nil then
    local parsed, perr = parse_integer(args.end_line, "end_line")
    if not parsed then
      return finish(perr, true)
    end
    if parsed < start_line then
      return finish("end_line must be >= start_line.", true)
    end
    end_line = parsed
  end

  local lines = nil
  local deleted_note = ""
  if loaded_buf then
    sync_clean_buffer(loaded_buf)
    if is_deleted_on_disk(loaded_buf) then
      deleted_note = "\nNote: this file no longer exists on disk. This is the old text still open in the editor."
    end
    lines = vim.api.nvim_buf_get_lines(loaded_buf, 0, -1, false)
  else
    local st = uv.fs_stat(resolved.canon)
    if not st then
      return finish(string.format("File not found: %s", args.path), true)
    end
    if st.type == "directory" then
      return finish(string.format("Path is a directory, not a file: %s", args.path), true)
    end
    local ok, disk_lines = pcall(vim.fn.readfile, resolved.canon)
    if not ok or type(disk_lines) ~= "table" then
      return finish(string.format("Failed to read file %s: %s", args.path, tostring(disk_lines)), true)
    end
    lines = disk_lines
  end

  local total_lines = #lines
  if total_lines == 0 then
    return finish("(empty file)", false)
  end

  if start_line > total_lines then
    return finish(
      string.format("Requested start_line %d exceeds total line count (%d).", start_line, total_lines),
      false
    )
  end

  local max_lines = (type(opts) == "table" and tonumber(opts.max_read_lines)) or DEFAULT_MAX_READ_LINES
  max_lines = math.max(1, math.floor(max_lines))

  local requested_end = end_line and math.min(end_line, total_lines) or total_lines
  local effective_end = math.min(requested_end, start_line + max_lines - 1)

  local out = {}
  for lnum = start_line, effective_end do
    out[#out + 1] = string.format("%d: %s", lnum, lines[lnum])
  end

  if effective_end < total_lines then
    if effective_end < requested_end then
      out[#out + 1] = string.format(
        "... (truncated: showing lines %d-%d of %d total)",
        start_line,
        effective_end,
        total_lines
      )
    end
  end

  return finish(table.concat(out, "\n") .. deleted_note, false)
end

local function handle_list_files(args, opts, finish)
  local raw_dir = (type(args.dir) == "string" and args.dir ~= "") and args.dir or "."
  local resolved, err = resolve_workspace_path(raw_dir, opts)
  if not resolved then
    return finish(err, true)
  end

  local st = uv.fs_stat(resolved.canon)
  if not st then
    return finish(string.format("Directory not found: %s", raw_dir), true)
  end
  if st.type ~= "directory" then
    return finish(string.format("Path is not a directory: %s", raw_dir), true)
  end

  local max_depth = DEFAULT_MAX_LIST_DEPTH
  if args.max_depth ~= nil then
    local parsed, perr = parse_integer(args.max_depth, "max_depth")
    if not parsed or parsed < 1 then
      return finish(perr or "max_depth must be >= 1.", true)
    end
    max_depth = parsed
  end

  local max_entries = (type(opts) == "table" and tonumber(opts.max_list_entries)) or DEFAULT_MAX_LIST_ENTRIES
  max_entries = math.max(1, math.floor(max_entries))

  local files, truncated = collect_files_recursive(resolved.canon, resolved.root_canon, max_depth, max_entries)
  if #files == 0 then
    return finish("No files found.", false)
  end

  if truncated then
    files[#files + 1] = string.format("... (truncated at %d entries)", max_entries)
  end
  return finish(table.concat(files, "\n"), false)
end

local function sort_grep_lines(lines)
  table.sort(lines, function(a, b)
    local fa, la = a:match("^([^:]+):(%d+):")
    local fb, lb = b:match("^([^:]+):(%d+):")
    if fa and fb then
      if fa ~= fb then
        return fa < fb
      end
      local na, nb = tonumber(la), tonumber(lb)
      if na and nb and na ~= nb then
        return na < nb
      end
    end
    return a < b
  end)
end

local function grep_lua_fallback(pattern, resolved, opts, finish)
  local max_matches = (type(opts) == "table" and tonumber(opts.max_grep_matches)) or DEFAULT_MAX_GREP_MATCHES
  max_matches = math.max(1, math.floor(max_matches))
  local max_per_file = DEFAULT_MAX_GREP_PER_FILE

  local ok_rx, compiled_rx = pcall(vim.regex, pattern)
  local function matches_line(line)
    if ok_rx and compiled_rx then
      return compiled_rx:match_str(line) ~= nil
    end
    return line:find(pattern, 1, true) ~= nil
  end

  local files = {}
  local st = uv.fs_stat(resolved.canon)
  if st and st.type == "file" then
    files[1] = resolved.rel
  else
    files = collect_files_recursive(resolved.canon, resolved.root_canon, 20, 2000)
  end

  local matches = {}
  local truncated = false

  for _, rel in ipairs(files) do
    local abs_path = is_absolute_path(rel) and rel or (resolved.root_canon .. "/" .. rel)
    local ok_read, lines = pcall(vim.fn.readfile, abs_path)
    if ok_read and type(lines) == "table" then
      local file_count = 0
      for lnum, line in ipairs(lines) do
        if matches_line(line) then
          file_count = file_count + 1
          if #matches >= max_matches then
            truncated = true
            break
          end
          matches[#matches + 1] = string.format("%s:%d:%s", rel, lnum, line)
          if file_count >= max_per_file then
            break
          end
        end
      end
    end
    if truncated then
      break
    end
  end

  if #matches == 0 then
    return finish("No matches found.", false)
  end
  if truncated then
    matches[#matches + 1] = string.format("... (truncated at %d matches)", max_matches)
  end
  return finish(table.concat(matches, "\n"), false)
end

local function handle_grep(args, opts, finish, handle)
  if type(args.pattern) ~= "string" or args.pattern == "" then
    return finish("Missing required parameter: pattern", true)
  end

  local raw_path = (type(args.path) == "string" and args.path ~= "") and args.path or "."
  local resolved, err = resolve_workspace_path(raw_path, opts)
  if not resolved then
    return finish(err, true)
  end

  local st = uv.fs_stat(resolved.canon)
  if not st then
    return finish(string.format("Path not found: %s", raw_path), true)
  end

  local note = unsaved_buffers_note(resolved.canon, resolved.root_canon)
  local finish_raw = finish
  finish = function(text, is_error)
    return finish_raw(is_error and text or (text .. note), is_error)
  end

  local use_rg = (type(opts) ~= "table" or opts.force_lua_grep ~= true) and vim.fn.executable("rg") == 1
  if not use_rg then
    return grep_lua_fallback(args.pattern, resolved, opts, finish)
  end

  local target_arg
  if resolved.canon == resolved.root_canon then
    target_arg = "."
  elseif is_within_root(resolved.canon, resolved.root_canon) then
    target_arg = resolved.rel
  else
    target_arg = resolved.canon
  end

  local max_matches = (type(opts) == "table" and tonumber(opts.max_grep_matches)) or DEFAULT_MAX_GREP_MATCHES
  max_matches = math.max(1, math.floor(max_matches))
  local timeout_ms = (type(opts) == "table" and tonumber(opts.grep_timeout_ms)) or DEFAULT_GREP_TIMEOUT_MS

  local cmd = {
    "rg",
    "--line-number",
    "--no-heading",
    "--color",
    "never",
    "--max-count",
    tostring(DEFAULT_MAX_GREP_PER_FILE),
    "--with-filename",
    "--glob",
    "!.git/*",
    "--glob",
    "!node_modules/*",
    "--",
    args.pattern,
    target_arg,
  }

  local ok_sys, proc = pcall(
    vim.system,
    cmd,
    {
      cwd = resolved.root_canon,
      text = true,
      timeout = timeout_ms,
    },
    function(res)
      if handle._cancelled then
        return
      end
      handle._proc = nil

      if res.code == 1 then
        finish("No matches found.", false)
        return
      end
      if res.code ~= 0 then
        local stderr = vim.trim(res.stderr or "")
        if stderr == "" then
          stderr = string.format("rg exited with code %d", tonumber(res.code) or -1)
        end
        finish("grep error: " .. stderr, true)
        return
      end

      local stdout = (res.stdout or ""):gsub("\r\n", "\n")
      local lines = {}
      for _, line in ipairs(vim.split(stdout, "\n", { plain = true })) do
        if line ~= "" then
          local cleaned = line:gsub("^%./", "")
          lines[#lines + 1] = cleaned
        end
      end

      if #lines == 0 then
        finish("No matches found.", false)
        return
      end

      sort_grep_lines(lines)

      local total = #lines
      if total > max_matches then
        local capped = {}
        for i = 1, max_matches do
          capped[i] = lines[i]
        end
        capped[#capped + 1] = string.format("... (truncated at %d matches; %d total)", max_matches, total)
        finish(table.concat(capped, "\n"), false)
      else
        finish(table.concat(lines, "\n"), false)
      end
    end
  )

  if not ok_sys then
    return grep_lua_fallback(args.pattern, resolved, opts, finish)
  end

  handle._proc = proc
end

local function handle_get_diagnostics(args, opts, finish)
  local _, root_canon = get_workspace_root(opts)

  if type(args.path) == "string" and args.path ~= "" then
    local resolved, err = resolve_workspace_path(args.path, opts)
    if not resolved then
      return finish(err, true)
    end

    local bufnr = find_loaded_buffer(resolved.canon, resolved.abs)
    if not bufnr then
      return finish("No diagnostics.", false)
    end

    local diags = context.get_diagnostics(bufnr)
    if #diags == 0 then
      return finish("No diagnostics.", false)
    end

    local formatted = context.format_diagnostics(diags)
    return finish(string.format("%s:\n%s", resolved.rel, formatted), false)
  end

  local entries = {}
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].buftype == "" then
      local diags = context.get_diagnostics(bufnr)
      if #diags > 0 then
        local name = vim.api.nvim_buf_get_name(bufnr)
        local label
        if name ~= "" then
          local canon = canonical_path(vim.fn.fnamemodify(name, ":p"))
          label = make_relpath(canon, root_canon)
        else
          label = string.format("[No Name] (buf %d)", bufnr)
        end
        entries[#entries + 1] = {
          label = label,
          bufnr = bufnr,
          formatted = context.format_diagnostics(diags),
        }
      end
    end
  end

  if #entries == 0 then
    return finish("No diagnostics.", false)
  end

  table.sort(entries, function(a, b)
    if a.label ~= b.label then
      return a.label < b.label
    end
    return a.bufnr < b.bufnr
  end)

  local sections = {}
  for _, entry in ipairs(entries) do
    sections[#sections + 1] = string.format("%s:\n%s", entry.label, entry.formatted)
  end
  return finish(table.concat(sections, "\n\n"), false)
end

local function resolve_auto_approve(opts)
  if type(opts) == "table" and type(opts.auto_approve) == "boolean" then
    return opts.auto_approve
  end
  return config.is_auto_approve()
end

--- Run `fn` now, or once the pending review on the buffer is accepted: a second edit must not
--- silently discard the first one, or an inline edit of the user's own.
local function when_review_free(edit, finish, handle, fn)
  local bufnr = edit.bufnr
  if not diff.has_session(bufnr) then
    return fn()
  end

  vim.notify(
    string.format("loom: the agent has another edit for %s. Accept or reject the pending one to continue.", edit.rel),
    vim.log.levels.INFO
  )
  local expected = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  handle._unsubscribe = diff.on_resolved(bufnr, function(accepted, session)
    handle._unsubscribe = nil
    -- Leave the accept/reject call before touching the buffer again.
    vim.schedule(function()
      if handle._cancelled then
        return
      end
      -- The line numbers only hold if the agent's own earlier edit landed exactly as it proposed.
      local still_valid = accepted
        and session.from_agent
        and vim.api.nvim_buf_is_loaded(bufnr)
        and vim.deep_equal(expected, vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
      if not still_valid then
        return finish(
          string.format(
            "Edit not applied: %s had another edit under review, which was %s, so line numbers may have changed. Read the file again before editing it.",
            edit.rel,
            accepted and "accepted" or "rejected or closed"
          ),
          true
        )
      end
      local ok, err = pcall(when_review_free, edit, finish, handle, fn)
      if not ok then
        finish("Edit failed: " .. tostring(err), true)
      end
    end)
  end)
end

--- Validate the range against the current buffer, stage the diff, and accept it in auto mode.
local function apply_edit(edit, opts, finish)
  local bufnr, start_line, end_line, new_lines = edit.bufnr, edit.start_line, edit.end_line, edit.new_lines
  if sync_clean_buffer(bufnr) then
    return finish(
      string.format(
        "Edit not applied: %s changed on disk, so line numbers may have changed. Read the file again before editing it.",
        edit.rel
      ),
      true
    )
  end

  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local st = uv.fs_stat(edit.path)
  if is_deleted_on_disk(bufnr) and not (start_line == 1 and end_line >= line_count) then
    return finish(
      string.format(
        "Edit not applied: %s was deleted on disk, but the editor still has its old text open. To create the file again, replace lines 1-%d.",
        edit.rel,
        line_count
      ),
      true
    )
  end
  if end_line == start_line - 1 then
    if start_line > line_count + 1 then
      return finish(string.format("start_line %d is past end of buffer (%d lines).", start_line, line_count), true)
    end
    local is_blank = line_count == 1 and vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1] == ""
    if is_blank and start_line == 1 and #new_lines > 0 and (vim.bo[bufnr].modified or not st or st.size == 0) then
      -- An empty buffer still shows one blank line; replace it rather than leave it at the end.
      end_line = 1
    end
  else
    if start_line > line_count then
      return finish(string.format("start_line %d exceeds buffer line count (%d).", start_line, line_count), true)
    end
    end_line = math.min(end_line, line_count)
  end

  focus_buffer_in_editor_window(bufnr, start_line)

  local auto = resolve_auto_approve(opts)
  local target
  local earlier = unsaved_edits[bufnr]
  if vim.bo[bufnr].modified and earlier and earlier.tick == vim.api.nvim_buf_get_changedtick(bufnr) then
    target = { path = edit.path, stamp = earlier.stamp, in_sync = earlier.in_sync, own_unsaved = true }
  else
    unsaved_edits[bufnr] = nil
    local stamp = disk_stamp(edit.path)
    target = {
      path = edit.path,
      stamp = stamp,
      in_sync = vim.bo[bufnr].modified or stamp == "missing" or buffer_matches_disk(bufnr, edit.path),
    }
  end
  local save_note = ""

  local session = diff.start_session(bufnr, {
    start_line = start_line,
    end_line = end_line,
    on_accept = function(session)
      local outcome = save_accepted_edit(bufnr, session, target)
      if outcome.reason then
        save_note = string.format(
          " Not saved to disk: %s. Shell commands and grep still see the old version.",
          outcome.reason
        )
        if not auto then
          vim.notify(string.format("loom: %s was not saved: %s", edit.rel, outcome.reason), vim.log.levels.WARN)
        end
        return
      end
      save_note = " Saved to disk."
      if outcome.changed then
        save_note = save_note .. " On-save hooks then changed the text, so read the file again before editing it."
      end
      if outcome.warning then
        save_note = save_note .. " An on-save hook failed: " .. outcome.warning
      end
    end,
  })
  session.from_agent = true
  local ok_write, werr = pcall(function()
    diff.update_lines(bufnr, new_lines)
    diff.finish_streaming(bufnr)
  end)
  if not ok_write then
    if diff.get_session(bufnr) == session then
      diff.reject(bufnr)
    end
    return finish("Edit failed: " .. tostring(werr), true)
  end

  local where = string.format("%s (L%d-L%d, %d new lines", edit.rel, start_line, end_line, #new_lines)
  if auto then
    diff.accept(bufnr)
    return finish(string.format("Applied live edit on %s; auto-approved).%s", where, save_note), false)
  end
  return finish(
    string.format("Staged live edit on %s). Awaiting user review (ga accept / gr reject).", where),
    false
  )
end

local function handle_edit_buffer(args, opts, finish, handle)
  if type(args.path) ~= "string" or args.path == "" then
    return finish("Missing required parameter: path", true)
  end
  if args.start_line == nil then
    return finish("Missing required parameter: start_line", true)
  end
  if args.end_line == nil then
    return finish("Missing required parameter: end_line", true)
  end
  if type(args.new_content) ~= "string" then
    return finish("Missing or invalid required parameter: new_content (must be string)", true)
  end

  local start_line, serr = parse_integer(args.start_line, "start_line")
  if not start_line or start_line < 1 then
    return finish(serr or "start_line must be >= 1.", true)
  end

  local end_line, eerr = parse_integer(args.end_line, "end_line")
  if not end_line then
    return finish(eerr, true)
  end
  if end_line < start_line - 1 then
    return finish("end_line must be >= start_line - 1.", true)
  end

  local resolved, err = resolve_workspace_path(args.path, opts)
  local bufnr = nil
  if resolved then
    bufnr = find_loaded_buffer(resolved.canon, resolved.abs)
    if not bufnr and not uv.fs_stat(resolved.canon) then
      local open_target = resolve_open_buffer_target(args.path, opts)
      if open_target then
        resolved = open_target
        bufnr = open_target.bufnr
      end
    end
  else
    local open_target = resolve_open_buffer_target(args.path, opts)
    if open_target then
      resolved = open_target
      bufnr = open_target.bufnr
    else
      return finish(err, true)
    end
  end

  local st = uv.fs_stat(resolved.canon)
  if st and st.type == "directory" then
    return finish(string.format("Path is a directory, not a file: %s", args.path), true)
  end

  if not bufnr then
    bufnr = vim.fn.bufadd(resolved.abs)
    if not bufnr or bufnr <= 0 or not vim.api.nvim_buf_is_valid(bufnr) then
      return finish(string.format("Failed to create buffer for %s.", args.path), true)
    end
    local ok_load, load_err = pcall(vim.fn.bufload, bufnr)
    if not ok_load or not vim.api.nvim_buf_is_loaded(bufnr) then
      pcall(function()
        vim.bo[bufnr].swapfile = false
      end)
      ok_load, load_err = pcall(vim.cmd, "silent noswapfile call bufload(" .. tostring(bufnr) .. ")")
    end
    if not ok_load or not vim.api.nvim_buf_is_loaded(bufnr) then
      return finish(string.format("Failed to load buffer for %s: %s", args.path, tostring(load_err)), true)
    end
    pcall(function()
      vim.bo[bufnr].buflisted = true
    end)
  end

  if not vim.bo[bufnr].modifiable then
    return finish(string.format("Buffer is not modifiable: %s", resolved.rel), true)
  end

  local edit = {
    bufnr = bufnr,
    rel = resolved.rel,
    path = resolved.canon,
    start_line = start_line,
    end_line = end_line,
    new_lines = split_edit_lines(args.new_content),
  }
  return when_review_free(edit, finish, handle, function()
    return apply_edit(edit, opts, finish)
  end)
end

local function truncate_bytes(text, max_bytes)
  if #text <= max_bytes then
    return text
  end
  return text:sub(1, max_bytes) .. string.format("\n... (output truncated at %d bytes)", max_bytes)
end

local function handle_run_command(args, opts, finish, handle)
  if type(args.command) ~= "string" or vim.trim(args.command) == "" then
    return finish("Missing required parameter: command", true)
  end

  local raw_cwd = (type(args.cwd) == "string" and args.cwd ~= "") and args.cwd or "."
  local resolved_cwd, err = resolve_workspace_path(raw_cwd, opts)
  if not resolved_cwd then
    return finish(err, true)
  end

  local st = uv.fs_stat(resolved_cwd.canon)
  if not st or st.type ~= "directory" then
    return finish(string.format("Working directory not found: %s", raw_cwd), true)
  end

  local command = args.command
  local timeout_ms = (type(opts) == "table" and tonumber(opts.cmd_timeout_ms)) or DEFAULT_CMD_TIMEOUT_MS
  local max_bytes = (type(opts) == "table" and tonumber(opts.max_cmd_output_bytes)) or DEFAULT_MAX_CMD_OUTPUT_BYTES

  local decided = false
  local function on_decision(approved)
    if decided or handle._cancelled then
      return
    end
    decided = true

    if approved ~= true then
      finish("Command rejected by user.", false)
      return
    end

    local note = unsaved_buffers_note(resolved_cwd.root_canon, resolved_cwd.root_canon)
    local ok_sys, proc = pcall(
      vim.system,
      { "sh", "-c", command },
      {
        cwd = resolved_cwd.canon,
        text = true,
        timeout = timeout_ms,
      },
      function(res)
        if handle._cancelled then
          return
        end
        handle._proc = nil

        local parts = {}
        local code_line = string.format("Exit code: %d", tonumber(res.code) or -1)
        if res.signal and res.signal ~= 0 then
          code_line = code_line .. string.format(" (signal %d)", res.signal)
        end
        parts[#parts + 1] = code_line

        local stdout = res.stdout or ""
        local stderr = res.stderr or ""
        if stdout ~= "" then
          parts[#parts + 1] = "stdout:\n" .. stdout
        end
        if stderr ~= "" then
          parts[#parts + 1] = "stderr:\n" .. stderr
        end
        if stdout == "" and stderr == "" then
          parts[#parts + 1] = "(no output)"
        end

        local combined = truncate_bytes(table.concat(parts, "\n"), max_bytes)
        finish(combined .. note, false)
      end
    )

    if not ok_sys then
      finish("Failed to execute command: " .. tostring(proc), true)
      return
    end

    handle._proc = proc
  end

  local confirm_fn = type(opts) == "table" and opts.confirm_fn or nil
  if type(confirm_fn) == "function" then
    local ok_cf, ret = pcall(confirm_fn, command, resolved_cwd.canon, on_decision)
    if not ok_cf then
      finish("Command confirmation failed: " .. tostring(ret), true)
      return
    end
    if not decided and type(ret) == "boolean" then
      on_decision(ret)
    end
  elseif resolve_auto_approve(opts) then
    on_decision(true)
  else
    vim.schedule(function()
      if decided or handle._cancelled then
        return
      end
      local ok_cf, choice = pcall(vim.fn.confirm, "Loom run command: " .. command, "&Yes\n&No", 2)
      on_decision(ok_cf and choice == 1)
    end)
  end
end

local HANDLERS = {
  read_file = handle_read_file,
  list_files = handle_list_files,
  grep = handle_grep,
  get_diagnostics = handle_get_diagnostics,
  edit_buffer = handle_edit_buffer,
  run_command = handle_run_command,
}

local function extract_tool_call(tool_call)
  if type(tool_call) ~= "table" then
    return nil, nil, "tool_call must be a table."
  end

  local fn = type(tool_call["function"]) == "table" and tool_call["function"] or nil
  local name = tool_call.name or (fn and fn.name)
  if type(name) ~= "string" or name == "" then
    return nil, nil, "tool_call.name must be a non-empty string."
  end

  local raw_args = tool_call.arguments
  if raw_args == nil and fn then
    raw_args = fn.arguments
  end
  if raw_args == nil then
    raw_args = tool_call.raw_arguments
  end

  local args
  if raw_args == nil then
    args = {}
  elseif type(raw_args) == "table" then
    args = raw_args
  elseif type(raw_args) == "string" then
    if raw_args:match("^%s*$") then
      args = {}
    else
      local ok, decoded = pcall(vim.json.decode, raw_args, JSON_DECODE_OPTS)
      if not ok or type(decoded) ~= "table" then
        return name, nil, string.format("Invalid JSON arguments for tool %q: %s", name, tostring(decoded))
      end
      args = decoded
    end
  else
    return name, nil, string.format("Invalid arguments type for tool %q: expected table or JSON string.", name)
  end

  return name, args, nil
end

--- Execute a tool call asynchronously.
--- Always invokes `callback(result_str, is_error)` via `vim.schedule` and never throws.
---@param tool_call table { id?, name, arguments (table|string) }
---@param opts table|function|nil { cwd?, allow_outside_cwd?, confirm_fn?, auto_approve?, cmd_timeout_ms?, grep_timeout_ms?, max_read_lines?, max_list_entries?, max_grep_matches?, max_cmd_output_bytes? }
---@param callback fun(result: string, is_error: boolean)|nil
---@return table handle { cancel: fun() }
function M.execute(tool_call, opts, callback)
  if type(opts) == "function" and callback == nil then
    callback = opts
    opts = {}
  end
  opts = type(opts) == "table" and opts or {}

  local done = false
  local handle = {
    _cancelled = false,
    _proc = nil,
  }

  local function finish(result_str, is_error)
    if done then
      return
    end
    done = true
    handle._proc = nil
    local text = type(result_str) == "string" and result_str or tostring(result_str or "")
    local err_flag = is_error == true
    vim.schedule(function()
      if type(callback) == "function" then
        callback(text, err_flag)
      end
    end)
  end

  function handle.cancel()
    if done or handle._cancelled then
      return
    end
    handle._cancelled = true
    if handle._unsubscribe then
      handle._unsubscribe()
      handle._unsubscribe = nil
    end
    local proc = handle._proc
    handle._proc = nil
    if proc and type(proc.kill) == "function" then
      pcall(proc.kill, proc, "sigterm")
    end
    finish("Tool execution cancelled.", true)
  end

  local name, args, parse_err = extract_tool_call(tool_call)
  if parse_err then
    finish(parse_err, true)
    return handle
  end

  local handler = HANDLERS[name]
  if not handler then
    finish(string.format("Unknown tool: %s", tostring(name)), true)
    return handle
  end

  local ok, run_err = pcall(handler, args, opts, finish, handle)
  if not ok then
    finish(string.format("Tool %q failed: %s", name, tostring(run_err)), true)
  end

  return handle
end

return M
