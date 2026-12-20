local config = require("loom.config")

local M = {}

M.ns = vim.api.nvim_create_namespace("loom_review_bar")

---@class LoomReviewBarEntry
---@field bufnr integer
---@field buf integer
---@field win integer
---@field target_win integer
---@field text string
---@field augroup integer|nil

---@type table<integer, LoomReviewBarEntry>
local active = {}

local function normalize_bufnr(bufnr)
  if not bufnr or bufnr == 0 then
    return vim.api.nvim_get_current_buf()
  end
  return bufnr
end

local function ensure_highlights()
  vim.api.nvim_set_hl(0, "LoomReviewAccept", { link = "DiagnosticOk", default = true })
  vim.api.nvim_set_hl(0, "LoomReviewReject", { link = "DiagnosticError", default = true })
  vim.api.nvim_set_hl(0, "LoomReviewRefine", { link = "DiagnosticInfo", default = true })
  vim.api.nvim_set_hl(0, "LoomPromptBorder", { link = "FloatBorder", default = true })
end

local function resolve_key(opt_val, cfg_val, default_val)
  if opt_val ~= nil then
    if opt_val == false or opt_val == "" then
      return nil
    end
    return tostring(opt_val)
  end
  if cfg_val ~= nil then
    if cfg_val == false or cfg_val == "" then
      return nil
    end
    return tostring(cfg_val)
  end
  return default_val
end

local function find_target_win(bufnr, preferred_win)
  if preferred_win and vim.api.nvim_win_is_valid(preferred_win) then
    if vim.api.nvim_win_get_buf(preferred_win) == bufnr then
      return preferred_win
    end
  end

  local cur_win = vim.api.nvim_get_current_win()
  if cur_win and vim.api.nvim_win_is_valid(cur_win) and vim.api.nvim_win_get_buf(cur_win) == bufnr then
    return cur_win
  end

  local ok_id, win_id = pcall(vim.fn.bufwinid, bufnr)
  if ok_id and type(win_id) == "number" and win_id ~= -1 and vim.api.nvim_win_is_valid(win_id) then
    return win_id
  end

  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == bufnr then
      return win
    end
  end

  return nil
end

