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

local function is_inserting()
  return vim.api.nvim_get_mode().mode:match("^[iR]") ~= nil
end

--- Record that the session owns rows `[first, last)`, together with the lines around them, which
--- help to recognise the place again after a rewrite.
---@param adopted boolean|nil the rows were not written by us but taken over from an undo or redo
local function set_region(bufnr, session, first, last, adopted)
  local function line(row)
    return row >= 0 and vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or nil
  end
  local previous = session._region
  session._region = {
    first = first,
    last = last,
    above = line(first - 1),
    below = line(last),
    first_line = last > first and line(first) or nil,
    last_line = last > first and line(last - 1) or nil,
    -- The first line as it was before the text being typed in insert mode.
    insert_line = is_inserting() and previous and previous.insert_line or line(first),
    adopted = adopted,
  }
end

--- Find `block` at the start or end of `lines`.
---@return integer|nil offset 0-based
local function find_at_edge(lines, block)
  if #block == 0 or #block > #lines then
    return nil
  end
  if vim.deep_equal(vim.list_slice(lines, 1, #block), block) then
    return 0
  end
  if vim.deep_equal(vim.list_slice(lines, #lines - #block + 1), block) then
    return #lines - #block
  end
  return nil
end

--- Find where `block` went after a rewrite. Common lines such as `end` occur many times, so both
--- neighbouring lines have to confirm the match, or one of them plus the expected row.
---@return integer|nil row nil when there is no single convincing match
local function search_block(lines, block, region, expected_row, lo, hi)
  local best, best_score, tied = nil, 0, false
  for row = math.max(0, lo), math.min(#lines, hi) - #block do
    local matches = true
    for i = 1, #block do
      if lines[row + i] ~= block[i] then
        matches = false
        break
      end
    end
    if matches then
      local score = (lines[row] == region.above and 2 or 0)
        + (lines[row + #block + 1] == region.below and 2 or 0)
        + (row == expected_row and 1 or 0)
      if score > best_score then
        best, best_score, tied = row, score, false
      elseif score == best_score then
        tied = true
      end
    end
  end
  if tied or best_score < (#block == 0 and 4 or 3) then
    return nil
  end
  return best
end

---@return integer|nil first
---@return integer|nil last
local function search_region(bufnr, session, expected_row, lo, hi)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  for _, block in ipairs({ session.current_lines, session.original_lines }) do
    local row = search_block(lines, block, session._region, expected_row, lo, hi)
    if row then
      return row, row + #block
    end
  end
  return nil
end

local function squash(line)
  return line and (line:gsub("%s+", ""))
end

--- Were the `added` lines a rewrite of the old rows `[old_first, old_last)`? Two undos in a row
--- look the same, but then the inserted lines can be the user's.
local function is_filter_output(bufnr, session, region, old_first, old_last, added)
  if old_first < region.first or old_last > region.last then
    return true -- covers text around the region too, so its lines are searched for anyway
  end
  local removed = old_last - old_first
  local result = vim.api.nvim_buf_get_lines(bufnr, region.first, region.last + added - removed, false)
  for _, block in ipairs({ session.current_lines, session.original_lines }) do
    if #block > 0 and vim.deep_equal(vim.tbl_map(squash, result), vim.tbl_map(squash, block)) then
      return true
    end
  end
  return false
end

--- After a rewrite that kept the number of lines: are our lines still in the same rows (perhaps
--- reformatted), or were they moved elsewhere, as `:sort` does?
local function region_stayed(bufnr, session, first, new_last)
  local region = session._region
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  if region.first == region.last then
    return squash(lines[region.first]) == squash(region.above) or squash(lines[region.last + 1]) == squash(region.below)
  end

  local here, elsewhere = {}, {}
  for i, line in ipairs(lines) do
    if i > region.first and i <= region.last then
      here[squash(line)] = true
    elseif i > first and i <= new_last then
      elsewhere[line] = true
    end
  end
  ---@return "here"|"moved"|"gone"
  local function whereabouts(block)
    local result = "gone"
    for _, line in ipairs(block) do
      local squashed = squash(line)
      if squashed ~= "" then
        if here[squashed] then
          result = "here"
        elseif elsewhere[line] then
          return "moved"
        end
      end
    end
    return result
  end
  local current, original = whereabouts(session.current_lines), whereabouts(session.original_lines)
  return current == "here" or original == "here" or (current == "gone" and original == "gone")
end

--- Identifies a version of the proposal. Streaming produces one per token, so don't keep the text.
local function version_key(lines)
  -- Text with NUL bytes would reach Vimscript as a Blob, which older versions of sha256() reject.
  local text = table.concat(lines, "\n"):gsub("%z", "\1")
  return #lines .. ":" .. vim.fn.sha256(text)
end

--- Did an undo or redo bring rows `[start_0, end_0)` back to a text this session knows? One undo
--- steps back through every streamed version. Pressing <CR> can produce the same text, but only in
--- insert mode, where the new rows are the user's.
local function is_restored_version(bufnr, session, start_0, end_0)
  if is_inserting() then
    return false
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, start_0, end_0, false)
  return session._versions[version_key(lines)] == true
end

--- Is `line` our first line, pushed down by <CR>? The user may have typed text before it first.
local function is_first_line(region, line)
  if line == region.first_line then
    return true
  end
  return is_inserting() and region.insert_line ~= nil and vim.trim(line) == vim.trim(region.insert_line)
end

--- Keep `session._region` in step with a buffer change that replaced rows `[first, last)` with
--- `[first, new_last)`. Runs inside `on_lines`, so it must not change the buffer.
local function track_change(bufnr, session, first, last, new_last)
  -- Neovim shows an emptied buffer as one blank line, which belongs to nobody.
  local was_emptied = session._emptied
  session._emptied = session._line_count + new_last - last <= 0
  session._line_count = vim.api.nvim_buf_line_count(bufnr)
  if #session.current_lines == 0 and first == 0 and last > 1 and new_last == 1 and session._line_count == 1 then
    -- Redoing a proposal that emptied the buffer reports the blank line as if it were text.
    session._emptied = vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1] == ""
    new_last = session._emptied and 0 or 1
  end
  local previous = session._previous_change
  session._previous_change = nil
  if session._writing then
    return
  end
  if was_emptied and first == 0 and last == 1 then
    last = 0
  end

  -- Some commands replace text in two steps. Judge both together, from the region before the first.
  if previous and new_last == first and first < last then
    if first == previous.new_last - 1 and last == previous.new_last and first == session._line_count then
      -- An LSP edit at the end of the buffer first adds one blank line too many.
      session._region = previous.region
      first, last, new_last = previous.first, previous.last, first
    elseif previous.is_recent and previous.first == previous.last then
      local added = previous.new_last - previous.first
      if last == previous.first and is_filter_output(bufnr, session, previous.region, first, previous.first, added) then
        -- A filter (`:%!fmt`, `gg=G` with 'equalprg') adds its output below the old text, then
        -- deletes the old text.
        session._region = previous.region
        new_last = first + added
      elseif first == previous.new_last then
        -- Undoing a filter inserts the old text above, then deletes the rows directly below it.
        local p0, rows, reg = previous.first, last - first, previous.region
        if
          not reg.lost
          and p0 < reg.last
          and p0 + rows > reg.first
          and is_filter_output(bufnr, session, reg, p0, p0 + rows, added)
        then
          session._region = reg
          first, last, new_last = p0, p0 + rows, p0 + added
        end
      end
    end
  end
  local change = { first = first, last = last, new_last = new_last, region = session._region, is_recent = true }
  session._previous_change = change
  if first == last then
    vim.schedule(function()
      change.is_recent = false
    end)
  end

  local region = session._region
  local start_0, end_0, delta = region.first, region.last, new_last - last
  if region.lost then
    if last <= region.lo and first < region.lo then
      region.first = region.first + delta
      region.lo, region.hi = region.lo + delta, region.hi + delta
    elseif first < region.hi or (first == region.hi and first == last) then
      region.lo, region.hi = math.min(region.lo, first), math.max(region.hi, last) + delta
    end
    return
  end

  if first == last and first == start_0 and start_0 == end_0 then
    -- Text appeared where our region is empty: an undo or redo, or something the user typed.
    local added = vim.api.nvim_buf_get_lines(bufnr, first, new_last, false)
    if vim.deep_equal(added, session.original_lines) or vim.deep_equal(added, session.current_lines) then
      set_region(bufnr, session, first, new_last, not vim.deep_equal(added, session.current_lines))
      return
    end
  end

  if last <= start_0 then
    start_0, end_0 = start_0 + delta, end_0 + delta
  elseif first >= end_0 then
    -- Below the region: only the neighbouring line may have changed.
  elseif
    delta > 0
    and first == end_0 - 1
    and last == end_0
    and region.last_line
    and vim.api.nvim_buf_get_lines(bufnr, first, first + 1, false)[1] == region.last_line
    and not is_restored_version(bufnr, session, start_0, end_0 + delta)
  then
    -- <CR> at the end of our last line: the new rows are the user's.
  elseif
    delta > 0
    and first == start_0
    and last == start_0 + 1
    and region.first_line
    and is_first_line(region, vim.api.nvim_buf_get_lines(bufnr, new_last - 1, new_last, false)[1])
    and not is_restored_version(bufnr, session, start_0, end_0 + delta)
  then
    -- <CR> at the start of our first line: the new rows are the user's.
    start_0, end_0 = start_0 + delta, end_0 + delta
  elseif first >= start_0 and last <= end_0 then
    end_0 = end_0 + delta
  elseif
    first < start_0
    and last == start_0 + 1
    and new_last > first
    and vim.api.nvim_buf_get_lines(bufnr, new_last - 1, new_last, false)[1] == region.first_line
  then
    -- LSP edits that end at the start of our first line also report that line as changed.
    start_0, end_0 = start_0 + delta, end_0 + delta
  elseif new_last == first and (first > start_0 or last < end_0) then
    -- The user deleted lines across one edge of the region.
    if first < start_0 then
      start_0, end_0 = first, first + end_0 - last
    else
      end_0 = first
    end
  elseif delta ~= 0 or not region_stayed(bufnr, session, first, new_last) then
    local expected_row = start_0
    if first < start_0 and last <= end_0 then
      expected_row = end_0 + delta - #session.current_lines
    end
    local lo, hi = math.min(first, region.first), math.max(new_last, region.last + delta)
    start_0, end_0 = search_region(bufnr, session, expected_row, lo, hi)
    if not start_0 then
      session._region = vim.tbl_extend("force", region, { lost = true, lo = lo, hi = hi })
      return
    end
  end
  set_region(bufnr, session, start_0, end_0, region.adopted and end_0 > start_0)
end

--- Narrow the tracked rows down to the text a write should replace.
---@return integer|nil start_0 nil when the region can no longer be told apart from other text
---@return integer|nil end_0
local function locate_region(bufnr, session)
  local region = session._region
  if region.lost then
    -- An undo may have brought the lines back.
    return search_region(bufnr, session, region.first, region.lo, region.hi)
  end
  local start_0, end_0 = region.first, region.last
  local lines = vim.api.nvim_buf_get_lines(bufnr, start_0, end_0, false)
  if vim.deep_equal(lines, session.original_lines) then
    return start_0, end_0
  end
  -- Lines typed with <CR> at the edge of the proposal are the user's, not ours.
  for _, block in ipairs({ session.current_lines, session.original_lines }) do
    local offset = find_at_edge(lines, block)
    if offset then
      return start_0 + offset, start_0 + offset + #block
    end
  end
  if region.adopted then
    -- It only looked like an undo; the user has been typing here.
    return start_0, start_0
  end
  return start_0, end_0
end

--- Refresh the session's line fields from where its region is now.
---@return integer|nil start_0 nil when the region is lost; the caller must then leave the text alone
---@return integer|nil end_0
local function sync_region(bufnr, session)
  local start_0, end_0 = locate_region(bufnr, session)
  if not start_0 then
    return nil
  end
  set_region(bufnr, session, start_0, end_0, session._region.adopted and end_0 > start_0)
  session.end_line = session.end_line + (start_0 + 1 - session.start_line)
  session.start_line = start_0 + 1
  session.current_end_line = end_0
  return start_0, end_0
end

--- Replace the session's rows `[start_0, end_0)` with `lines`.
local function write_region(bufnr, session, start_0, end_0, lines)
  if session._emptied then
    end_0 = math.max(end_0, 1) -- replace the placeholder line too
  end
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  session._versions[version_key(lines)] = true
  session._region.insert_line = nil
  session._writing = true
  local ok, err = pcall(vim.api.nvim_buf_set_lines, bufnr, start_0, end_0, false, lines)
  session._writing = false
  if ok then
    set_region(bufnr, session, start_0, start_0 + #lines)
  elseif
    vim.api.nvim_buf_get_changedtick(bufnr) ~= tick
    and vim.deep_equal(vim.api.nvim_buf_get_lines(bufnr, start_0, start_0 + #lines, false), lines)
    and lines ~= session.original_lines
  then
    -- Another plugin's on_lines callback may throw after the lines are already in the buffer.
    set_region(bufnr, session, start_0, start_0 + #lines)
    session.current_lines = vim.deepcopy(lines)
    session.first_write = false
    session._last_tick = vim.api.nvim_buf_get_changedtick(bufnr)
  end
  return ok, err
end

local function warn_region_lost(bufnr)
  local name = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":~:.")
  vim.notify(
    string.format(
      "loom: %s was rewritten during the review, so the proposed lines can't be located. The text was left as it is; undo to go back.",
      name ~= "" and name or "the buffer"
    ),
    vim.log.levels.WARN
  )
end

--- Remember whether anything but this session changed the buffer since its last write.
local function note_outside_edits(bufnr, session)
  if vim.api.nvim_buf_get_changedtick(bufnr) ~= session._last_tick then
    session.outside_edits = true
  end
end

--- Run the session callback, then the `on_resolved` listeners (even if the callback failed).
local function notify_resolved(session, accepted, callback)
  local ok, err = true, nil
  if type(callback) == "function" then
    ok, err = pcall(callback, session)
  end
  local listeners = session._listeners
  session._listeners = {}
  for _, fn in ipairs(listeners) do
    pcall(fn, accepted, session)
  end
  if not ok then
    error(err, 0)
  end
end

--- End a session whose buffer text went away (wiped, unloaded or reloaded) without touching text.
local function drop_session(session)
  local bufnr = session.bufnr
  if sessions[bufnr] ~= session then
    return
  end
  sessions[bufnr] = nil
  cancel_stream(session)
  clear_augroup(session)
  if vim.api.nvim_buf_is_valid(bufnr) then
    pcall(vim.api.nvim_buf_clear_namespace, bufnr, M.ns, 0, -1)
    restore_review_keymaps(bufnr, session)
  end
  clear_status(bufnr)
  clear_review_bar(bufnr)
  notify_resolved(session, false)
end

local watched = {}

--- Follow every change to the buffer, and end the active session when the buffer is reloaded or
--- unloaded. (BufReadPost would also fire for a plain `:doautocmd`.)
local function watch_buffer(bufnr)
  if watched[bufnr] then
    return
  end
  local function drop()
    if sessions[bufnr] then
      drop_session(sessions[bufnr])
    end
  end
  watched[bufnr] = vim.api.nvim_buf_attach(bufnr, false, {
    on_lines = function(_, _, _, first, last, new_last)
      if sessions[bufnr] then
        track_change(bufnr, sessions[bufnr], first, last, new_last)
      end
    end,
    on_reload = drop,
    on_detach = function()
      watched[bufnr] = nil
      drop()
    end,
  }) or nil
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
    was_modified = vim.bo[bufnr].modified,
    outside_edits = false,
    _last_tick = vim.api.nvim_buf_get_changedtick(bufnr),
    _listeners = {},
    _line_count = line_count,
    _emptied = false,
    _versions = { [version_key(original_lines)] = true },
    _augroup = augroup,
  }

  local start_0 = math.min(start_line - 1, line_count)
  set_region(bufnr, session, start_0, math.max(start_0, math.min(end_line, line_count)))
  sessions[bufnr] = session

  vim.api.nvim_create_autocmd("BufWipeout", {
    group = augroup,
    buffer = bufnr,
    callback = function()
      drop_session(session)
    end,
  })
  vim.api.nvim_create_autocmd("InsertEnter", {
    group = augroup,
    buffer = bufnr,
    callback = function()
      local region = session._region
      region.insert_line = vim.api.nvim_buf_get_lines(bufnr, region.first, region.first + 1, false)[1]
    end,
  })
  watch_buffer(bufnr)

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
  local start_0, end_0 = sync_region(bufnr, session)
  if not start_0 then
    drop_session(session)
    warn_region_lost(bufnr)
    return false
  end
  note_outside_edits(bufnr, session)

  if not session.first_write then
    pcall(vim.api.nvim_buf_call, bufnr, function()
      pcall(vim.cmd, "undojoin")
    end)
  end

  local written, write_err = write_region(bufnr, session, start_0, end_0, lines)
  if not written then
    error(write_err, 0)
  end

  session.first_write = false
  session._last_tick = vim.api.nvim_buf_get_changedtick(bufnr)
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

  sync_region(bufnr, session)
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
    sync_region(bufnr, session)
    note_outside_edits(bufnr, session)
    vim.api.nvim_buf_clear_namespace(bufnr, M.ns, 0, -1)
    restore_review_keymaps(bufnr, session)
  end
  clear_status(bufnr)
  clear_review_bar(bufnr)

  notify_resolved(session, true, session.on_accept)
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
    local start_0, end_0 = sync_region(bufnr, session)
    note_outside_edits(bufnr, session)
    if not start_0 then
      session.region_lost = true
      warn_region_lost(bufnr)
    elseif not session.first_write then
      local restored = write_region(bufnr, session, start_0, end_0, session.original_lines)
      if restored and not session.was_modified and not session.outside_edits then
        -- The text matches the file on disk again.
        vim.bo[bufnr].modified = false
      end
    end
    vim.api.nvim_buf_clear_namespace(bufnr, M.ns, 0, -1)
    restore_review_keymaps(bufnr, session)
  end
  clear_status(bufnr)
  clear_review_bar(bufnr)

  notify_resolved(session, false, session.on_reject)
  return true
end

--- Return the active diff session for `bufnr` (defaults to current buffer), or nil.
---@param bufnr integer|nil
---@return table|nil
function M.get_session(bufnr)
  bufnr = normalize_bufnr(bufnr)
  local session = sessions[bufnr]
  if session and vim.api.nvim_buf_is_loaded(bufnr) then
    sync_region(bufnr, session)
  end
  return session
end

--- Call `fn(accepted, session)` once the active session on `bufnr` is accepted, rejected or dropped.
---@param bufnr integer|nil
---@param fn fun(accepted: boolean, session: table)
---@return fun()|nil unsubscribe nil when there is no active session
function M.on_resolved(bufnr, fn)
  local session = sessions[normalize_bufnr(bufnr)]
  if not session then
    return nil
  end
  table.insert(session._listeners, fn)
  return function()
    for i, listener in ipairs(session._listeners) do
      if listener == fn then
        table.remove(session._listeners, i)
        return
      end
    end
  end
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
