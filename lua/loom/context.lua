local config = require("loom.config")

local M = {}

local uv = vim.uv or vim.loop

M.ROOT_MARKERS = {
  ".git",
  "pyproject.toml",
  "package.json",
  "Cargo.toml",
  "go.mod",
  "Makefile",
  "CMakeLists.txt",
  "pubspec.yaml",
  ".luarc.json",
  "stylua.toml",
  "init.lua",
}

local DEFAULT_MAX_OPEN_BUFFERS = 15

local SEVERITY_LABELS = {
  [vim.diagnostic.severity.ERROR] = "ERROR",
  [vim.diagnostic.severity.WARN] = "WARN",
  [vim.diagnostic.severity.INFO] = "INFO",
  [vim.diagnostic.severity.HINT] = "HINT",
}

local SEVERITY_RANK = {
  ERROR = 1,
  WARN = 2,
  INFO = 3,
  HINT = 4,
}

local function normalize_bufnr(bufnr)
  if not bufnr or bufnr == 0 then
    return vim.api.nvim_get_current_buf()
  end
  return bufnr
end

local function normalize_severity(sev)
  if type(sev) == "number" then
    return SEVERITY_LABELS[sev] or "INFO"
  end
  if type(sev) == "string" then
    local upper = sev:upper()
    if SEVERITY_RANK[upper] then
      return upper
    end
  end
  return "INFO"
end

local function get_cursor_pos(bufnr, opts)
  if opts and type(opts.row) == "number" and type(opts.col) == "number" then
    return opts.row, opts.col
  end

  if bufnr == vim.api.nvim_get_current_buf() then
    local pos = vim.api.nvim_win_get_cursor(0)
    return pos[1] - 1, pos[2]
  end

  local win = vim.fn.bufwinid(bufnr)
  if win and win ~= -1 and vim.api.nvim_win_is_valid(win) then
    local pos = vim.api.nvim_win_get_cursor(win)
    return pos[1] - 1, pos[2]
  end

  return 0, 0
end

--- Return indentation settings for a buffer.
---@param bufnr integer|nil
---@return { style: "spaces"|"tabs", width: integer, unit: string }
function M.get_indent_info(bufnr)
  bufnr = normalize_bufnr(bufnr)
  local expandtab = vim.bo[bufnr].expandtab
  local width = vim.bo[bufnr].shiftwidth
  if not width or width <= 0 then
    width = vim.bo[bufnr].tabstop
  end
  if not width or width <= 0 then
    width = 4
  end
  if expandtab then
    return {
      style = "spaces",
      width = width,
      unit = string.rep(" ", width),
    }
  end
  return {
    style = "tabs",
    width = width,
    unit = "\t",
  }
end