local function build_content(opts)
  local cfg = config.get()
  local km = (type(cfg) == "table" and type(cfg.inline_edit) == "table" and type(cfg.inline_edit.keymaps) == "table")
      and cfg.inline_edit.keymaps
    or {}

  local accept_key = resolve_key(opts.accept_key, km.accept, "ga")
  local reject_key = resolve_key(opts.reject_key, km.reject, "gr")
  local refine_key = resolve_key(opts.refine_key, km.refine, "gf")

  local parts = { " " }
  local spans = {}
  local byte_pos = 1

  local function add_pill(label, hl_group)
    if #spans > 0 then
      parts[#parts + 1] = " "
      byte_pos = byte_pos + 1

      local sep = "│"
      spans[#spans + 1] = {
        start_col = byte_pos,
        end_col = byte_pos + #sep,
        hl_group = "Comment",
      }
      parts[#parts + 1] = sep
      byte_pos = byte_pos + #sep

      parts[#parts + 1] = " "
      byte_pos = byte_pos + 1
    end

    spans[#spans + 1] = {
      start_col = byte_pos,
      end_col = byte_pos + #label,
      hl_group = hl_group,
    }
    parts[#parts + 1] = label
    byte_pos = byte_pos + #label
  end

  if accept_key then
    add_pill(string.format("✓ Yes [%s]", accept_key), "LoomReviewAccept")
  end
  if reject_key then
    add_pill(string.format("✗ No [%s]", reject_key), "LoomReviewReject")
  end
  if refine_key then
    add_pill(string.format("↻ Refine [%s]", refine_key), "LoomReviewRefine")
  end

  parts[#parts + 1] = " "
  return table.concat(parts), spans
end

local function build_win_config(target_win, text)
  local win_width = math.max(1, vim.api.nvim_win_get_width(target_win))
  local win_height = math.max(1, vim.api.nvim_win_get_height(target_win))

  local border = "rounded"
  local border_w = 2
  if win_width < 4 or win_height < 3 then
    border = "none"
    border_w = 0
  end

  local text_width = vim.fn.strdisplaywidth(text)
  if type(text_width) ~= "number" or text_width < 1 then
    text_width = math.max(1, #text)
  end

  local max_width = math.max(1, win_width - border_w)
  local width = math.max(1, math.min(text_width, max_width))
  local total_w = width + border_w
  local col = math.max(0, win_width - total_w)

  return {
    relative = "win",
    win = target_win,
    row = 0,
    col = col,
    width = width,
    height = 1,
    style = "minimal",
    border = border,
    focusable = false,
    noautocmd = true,
    zindex = 45,
  }
end

local function cleanup_entry(entry)
  if not entry then
    return
  end

  if entry.augroup then
    local id = entry.augroup
    entry.augroup = nil
    pcall(vim.api.nvim_del_augroup_by_id, id)
  end

  local win = entry.win
  local buf = entry.buf
  entry.win = nil
  entry.buf = nil

  local function close_handles()
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if buf and vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end

  close_handles()

  if (win and vim.api.nvim_win_is_valid(win)) or (buf and vim.api.nvim_buf_is_valid(buf)) then
    vim.schedule(close_handles)
  end
end

---@class LoomReviewBarOpts
---@field start_line? integer
---@field end_line? integer
---@field accept_key? string|boolean
---@field reject_key? string|boolean
---@field refine_key? string|boolean
---@field win? integer

---@class LoomReviewBarInfo
---@field buf integer
---@field win integer
---@field text string

--- Show (or replace) the floating Yes/No review indicator bar anchored inside
--- the window displaying `bufnr`.
---@param bufnr integer|nil
---@param opts LoomReviewBarOpts|nil
---@return LoomReviewBarInfo|nil
function M.show(bufnr, opts)
  bufnr = normalize_bufnr(bufnr)
  opts = opts or {}

  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end

  M.close(bufnr)

  local target_win = find_target_win(bufnr, opts.win)
  if not target_win then
    return nil
  end

  ensure_highlights()

  local text, spans = build_content(opts)
  if #spans == 0 then
    return nil
  end

  local float_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[float_buf].buftype = "nofile"
  vim.bo[float_buf].bufhidden = "wipe"
  vim.bo[float_buf].swapfile = false
  vim.bo[float_buf].undofile = false
  vim.bo[float_buf].filetype = "loom-review-bar"

  vim.api.nvim_buf_set_lines(float_buf, 0, -1, false, { text })
  for _, span in ipairs(spans) do
    pcall(vim.api.nvim_buf_set_extmark, float_buf, M.ns, 0, span.start_col, {
      end_row = 0,
      end_col = span.end_col,
      hl_group = span.hl_group,
    })
  end
  vim.bo[float_buf].modifiable = false

  local win_cfg = build_win_config(target_win, text)
  local ok_open, float_win = pcall(vim.api.nvim_open_win, float_buf, false, win_cfg)
  if not ok_open or not float_win or not vim.api.nvim_win_is_valid(float_win) then
    if vim.api.nvim_buf_is_valid(float_buf) then
      pcall(vim.api.nvim_buf_delete, float_buf, { force = true })
    end
    return nil
  end

  vim.wo[float_win].wrap = false
  vim.wo[float_win].number = false
  vim.wo[float_win].relativenumber = false
  vim.wo[float_win].signcolumn = "no"
  vim.wo[float_win].foldcolumn = "0"
  vim.wo[float_win].cursorline = false
  vim.wo[float_win].spell = false
  pcall(function()
    vim.wo[float_win].winhighlight = "FloatBorder:LoomPromptBorder"
  end)

  local augroup = vim.api.nvim_create_augroup("LoomReviewBar_" .. tostring(bufnr), { clear = true })

  ---@type LoomReviewBarEntry
  local entry = {
    bufnr = bufnr,
    buf = float_buf,
    win = float_win,
    target_win = target_win,
    text = text,
    augroup = augroup,
  }
  active[bufnr] = entry

  local function on_external_close()
    if active[bufnr] == entry then
      active[bufnr] = nil
      cleanup_entry(entry)
    end
  end

  vim.api.nvim_create_autocmd("BufWipeout", {
    group = augroup,
    buffer = bufnr,
    once = true,
    callback = on_external_close,
  })

  vim.api.nvim_create_autocmd("WinClosed", {
    group = augroup,
    pattern = { tostring(float_win), tostring(target_win) },
    once = true,
    callback = on_external_close,
  })

  vim.api.nvim_create_autocmd("WinResized", {
    group = augroup,
    callback = function()
      if active[bufnr] ~= entry then
        return
      end
      if not vim.api.nvim_win_is_valid(target_win) or not vim.api.nvim_win_is_valid(float_win) then
        on_external_close()
        return
      end
      pcall(vim.api.nvim_win_set_config, float_win, build_win_config(target_win, text))
    end,
  })

  return {
    buf = float_buf,
    win = float_win,
    text = text,
  }
end

--- Close the floating review indicator bar for `bufnr` (defaults to current buffer).
---@param bufnr integer|nil
function M.close(bufnr)
  bufnr = normalize_bufnr(bufnr)
  if not bufnr then
    return
  end

  local entry = active[bufnr]
  if not entry then
    return
  end

  active[bufnr] = nil
  cleanup_entry(entry)
end

--- Close all active floating review indicator bars across all buffers.
function M.close_all()
  local bufs = {}
  for bufnr in pairs(active) do
    bufs[#bufs + 1] = bufnr
  end
  for _, bufnr in ipairs(bufs) do
    M.close(bufnr)
  end
end

--- Return info about the active floating review bar for `bufnr`, or nil.
---@param bufnr integer|nil
---@return LoomReviewBarInfo|nil
function M.get(bufnr)
  bufnr = normalize_bufnr(bufnr)
  local entry = bufnr and active[bufnr] or nil
  if not entry then
    return nil
  end
  if not entry.win or not vim.api.nvim_win_is_valid(entry.win) or not entry.buf or not vim.api.nvim_buf_is_valid(entry.buf) then
    active[bufnr] = nil
    cleanup_entry(entry)
    return nil
  end
  return {
    buf = entry.buf,
    win = entry.win,
    text = entry.text,
  }
end

return M
