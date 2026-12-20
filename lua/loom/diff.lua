local config = require("loom.config")

local M = {}

M.ns = vim.api.nvim_create_namespace("loom_diff")

---@type table<integer, table>
local sessions = {}

local function normalize_bufnr(bufnr)
  if not bufnr or bufnr == 0 then
    return vim.api.nvim_get_current_buf()
  end
  return bufnr
end

local function load_optional(modname)
  local ok, mod = pcall(require, modname)
  if ok then
    return mod
  end
  return nil
end

local function ensure_highlights()
  vim.api.nvim_set_hl(0, "LoomDiffAdd", { link = "DiffAdd", default = true })
  vim.api.nvim_set_hl(0, "LoomDiffDelete", { link = "DiffDelete", default = true })
  vim.api.nvim_set_hl(0, "LoomReviewAccept", { link = "DiagnosticOk", default = true })
  vim.api.nvim_set_hl(0, "LoomReviewReject", { link = "DiagnosticError", default = true })
  vim.api.nvim_set_hl(0, "LoomReviewRefine", { link = "DiagnosticInfo", default = true })
end

local function normalize_lines(lines)
  if lines == nil then
    return {}
  end
  if type(lines) == "string" then
    local normalized = lines:gsub("\r\n", "\n"):gsub("\r", "\n")
    if normalized == "" then
      return {}
    end
    return vim.split(normalized, "\n", { plain = true })
  end
  local out = {}
  for _, item in ipairs(lines) do
    local s = tostring(item or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
    if s:find("\n", 1, true) then
      for _, part in ipairs(vim.split(s, "\n", { plain = true })) do
        out[#out + 1] = part
      end
    else
      out[#out + 1] = s
    end
  end
  return out
end

local function clear_ghost(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  local ghost = package.loaded["loom.ghost"]
  if type(ghost) ~= "table" then
    return
  end
  if ghost.ns then
    pcall(vim.api.nvim_buf_clear_namespace, bufnr, ghost.ns, 0, -1)
  end
  if type(ghost.has_suggestion) == "function" and ghost.has_suggestion(bufnr) then
    if type(ghost.clear) == "function" then
      pcall(ghost.clear, bufnr)
    end
  end
end

local function cancel_stream(session)
  if not session or not session.stream_handle then
    return
  end
  local handle = session.stream_handle
  session.stream_handle = nil
  if type(handle) == "table" and type(handle.cancel) == "function" then
    pcall(handle.cancel)
  elseif type(handle) == "function" then
    pcall(handle)
  end
end

local function clear_augroup(session)
  if not session or not session._augroup then
    return
  end
  local id = session._augroup
  session._augroup = nil
  pcall(vim.api.nvim_del_augroup_by_id, id)
end

local function clear_status(bufnr)
  local status = load_optional("loom.ui.status")
  if status and type(status.clear) == "function" then
    pcall(status.clear, bufnr)
  end
end

local function clear_review_bar(bufnr)
  local review_bar = load_optional("loom.ui.review_bar")
  if review_bar and type(review_bar.close) == "function" then
    pcall(review_bar.close, bufnr)
  end
end

local function get_review_keymaps()
  local cfg = config.get()
  local km = (type(cfg) == "table" and type(cfg.inline_edit) == "table" and type(cfg.inline_edit.keymaps) == "table")
      and cfg.inline_edit.keymaps
    or {}
  local accept = km.accept
  if accept == nil then
    accept = "ga"
  end
  local reject = km.reject
  if reject == nil then
    reject = "gr"
  end
  local refine = km.refine
  if refine == nil then
    refine = "gf"
  end
  return {
    accept = accept,
    reject = reject,
    refine = refine,
  }
end

local function get_buf_local_map(bufnr, mode, lhs)
  local ok, mapping = pcall(vim.api.nvim_buf_call, bufnr, function()
    local m = vim.fn.maparg(lhs, mode, false, true)
    if type(m) == "table" and next(m) ~= nil and m.buffer == 1 then
      return m
    end
    return nil
  end)
  if ok then
    return mapping
  end
  return nil
end

local function attach_review_keymaps(bufnr, session)
  if session.keymaps_attached or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end

  local km = get_review_keymaps()
  local specs = {
    {
      lhs = km.accept,
      desc = "Loom: accept inline diff",
      fn = function()
        M.accept(bufnr)
      end,
    },
    {
      lhs = km.reject,
      desc = "Loom: reject inline diff",
      fn = function()
        M.reject(bufnr)
      end,
    },
    {
      lhs = km.refine,
      desc = "Loom: refine inline diff",
      fn = function()
        local current = sessions[bufnr]
        if not current then
          return
        end
        if type(current.on_refine) == "function" then
          current.on_refine(current)
        end
      end,
    },
  }

  local saved = {}
  local seen = {}
  for _, spec in ipairs(specs) do
    if type(spec.lhs) == "string" and spec.lhs ~= "" and not seen[spec.lhs] then
      seen[spec.lhs] = true
      local prev = get_buf_local_map(bufnr, "n", spec.lhs)
      saved[#saved + 1] = { lhs = spec.lhs, prev = prev }
      vim.keymap.set("n", spec.lhs, spec.fn, {
        buffer = bufnr,
        silent = true,
        nowait = true,
        desc = spec.desc,
      })
    end
  end

  session.saved_keymaps = saved
  session.keymaps_attached = true
end

local function restore_review_keymaps(bufnr, session)
  if not session or type(session.saved_keymaps) ~= "table" then
    return
  end

  local saved = session.saved_keymaps
  session.saved_keymaps = {}
  session.keymaps_attached = false

  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end

  for _, entry in ipairs(saved) do
    local lhs = entry.lhs
    local prev = entry.prev
    pcall(vim.keymap.del, "n", lhs, { buffer = bufnr })
    if type(prev) == "table" then
      local target = prev.callback or prev.rhs
      if target ~= nil then
        local map_opts = {
          buffer = bufnr,
          silent = prev.silent == 1,
          expr = prev.expr == 1,
          nowait = prev.nowait == 1,
          remap = prev.noremap == 0,
          desc = prev.desc,
        }
        if prev.expr == 1 and prev.replace_keycodes ~= nil then
          map_opts.replace_keycodes = prev.replace_keycodes == 1
        end
        pcall(vim.keymap.set, "n", lhs, target, map_opts)
      end
    end
  end
end

local function lines_to_diff_str(lines)
  if #lines == 0 then
    return ""
  end
  return table.concat(lines, "\n") .. "\n"
end

local function compute_hunks(original_lines, new_lines)
  if type(vim.diff) == "function" then
    local ok, hunks = pcall(
      vim.diff,
      lines_to_diff_str(original_lines),
      lines_to_diff_str(new_lines),
      { result_type = "indices" }
    )
    if ok and type(hunks) == "table" then
      return hunks
    end
  end

  -- Clean fallback if vim.diff is unavailable: treat whole range as one hunk if different.
  if vim.deep_equal(original_lines, new_lines) then
    return {}
  end
  local start_a = #original_lines > 0 and 1 or 0
  local start_b = #new_lines > 0 and 1 or 0
  return { { start_a, #original_lines, start_b, #new_lines } }
end

local function render_diff_extmarks(bufnr, start_0, original_lines, new_lines)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end

  ensure_highlights()
  vim.api.nvim_buf_clear_namespace(bufnr, M.ns, 0, -1)

  local buf_line_count = vim.api.nvim_buf_line_count(bufnr)
  if buf_line_count == 0 then
    return
  end

  local hunks = compute_hunks(original_lines, new_lines)
  for _, hunk in ipairs(hunks) do
    local start_a, count_a, start_b, count_b = hunk[1], hunk[2], hunk[3], hunk[4]

    -- Highlight added / modified lines in buffer
    if count_b > 0 then
      for i = 0, count_b - 1 do
        local row = start_0 + (start_b - 1) + i
        if row >= 0 and row < buf_line_count then
          pcall(vim.api.nvim_buf_set_extmark, bufnr, M.ns, row, 0, {
            line_hl_group = "LoomDiffAdd",
            sign_text = "+",
            sign_hl_group = "LoomDiffAdd",
            priority = 200,
          })
        end
      end
    end

    -- Render deleted original lines as virtual lines above their hunk
    if count_a > 0 then
      local virt_lines = {}
      for idx = start_a, start_a + count_a - 1 do
        local orig_line = original_lines[idx] or ""
        virt_lines[#virt_lines + 1] = { { "- " .. orig_line, "LoomDiffDelete" } }
      end

      local target_row
      local above = true
      if count_b > 0 then
        target_row = start_0 + (start_b - 1)
      else
        target_row = start_0 + start_b
      end

      if target_row < 0 then
        target_row = 0
        above = true
      elseif target_row >= buf_line_count then
        target_row = buf_line_count - 1
        above = false
      end

      pcall(vim.api.nvim_buf_set_extmark, bufnr, M.ns, target_row, 0, {
        virt_lines = virt_lines,
        virt_lines_above = above,
        priority = 200,
      })
    end
  end
end

--- Start an inline diff review session on `bufnr`.
--- If a session is already active on `bufnr`, it is rejected and cleaned up first.
---@param bufnr integer|nil
---@param opts table { start_line, end_line, original_lines?, on_accept?, on_reject?, on_refine?, prompt? }
---@return table session
function M.start_session(bufnr, opts)
  bufnr = normalize_bufnr(bufnr)
  opts = opts or {}

  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    error("loom.diff: invalid buffer " .. tostring(bufnr))
  end

  if sessions[bufnr] then
    M.reject(bufnr)
  end

  ensure_highlights()

  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local start_line = math.max(1, math.floor(tonumber(opts.start_line) or 1))
  local end_line
  if opts.end_line ~= nil then
    end_line = math.floor(tonumber(opts.end_line) or start_line)
  else
    end_line = start_line
  end
  if end_line < start_line - 1 then
    end_line = start_line - 1
  end

  local original_lines
  if opts.original_lines ~= nil then
    original_lines = normalize_lines(opts.original_lines)
  elseif end_line >= start_line and line_count > 0 then
    local s0 = math.min(start_line - 1, line_count)
    local e0 = math.min(end_line, line_count)
    original_lines = vim.api.nvim_buf_get_lines(bufnr, s0, e0, false)
  else
    original_lines = {}
  end

  local augroup = vim.api.nvim_create_augroup("LoomDiff_" .. tostring(bufnr), { clear = true })

  local session = {
    bufnr = bufnr,
    start_line = start_line,
    end_line = end_line,
    current_end_line = end_line,
    original_lines = vim.deepcopy(original_lines),
    current_lines = vim.deepcopy(original_lines),
    state = "streaming",
    first_write = true,
    stream_handle = nil,
    saved_keymaps = {},
    keymaps_attached = false,
    on_accept = opts.on_accept,
    on_reject = opts.on_reject,
    on_refine = opts.on_refine,
    prompt = opts.prompt,
    _whole_buf_empty = false,
    _augroup = augroup,
  }

  sessions[bufnr] = session

  vim.api.nvim_create_autocmd("BufWipeout", {
    group = augroup,
    buffer = bufnr,
    once = true,
    callback = function()
      local s = sessions[bufnr]
      if s == session then
        sessions[bufnr] = nil
        cancel_stream(s)
        clear_status(bufnr)
        clear_review_bar(bufnr)
        clear_augroup(s)
      end
    end,
  })

  return session
end

--- Replace the active diff region in `bufnr` with `new_lines` and render inline diff extmarks.
---@param bufnr integer|nil
---@param new_lines string[]|string
---@return boolean updated
function M.update_lines(bufnr, new_lines)
  bufnr = normalize_bufnr(bufnr)
  local session = sessions[bufnr]
  if not session or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end

  clear_ghost(bufnr)

  local lines = normalize_lines(new_lines)
  local before_count = vim.api.nvim_buf_line_count(bufnr)
  local start_0 = math.max(0, math.min(session.start_line - 1, before_count))
  local end_0
  if session._whole_buf_empty then
    end_0 = math.min(1, before_count)
  else
    end_0 = math.max(start_0, math.min(session.current_end_line, before_count))
  end

  local deleted_whole_buf = (start_0 == 0 and end_0 >= before_count and #lines == 0)

  if not session.first_write then
    pcall(vim.api.nvim_buf_call, bufnr, function()
      pcall(vim.cmd, "undojoin")
    end)
  end

  vim.api.nvim_buf_set_lines(bufnr, start_0, end_0, false, lines)

  session.first_write = false
  session._whole_buf_empty = deleted_whole_buf
  session.current_end_line = start_0 + #lines
  session.current_lines = vim.deepcopy(lines)

  render_diff_extmarks(bufnr, start_0, session.original_lines, lines)
  return true
end

--- Transition an active session from streaming to review state, updating status badge
--- and attaching buffer-local review keymaps.
---@param bufnr integer|nil
---@return boolean ok
function M.finish_streaming(bufnr)
  bufnr = normalize_bufnr(bufnr)
  local session = sessions[bufnr]
  if not session or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end

  ensure_highlights()

  session.state = "review"
  session.stream_handle = nil

  local km = get_review_keymaps()
  local function key_label(v)
    if type(v) == "string" and v ~= "" then
      return v
    end
    return nil
  end

  local accept_key = key_label(km.accept)
  local reject_key = key_label(km.reject)
  local refine_key = key_label(km.refine)

  local chunks = {
    { "✓ Loom: ", "LoomStatus" },
  }
  local has_action = false
  local function add_action(label, hl)
    if has_action then
      chunks[#chunks + 1] = { " │ ", "Comment" }
    end
    chunks[#chunks + 1] = { label, hl }
    has_action = true
  end

  if accept_key then
    add_action("Yes [" .. accept_key .. "]", "LoomReviewAccept")
  end
  if reject_key then
    add_action("✗ No [" .. reject_key .. "]", "LoomReviewReject")
  end
  if refine_key then
    add_action("↻ Refine [" .. refine_key .. "]", "LoomReviewRefine")
  end

  local status = load_optional("loom.ui.status")
  if status then
    local line_0 = math.max(0, session.start_line - 1)
    local opts = {
      line = line_0,
      chunks = chunks,
      spinner = false,
    }
    if type(status.get) == "function" and status.get(bufnr) and type(status.update) == "function" then
      pcall(status.update, bufnr, opts)
    elseif type(status.show) == "function" then
      pcall(status.show, bufnr, line_0, opts)
    elseif type(status.update) == "function" then
      pcall(status.update, bufnr, opts)
    end
  end

  attach_review_keymaps(bufnr, session)
  return true
end

--- Accept the active diff session on `bufnr`, keeping current buffer lines and cleaning up UI/keymaps.
---@param bufnr integer|nil
---@return boolean accepted
function M.accept(bufnr)
  bufnr = normalize_bufnr(bufnr)
  local session = sessions[bufnr]
  if not session then
    return false
  end

  sessions[bufnr] = nil
  cancel_stream(session)
  clear_augroup(session)

  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_clear_namespace(bufnr, M.ns, 0, -1)
    restore_review_keymaps(bufnr, session)
  end
  clear_status(bufnr)
  clear_review_bar(bufnr)

  if type(session.on_accept) == "function" then
    session.on_accept(session)
  end
  return true
end

--- Reject the active diff session on `bufnr`, restoring exact `original_lines` and cleaning up UI/keymaps.
---@param bufnr integer|nil
---@return boolean rejected
function M.reject(bufnr)
  bufnr = normalize_bufnr(bufnr)
  local session = sessions[bufnr]
  if not session then
    return false
  end

  sessions[bufnr] = nil
  cancel_stream(session)
  clear_augroup(session)

  if vim.api.nvim_buf_is_valid(bufnr) then
    if not session.first_write then
      local line_count = vim.api.nvim_buf_line_count(bufnr)
      local start_0 = math.max(0, math.min(session.start_line - 1, line_count))
      local end_0
      if session._whole_buf_empty then
        end_0 = math.min(1, line_count)
      else
        end_0 = math.max(start_0, math.min(session.current_end_line, line_count))
      end
      pcall(vim.api.nvim_buf_set_lines, bufnr, start_0, end_0, false, session.original_lines)
    end
    vim.api.nvim_buf_clear_namespace(bufnr, M.ns, 0, -1)
    restore_review_keymaps(bufnr, session)
  end
  clear_status(bufnr)
  clear_review_bar(bufnr)

  if type(session.on_reject) == "function" then
    session.on_reject(session)
  end
  return true
end

--- Return the active diff session for `bufnr` (defaults to current buffer), or nil.
---@param bufnr integer|nil
---@return table|nil
function M.get_session(bufnr)
  bufnr = normalize_bufnr(bufnr)
  return sessions[bufnr]
end

--- Return true if `bufnr` (defaults to current buffer) has an active diff session.
---@param bufnr integer|nil
---@return boolean
function M.has_session(bufnr)
  bufnr = normalize_bufnr(bufnr)
  return sessions[bufnr] ~= nil
end

--- Associate a streaming request handle with the active diff session on `bufnr`.
---@param bufnr integer|nil
---@param handle table|function|nil
---@return boolean
function M.set_stream(bufnr, handle)
  bufnr = normalize_bufnr(bufnr)
  local session = sessions[bufnr]
  if not session then
    return false
  end
  session.stream_handle = handle
  return true
end

--- Reject and clean up all active diff sessions across all buffers.
function M.clear_all()
  local bufs = {}
  for bufnr in pairs(sessions) do
    bufs[#bufs + 1] = bufnr
  end
  for _, bufnr in ipairs(bufs) do
    M.reject(bufnr)
  end
  local review_bar = load_optional("loom.ui.review_bar")
  if review_bar and type(review_bar.close_all) == "function" then
    pcall(review_bar.close_all)
  end
end

return M