--- Collect cursor-relative buffer context for ghost-text / FIM completion.
--- `max_prefix_lines` limits the total number of lines in `prefix` (including the
--- current line up to `col`); `max_suffix_lines` limits the total number of lines
--- in `suffix` (including the remainder of the current line after `col`).
---@param bufnr integer|nil
---@param opts table|nil { max_prefix_lines?, max_suffix_lines?, row?, col? }
---@return table
function M.get_cursor_context(bufnr, opts)
  bufnr = normalize_bufnr(bufnr)
  opts = opts or {}

  local cfg = config.get()
  local ghost_cfg = (cfg and cfg.ghost) or {}
  local max_prefix_lines = opts.max_prefix_lines
  if max_prefix_lines == nil then
    max_prefix_lines = ghost_cfg.max_prefix_lines or 120
  end
  local max_suffix_lines = opts.max_suffix_lines
  if max_suffix_lines == nil then
    max_suffix_lines = ghost_cfg.max_suffix_lines or 40
  end

  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local row, col = get_cursor_pos(bufnr, opts)
  if line_count == 0 then
    row = 0
  else
    row = math.max(0, math.min(row, line_count - 1))
  end

  local line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ""
  col = math.max(0, math.min(col, #line))

  local prefix = ""
  if max_prefix_lines > 0 then
    local start_row = math.max(0, row - (max_prefix_lines - 1))
    local parts = {}
    if start_row < row then
      parts = vim.api.nvim_buf_get_lines(bufnr, start_row, row, false)
    end
    parts[#parts + 1] = line:sub(1, col)
    prefix = table.concat(parts, "\n")
  end

  local suffix = ""
  if max_suffix_lines > 0 then
    local parts = { line:sub(col + 1) }
    local extra_after = max_suffix_lines - 1
    if extra_after > 0 and row + 1 < line_count then
      local end_row = math.min(line_count, row + 1 + extra_after)
      local after_lines = vim.api.nvim_buf_get_lines(bufnr, row + 1, end_row, false)
      for i = 1, #after_lines do
        parts[#parts + 1] = after_lines[i]
      end
    end
    suffix = table.concat(parts, "\n")
  end

  return {
    bufnr = bufnr,
    changedtick = vim.api.nvim_buf_get_changedtick(bufnr),
    filepath = vim.api.nvim_buf_get_name(bufnr),
    filetype = vim.bo[bufnr].filetype or "",
    row = row,
    col = col,
    line = line,
    line_indent = line:sub(1, col):match("^[ \t]*") or "",
    indent = M.get_indent_info(bufnr),
    prefix = prefix,
    suffix = suffix,
  }
end

--- Collect normalized diagnostics for a buffer, optionally filtered to a 1-indexed inclusive line range.
---@param bufnr integer|nil
---@param start_line integer|nil 1-indexed inclusive
---@param end_line integer|nil 1-indexed inclusive
---@return table[]
function M.get_diagnostics(bufnr, start_line, end_line)
  bufnr = normalize_bufnr(bufnr)

  if start_line and end_line and start_line > end_line then
    start_line, end_line = end_line, start_line
  end

  local raw = vim.diagnostic.get(bufnr)
  local results = {}

  for _, d in ipairs(raw) do
    local lnum = (d.lnum or 0) + 1
    local diag_end = d.end_lnum and (d.end_lnum + 1) or lnum
    local col = (d.col or 0) + 1

    local in_range = true
    if start_line and diag_end < start_line then
      in_range = false
    end
    if end_line and lnum > end_line then
      in_range = false
    end

    if in_range then
      results[#results + 1] = {
        lnum = lnum,
        col = col,
        severity = normalize_severity(d.severity),
        message = d.message or "",
        source = d.source or "",
      }
    end
  end

  table.sort(results, function(a, b)
    if a.lnum ~= b.lnum then
      return a.lnum < b.lnum
    end
    if a.col ~= b.col then
      return a.col < b.col
    end
    local ra = SEVERITY_RANK[a.severity] or 99
    local rb = SEVERITY_RANK[b.severity] or 99
    if ra ~= rb then
      return ra < rb
    end
    return a.message < b.message
  end)

  return results
end

--- Format normalized diagnostics into a human- and LLM-readable prompt block.
---@param diags table[]|nil
---@return string
function M.format_diagnostics(diags)
  if type(diags) ~= "table" or #diags == 0 then
    return ""
  end

  local lines = {}
  for _, d in ipairs(diags) do
    local msg = tostring(d.message or ""):gsub("\r\n", "\n"):gsub("\n", "\n  ")
    local severity = d.severity or "INFO"
    local lnum = d.lnum or 1
    local col = d.col or 1
    if type(d.source) == "string" and d.source ~= "" then
      lines[#lines + 1] = string.format("- [line %d:%d] %s (%s): %s", lnum, col, severity, d.source, msg)
    else
      lines[#lines + 1] = string.format("- [line %d:%d] %s: %s", lnum, col, severity, msg)
    end
  end

  return table.concat(lines, "\n")
end

--- Collect line-range context (1-indexed inclusive) with surrounding lines and diagnostics.
---@param bufnr integer|nil
---@param start_line integer 1-indexed inclusive
---@param end_line integer 1-indexed inclusive
---@param opts table|nil { max_before_lines?, max_after_lines?, context_lines?, include_diagnostics? }
---@return table
function M.get_range_context(bufnr, start_line, end_line, opts)
  bufnr = normalize_bufnr(bufnr)
  opts = opts or {}

  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local s = tonumber(start_line) or 1
  local e = tonumber(end_line) or s
  if s > e then
    s, e = e, s
  end

  local max_line = math.max(1, line_count)
  s = math.max(1, math.min(s, max_line))
  e = math.max(1, math.min(e, max_line))

  local default_ctx = opts.context_lines or 40
  local max_before = opts.max_before_lines
  if max_before == nil then
    max_before = default_ctx
  end
  local max_after = opts.max_after_lines
  if max_after == nil then
    max_after = default_ctx
  end

  local before_lines = {}
  if max_before > 0 and s > 1 then
    local before_start = math.max(0, (s - 1) - max_before)
    before_lines = vim.api.nvim_buf_get_lines(bufnr, before_start, s - 1, false)
  end

  local selected_lines = {}
  if line_count > 0 then
    selected_lines = vim.api.nvim_buf_get_lines(bufnr, s - 1, e, false)
  end

  local after_lines = {}
  if max_after > 0 and e < line_count then
    local after_end = math.min(line_count, e + max_after)
    after_lines = vim.api.nvim_buf_get_lines(bufnr, e, after_end, false)
  end

  local diagnostics = {}
  if opts.include_diagnostics ~= false then
    diagnostics = M.get_diagnostics(bufnr, s, e)
  end

  return {
    bufnr = bufnr,
    changedtick = vim.api.nvim_buf_get_changedtick(bufnr),
    filepath = vim.api.nvim_buf_get_name(bufnr),
    filetype = vim.bo[bufnr].filetype or "",
    indent = M.get_indent_info(bufnr),
    start_line = s,
    end_line = e,
    before = table.concat(before_lines, "\n"),
    selected = table.concat(selected_lines, "\n"),
    selected_lines = selected_lines,
    after = table.concat(after_lines, "\n"),
    diagnostics = diagnostics,
  }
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

local function canonical_path(path)
  local norm = normalize_path(path)
  if norm == "" then
    return ""
  end
  local real = uv.fs_realpath(norm)
  if real then
    return normalize_path(real)
  end
  return norm
end

local function is_normal_editor_buf(bufnr)
  if type(bufnr) ~= "number" or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  local bt = vim.bo[bufnr].buftype or ""
  if bt ~= "" then
    return false
  end
  local ft = vim.bo[bufnr].filetype or ""
  if ft == "loom-chat-input" or ft == "loom-prompt" then
    return false
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name:match("^loom://") then
    return false
  end
  return true
end

local function is_normal_win(win)
  if type(win) ~= "number" or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local ok_cfg, cfg = pcall(vim.api.nvim_win_get_config, win)
  if not ok_cfg or type(cfg) ~= "table" or (cfg.relative and cfg.relative ~= "") then
    return false
  end
  local ok_buf, bufnr = pcall(vim.api.nvim_win_get_buf, win)
  if not ok_buf then
    return false
  end
  return is_normal_editor_buf(bufnr)
end

local function compute_relpath(abs_path, root_norm, root_canon)
  if abs_path == "" then
    return ""
  end
  if not root_norm or root_norm == "" then
    return vim.fn.fnamemodify(abs_path, ":.")
  end

  if abs_path == root_norm then
    return "."
  end
  if root_norm == "/" then
    if abs_path:sub(1, 1) == "/" then
      return abs_path:sub(2)
    end
  elseif abs_path:sub(1, #root_norm + 1) == (root_norm .. "/") then
    return abs_path:sub(#root_norm + 2)
  end

  local canon = canonical_path(abs_path)
  if root_canon and root_canon ~= "" then
    if canon == root_canon then
      return "."
    end
    if root_canon == "/" then
      if canon:sub(1, 1) == "/" then
        return canon:sub(2)
      end
    elseif canon:sub(1, #root_canon + 1) == (root_canon .. "/") then
      return canon:sub(#root_canon + 2)
    end
  end

  return abs_path
end

--- Resolve the active normal editor buffer and window (ignoring loom:// sidebar and special buftypes).
---@param origin_win integer|nil
---@return integer|nil bufnr
---@return integer|nil win
function M.resolve_editor_buf(origin_win)
  if type(origin_win) == "number" and vim.api.nvim_win_is_valid(origin_win) then
    local buf = vim.api.nvim_win_get_buf(origin_win)
    if is_normal_editor_buf(buf) then
      return buf, origin_win
    end
  end

  local ok_cur, cur_win = pcall(vim.api.nvim_get_current_win)
  if ok_cur and is_normal_win(cur_win) then
    return vim.api.nvim_win_get_buf(cur_win), cur_win
  end

  local ok_wins, wins = pcall(vim.api.nvim_tabpage_list_wins, 0)
  if ok_wins and type(wins) == "table" then
    for _, win in ipairs(wins) do
      if is_normal_win(win) then
        return vim.api.nvim_win_get_buf(win), win
      end
    end
  end

  local ok_info, infos = pcall(vim.fn.getbufinfo, { buflisted = 1 })
  if ok_info and type(infos) == "table" then
    local candidates = {}
    for _, info in ipairs(infos) do
      if is_normal_editor_buf(info.bufnr) then
        candidates[#candidates + 1] = info
      end
    end
    table.sort(candidates, function(a, b)
      local la = tonumber(a.lastused) or 0
      local lb = tonumber(b.lastused) or 0
      if la ~= lb then
        return la > lb
      end
      return (a.bufnr or 0) > (b.bufnr or 0)
    end)
    if candidates[1] then
      local buf = candidates[1].bufnr
      local win = vim.fn.bufwinid(buf)
      if type(win) == "number" and win ~= -1 and vim.api.nvim_win_is_valid(win) then
        return buf, win
      end
      return buf, nil
    end
  end

  return nil, nil
end

--- Detect the project workspace root for a buffer or the active editor buffer.
---@param bufnr integer|nil
---@param opts table|nil { cwd?, origin_win? }
---@return string
function M.detect_workspace_root(bufnr, opts)
  opts = opts or {}
  if type(opts.cwd) == "string" and opts.cwd ~= "" then
    return opts.cwd
  end

  local target_buf = nil
  if type(bufnr) == "number" then
    local b = normalize_bufnr(bufnr)
    if is_normal_editor_buf(b) then
      target_buf = b
    end
  end
  if not target_buf then
    target_buf = M.resolve_editor_buf(opts.origin_win)
  end

  if target_buf then
    local filepath = vim.api.nvim_buf_get_name(target_buf)
    if type(filepath) == "string" and filepath ~= "" then
      local abs_path = normalize_path(vim.fn.fnamemodify(filepath, ":p"))
      local file_dir = normalize_path(vim.fs.dirname(abs_path))

      local search_dir = file_dir
      while search_dir ~= "" and search_dir ~= "/" and vim.fn.isdirectory(search_dir) == 0 do
        local parent = normalize_path(vim.fs.dirname(search_dir))
        if parent == search_dir then
          break
        end
        search_dir = parent
      end

      local raw_home = (uv.os_homedir and uv.os_homedir()) or vim.env.HOME or ""
      local home_dir = raw_home ~= "" and normalize_path(raw_home) or ""
      local home_canon = home_dir ~= "" and canonical_path(home_dir) or ""
      local file_dir_canon = file_dir ~= "" and canonical_path(file_dir) or ""

      local function is_disallowed_home(candidate)
        if home_dir == "" then
          return false
        end
        local cand_canon = canonical_path(candidate)
        local is_home = (candidate == home_dir) or (home_canon ~= "" and cand_canon == home_canon)
        local file_in_home = (file_dir == home_dir) or (home_canon ~= "" and file_dir_canon == home_canon)
        return is_home and not file_in_home
      end

      if search_dir ~= "" then
        local git_root = vim.fs.root(search_dir, { ".git" })
        if type(git_root) == "string" and git_root ~= "" then
          git_root = normalize_path(git_root)
          if not is_disallowed_home(git_root) then
            return git_root
          end
        end

        local marker_root = vim.fs.root(search_dir, M.ROOT_MARKERS)
        if type(marker_root) == "string" and marker_root ~= "" then
          marker_root = normalize_path(marker_root)
          if not is_disallowed_home(marker_root) then
            return marker_root
          end
        end
      end

      if file_dir ~= "" then
        return file_dir
      end
    end
  end

  return vim.fn.getcwd()
end

--- Return listed normal editor buffers with paths relative to `root` (capped at 15).
---@param root string|nil
---@return table[]
function M.get_open_buffers(root)
  local root_norm = (type(root) == "string" and root ~= "") and normalize_path(vim.fn.fnamemodify(root, ":p")) or nil
  local root_canon = root_norm and canonical_path(root_norm) or nil

  local ok_info, infos = pcall(vim.fn.getbufinfo, { buflisted = 1 })
  if not ok_info or type(infos) ~= "table" then
    return {}
  end

  local candidates = {}
  for _, info in ipairs(infos) do
    if is_normal_editor_buf(info.bufnr) then
      candidates[#candidates + 1] = info
    end
  end

  table.sort(candidates, function(a, b)
    local la = tonumber(a.lastused) or 0
    local lb = tonumber(b.lastused) or 0
    if la ~= lb then
      return la > lb
    end
    return (a.bufnr or 0) < (b.bufnr or 0)
  end)

  local results = {}
  for _, info in ipairs(candidates) do
    if #results >= DEFAULT_MAX_OPEN_BUFFERS then
      break
    end
    local bufnr = info.bufnr
    local name = vim.api.nvim_buf_get_name(bufnr)
    local path = name ~= "" and normalize_path(vim.fn.fnamemodify(name, ":p")) or ""
    local relpath = compute_relpath(path, root_norm, root_canon)
    local line_count = vim.api.nvim_buf_is_loaded(bufnr) and vim.api.nvim_buf_line_count(bufnr) or (tonumber(info.linecount) or 0)

    results[#results + 1] = {
      bufnr = bufnr,
      path = path,
      relpath = relpath,
      filetype = vim.bo[bufnr].filetype or "",
      line_count = line_count,
      modified = vim.bo[bufnr].modified == true,
    }
  end

  return results
end

return M
