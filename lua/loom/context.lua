local config = require("loom.config")

local M = {}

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
    start_line = s,
    end_line = e,
    before = table.concat(before_lines, "\n"),
    selected = table.concat(selected_lines, "\n"),
    selected_lines = selected_lines,
    after = table.concat(after_lines, "\n"),
    diagnostics = diagnostics,
  }
end

return M
