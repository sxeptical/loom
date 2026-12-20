local M = {}

M.ns = vim.api.nvim_create_namespace("loom_status")

M.SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

local DEFAULT_HL = "LoomStatus"
local DEFAULT_INTERVAL_MS = 100

local uv = vim.uv or vim.loop

---@class LoomStatusEntry
---@field bufnr integer
---@field line integer
---@field text string
---@field hl string
---@field chunks table[]|nil
---@field spinner boolean
---@field interval_ms integer
---@field frame_idx integer
---@field extmark_id integer|nil
---@field timer userdata|nil
---@field augroup integer|nil
---@field generation integer

---@type table<integer, LoomStatusEntry>
local active = {}
local next_generation = 0

local function normalize_bufnr(bufnr)
  if not bufnr or bufnr == 0 then
    return vim.api.nvim_get_current_buf()
  end
  return bufnr
end

local function ensure_highlights()
  vim.api.nvim_set_hl(0, "LoomStatus", { link = "StatusLine", default = true })
end

local function stop_timer(entry)
  if not entry or not entry.timer then
    return
  end
  local t = entry.timer
  entry.timer = nil
  pcall(function()
    t:stop()
  end)
  pcall(function()
    if not t:is_closing() then
      t:close()
    end
  end)
end

local function clear_augroup(entry)
  if not entry or not entry.augroup then
    return
  end
  local id = entry.augroup
  entry.augroup = nil
  pcall(vim.api.nvim_del_augroup_by_id, id)
end

local function format_badge_text(entry)
  local text = entry.text or ""
  if entry.spinner then
    local frame = M.SPINNER_FRAMES[entry.frame_idx] or M.SPINNER_FRAMES[1]
    if text ~= "" then
      return frame .. " " .. text
    end
    return frame
  end
  return text
end

local function clamp_line(bufnr, line_0idx)
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local max_line = math.max(0, line_count - 1)
  local target = tonumber(line_0idx) or 0
  target = math.floor(target)
  if target < 0 then
    return 0
  end
  if target > max_line then
    return max_line
  end
  return target
end

local function normalize_chunks(chunks, fallback_hl)
  if type(chunks) ~= "table" or #chunks == 0 then
    return nil, nil
  end
  local out = {}
  local parts = {}
  local hl_default = (type(fallback_hl) == "string" and fallback_hl ~= "") and fallback_hl or DEFAULT_HL
  for _, chunk in ipairs(chunks) do
    if type(chunk) == "table" then
      local chunk_text = chunk[1] ~= nil and tostring(chunk[1]) or ""
      local chunk_hl = (type(chunk[2]) == "string" and chunk[2] ~= "") and chunk[2] or hl_default
      out[#out + 1] = { chunk_text, chunk_hl }
      parts[#parts + 1] = chunk_text
    elseif type(chunk) == "string" then
      out[#out + 1] = { chunk, hl_default }
      parts[#parts + 1] = chunk
    end
  end
  if #out == 0 then
    return nil, nil
  end
  return out, table.concat(parts)
end

local function ensure_topfill_for_buf(bufnr)
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == bufnr then
      pcall(vim.api.nvim_win_call, win, function()
        local view = vim.fn.winsaveview()
        if type(view) == "table" and view.topline == 1 and (view.topfill or 0) == 0 then
          vim.fn.winrestview({ topfill = 1 })
        end
      end)
    end
  end
end

local function build_virt_line(entry)
  local hl = entry.hl or DEFAULT_HL
  if type(entry.chunks) == "table" and #entry.chunks > 0 then
    local line_chunks = {}
    if entry.spinner then
      local frame = M.SPINNER_FRAMES[entry.frame_idx] or M.SPINNER_FRAMES[1]
      line_chunks[#line_chunks + 1] = { frame .. " ", hl }
    end
    for _, chunk in ipairs(entry.chunks) do
      line_chunks[#line_chunks + 1] = { chunk[1], chunk[2] or hl }
    end
    return line_chunks
  end
  local display = format_badge_text(entry)
  return { { display, hl } }
end

local function render(entry)
  local bufnr = entry.bufnr
  if not vim.api.nvim_buf_is_valid(bufnr) then
    M.clear(bufnr)
    return nil
  end

  local row = clamp_line(bufnr, entry.line)
  entry.line = row

  local mark_opts = {
    virt_lines = { build_virt_line(entry) },
    virt_lines_above = true,
  }
  if entry.extmark_id then
    mark_opts.id = entry.extmark_id
  end

  local ok, id = pcall(vim.api.nvim_buf_set_extmark, bufnr, M.ns, row, 0, mark_opts)
  if not ok then
    -- If existing extmark id became invalid, retry without id
    mark_opts.id = nil
    vim.api.nvim_buf_clear_namespace(bufnr, M.ns, 0, -1)
    ok, id = pcall(vim.api.nvim_buf_set_extmark, bufnr, M.ns, row, 0, mark_opts)
  end

  if ok then
    entry.extmark_id = id
    if row == 0 then
      ensure_topfill_for_buf(bufnr)
    end
    return id
  end
  return nil
end

local function start_timer(entry)
  stop_timer(entry)
  if not entry.spinner then
    return
  end

  local bufnr = entry.bufnr
  local gen = entry.generation
  local interval = entry.interval_ms or DEFAULT_INTERVAL_MS
  if interval < 10 then
    interval = 10
  end

  local timer = uv.new_timer()
  if not timer then
    return
  end
  entry.timer = timer

  timer:start(
    interval,
    interval,
    vim.schedule_wrap(function()
      local current = active[bufnr]
      if not current or current.generation ~= gen or not current.spinner then
        pcall(function()
          timer:stop()
        end)
        pcall(function()
          if not timer:is_closing() then
            timer:close()
          end
        end)
        return
      end

      if not vim.api.nvim_buf_is_valid(bufnr) then
        M.clear(bufnr)
        return
      end

      current.frame_idx = (current.frame_idx % #M.SPINNER_FRAMES) + 1
      render(current)
    end)
  )
end

local function normalize_opts(opts)
  if type(opts) == "string" then
    return { text = opts }
  end
  if type(opts) == "table" then
    return opts
  end
  return {}
end

---@class LoomStatusOpts
---@field text? string
---@field hl? string
---@field chunks? table[]
---@field spinner? boolean
---@field interval_ms? integer
---@field line? integer

--- Render a virtual status badge above `line_0idx` in `bufnr`.
---@param bufnr integer|nil
---@param line_0idx integer|nil
---@param opts LoomStatusOpts|string|nil
---@return integer|nil extmark_id
function M.show(bufnr, line_0idx, opts)
  bufnr = normalize_bufnr(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end

  ensure_highlights()
  local parsed = normalize_opts(opts)

  -- Clean up any existing badge/timer on this buffer first
  M.clear(bufnr)

  next_generation = next_generation + 1
  local augroup = vim.api.nvim_create_augroup("LoomStatus_" .. tostring(bufnr), { clear = true })

  local hl = (type(parsed.hl) == "string" and parsed.hl ~= "") and parsed.hl or DEFAULT_HL
  local chunks, chunks_text = normalize_chunks(parsed.chunks, hl)
  local text = chunks_text ~= nil and chunks_text or (parsed.text ~= nil and tostring(parsed.text) or "")

  ---@type LoomStatusEntry
  local entry = {
    bufnr = bufnr,
    line = clamp_line(bufnr, line_0idx or 0),
    text = text,
    hl = hl,
    chunks = chunks,
    spinner = parsed.spinner == true,
    interval_ms = tonumber(parsed.interval_ms) or DEFAULT_INTERVAL_MS,
    frame_idx = 1,
    extmark_id = nil,
    timer = nil,
    augroup = augroup,
    generation = next_generation,
  }

  active[bufnr] = entry

  vim.api.nvim_create_autocmd("BufWipeout", {
    group = augroup,
    buffer = bufnr,
    once = true,
    callback = function()
      M.clear(bufnr)
    end,
  })

  local id = render(entry)
  if entry.spinner then
    start_timer(entry)
  end
  return id
end

--- Update text, highlight, spinner, or line on the active status badge for `bufnr`.
---@param bufnr integer|nil
---@param opts LoomStatusOpts|string|nil
---@return integer|nil extmark_id
function M.update(bufnr, opts)
  bufnr = normalize_bufnr(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    M.clear(bufnr)
    return nil
  end

  local parsed = normalize_opts(opts)
  local entry = active[bufnr]
  if not entry then
    if parsed.line ~= nil then
      return M.show(bufnr, parsed.line, parsed)
    end
    return nil
  end

  if parsed.line ~= nil then
    entry.line = clamp_line(bufnr, parsed.line)
  end
  if type(parsed.hl) == "string" and parsed.hl ~= "" then
    entry.hl = parsed.hl
  end
  if parsed.chunks ~= nil then
    local chunks, chunks_text = normalize_chunks(parsed.chunks, entry.hl)
    entry.chunks = chunks
    if chunks_text ~= nil then
      entry.text = chunks_text
    elseif parsed.text ~= nil then
      entry.text = tostring(parsed.text)
    end
  elseif parsed.text ~= nil then
    entry.chunks = nil
    entry.text = tostring(parsed.text)
  end
  if parsed.interval_ms ~= nil then
    entry.interval_ms = tonumber(parsed.interval_ms) or DEFAULT_INTERVAL_MS
  end

  local was_spinning = entry.spinner
  if parsed.spinner ~= nil then
    entry.spinner = parsed.spinner == true
  end

  if entry.spinner and not was_spinning then
    entry.frame_idx = 1
    start_timer(entry)
  elseif not entry.spinner and was_spinning then
    stop_timer(entry)
  elseif entry.spinner and parsed.interval_ms ~= nil then
    start_timer(entry)
  end

  return render(entry)
end

--- Stop any active spinner timer and clear status extmarks in `bufnr`.
---@param bufnr integer|nil
function M.clear(bufnr)
  bufnr = normalize_bufnr(bufnr)
  if not bufnr then
    return
  end

  local entry = active[bufnr]
  if entry then
    active[bufnr] = nil
    stop_timer(entry)
    clear_augroup(entry)
  end

  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_clear_namespace(bufnr, M.ns, 0, -1)
  end
end

--- Stop all active spinner timers and clear status extmarks across all tracked buffers.
function M.clear_all()
  local bufs = {}
  for bufnr in pairs(active) do
    table.insert(bufs, bufnr)
  end
  for _, bufnr in ipairs(bufs) do
    M.clear(bufnr)
  end
end

--- Return a read-only snapshot of the active status badge state for `bufnr` (or nil).
---@param bufnr integer|nil
---@return table|nil
function M.get(bufnr)
  bufnr = normalize_bufnr(bufnr)
  local entry = bufnr and active[bufnr] or nil
  if not entry then
    return nil
  end
  return {
    bufnr = entry.bufnr,
    line = entry.line,
    text = entry.text,
    hl = entry.hl,
    chunks = entry.chunks and vim.deepcopy(entry.chunks) or nil,
    spinner = entry.spinner,
    frame_idx = entry.frame_idx,
    extmark_id = entry.extmark_id,
    has_timer = entry.timer ~= nil,
  }
end

return M
