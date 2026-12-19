local M = {}

M.ns = vim.api.nvim_create_namespace("loom_picker")

local DEFAULT_TITLE = "Loom Picker"
local DEFAULT_FOOTER = "j/k move · / filter · <CR> select · q/<Esc> cancel"
local ACTIVE_PREFIX = "● "
local INACTIVE_PREFIX = "  "
local BADGE_SEP = "  "
local DEFAULT_ACTIVE_BADGE = "[active]"
local EMPTY_PLACEHOLDER = "  (no matching items)"

---@type LoomPickerHandle|nil
local active_handle = nil

local function clamp(val, min_val, max_val)
  if max_val < min_val then
    return min_val
  end
  if val < min_val then
    return min_val
  end
  if val > max_val then
    return max_val
  end
  return val
end

local function ensure_highlights()
  vim.api.nvim_set_hl(0, "LoomPromptBorder", { link = "FloatBorder", default = true })
  vim.api.nvim_set_hl(0, "LoomPromptTitle", { link = "Title", default = true })
  vim.api.nvim_set_hl(0, "LoomActiveModel", { link = "DiagnosticOk", default = true })
  vim.api.nvim_set_hl(0, "LoomActiveBadge", { link = "DiagnosticOk", default = true })
  vim.api.nvim_set_hl(0, "LoomPickerFilter", { link = "Search", default = true })
end

local function pad_label(text)
  if type(text) ~= "string" or text == "" then
    return nil
  end
  local out = text
  if out:sub(1, 1) ~= " " then
    out = " " .. out
  end
  if out:sub(-1) ~= " " then
    out = out .. " "
  end
  return out
end

local function display_width(text)
  if type(text) ~= "string" or text == "" then
    return 0
  end
  local ok, w = pcall(vim.fn.strdisplaywidth, text)
  if ok and type(w) == "number" then
    return w
  end
  return #text
end

---@class LoomPickerItem
---@field id string
---@field label string
---@field active boolean
---@field badge? string

---@class LoomPickerOpts
---@field title? string
---@field active_id? string
---@field width? integer
---@field max_height? integer
---@field footer? string|boolean
---@field on_cancel? fun()
---@field input_fn? fun(prompt: string, default: string): string|nil

---@class LoomPickerHandle
---@field buf integer
---@field win integer
---@field close fun(): boolean
---@field select fun(): boolean
---@field filter fun(query: string|nil): LoomPickerItem[]
---@field get_items fun(): LoomPickerItem[]
---@field get_selected fun(): LoomPickerItem|nil

--- Return the currently active open picker handle, if any.
---@return LoomPickerHandle|nil
function M.get_active()
  if active_handle and vim.api.nvim_win_is_valid(active_handle.win) then
    return active_handle
  end
  active_handle = nil
  return nil
end

local function normalize_items(raw_items, active_id)
  local out = {}
  if type(raw_items) ~= "table" then
    return out
  end
  for _, entry in ipairs(raw_items) do
    if type(entry) == "string" then
      local is_active = active_id ~= nil and entry == active_id
      out[#out + 1] = {
        id = entry,
        label = entry,
        active = is_active,
        badge = is_active and DEFAULT_ACTIVE_BADGE or nil,
      }
    elseif type(entry) == "table" then
      local id = entry.id ~= nil and tostring(entry.id) or tostring(entry.label or "")
      local label = entry.label ~= nil and tostring(entry.label) or id
      local is_active = (entry.active == true)
        or (entry.active ~= false and active_id ~= nil and id == active_id)
      local badge = entry.badge
      if badge == nil and is_active then
        badge = DEFAULT_ACTIVE_BADGE
      end
      local copy = vim.deepcopy(entry)
      copy.id = id
      copy.label = label
      copy.active = is_active
      copy.badge = badge
      out[#out + 1] = copy
    end
  end
  return out
end

local function format_item_line(item)
  local prefix = item.active and ACTIVE_PREFIX or INACTIVE_PREFIX
  local label = item.label or item.id or ""
  local label_start = #prefix
  local label_end = label_start + #label
  local line = prefix .. label
  local badge_start = nil
  local badge_end = nil
  if type(item.badge) == "string" and item.badge ~= "" then
    line = line .. BADGE_SEP .. item.badge
    badge_start = label_end + #BADGE_SEP
    badge_end = #line
  end
  return line, label_start, label_end, badge_start, badge_end
end

local function find_active_index(items, active_id)
  if active_id ~= nil then
    for i, item in ipairs(items) do
      if item.id == active_id then
        return i
      end
    end
  end
  for i, item in ipairs(items) do
    if item.active then
      return i
    end
  end
  return nil
end

local function compute_footer(opts, query, shown_count, total_count)
  if opts.footer == false then
    return nil
  end
  if type(query) == "string" and query ~= "" then
    return string.format("filter: %s (%d/%d) · <BS>/c clear", query, shown_count, total_count)
  end
  if type(opts.footer) == "string" then
    return opts.footer
  end
  return DEFAULT_FOOTER
end

local function build_win_config(opts, items, footer_text)
  local editor_cols = math.max(1, vim.o.columns)
  local cmdheight = vim.o.cmdheight or 1
  local editor_lines = math.max(1, vim.o.lines - cmdheight)

  local border = "rounded"
  local border_w = editor_cols >= 4 and 2 or 0
  local border_h = editor_lines >= 4 and 2 or 0
  if border_w == 0 or border_h == 0 then
    border = "none"
  end

  local max_win_w = math.max(1, editor_cols - border_w)
  local max_win_h = math.max(1, editor_lines - border_h)

  local title_text = opts.title ~= nil and opts.title or DEFAULT_TITLE
  local content_w = math.max(
    display_width(title_text) + 4,
    display_width(footer_text or "") + 2,
    display_width(EMPTY_PLACEHOLDER) + 2
  )
  for _, item in ipairs(items) do
    local line = format_item_line(item)
    local w = display_width(line) + 2
    if w > content_w then
      content_w = w
    end
  end

  local desired_w = opts.width and math.floor(opts.width)
    or math.min(math.max(44, content_w), math.max(24, editor_cols - 6))
  local width = clamp(desired_w, 1, max_win_w)

  local default_max_h = math.min(20, math.max(1, editor_lines - 6))
  local max_h = opts.max_height and math.floor(opts.max_height) or default_max_h
  max_h = clamp(max_h, 1, max_win_h)
  local height = clamp(math.max(1, #items), 1, max_h)

  local total_w = width + border_w
  local total_h = height + border_h
  local row = math.max(0, math.floor((editor_lines - total_h) / 2))
  local col = math.max(0, math.floor((editor_cols - total_w) / 2))

  local cfg = {
    relative = "editor",
    row = row,
    col = col,
    width = width,
    height = height,
    style = "minimal",
    border = border,
    zindex = 55,
  }

  if border ~= "none" then
    local padded_title = pad_label(title_text)
    if padded_title then
      cfg.title = padded_title
      cfg.title_pos = "left"
    end

    if vim.fn.has("nvim-0.10") == 1 and footer_text ~= nil then
      local padded_footer = pad_label(footer_text)
      if padded_footer then
        cfg.footer = padded_footer
        cfg.footer_pos = "right"
      end
    end
  end

  return cfg
end

--- Open a centered floating picker with active item highlighting and live filtering.
---@param items (string|table)[]
---@param opts LoomPickerOpts|nil
---@param on_choice fun(id: string, item: LoomPickerItem)|nil
---@return LoomPickerHandle
function M.open(items, opts, on_choice)
  opts = opts or {}
  ensure_highlights()

  local prev_win = vim.api.nvim_get_current_win()
  local all_items = normalize_items(items, opts.active_id)
  local visible_items = {}
  for i, item in ipairs(all_items) do
    visible_items[i] = item
  end
  local current_query = ""

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "loom-picker"
  vim.bo[buf].modifiable = false
  vim.bo[buf].undofile = false

  local initial_footer = compute_footer(opts, current_query, #visible_items, #all_items)
  local win_cfg = build_win_config(opts, all_items, initial_footer)
  local has_footer = win_cfg.footer ~= nil

  local ok_open, win = pcall(vim.api.nvim_open_win, buf, true, win_cfg)
  if not ok_open then
    win_cfg.footer = nil
    win_cfg.footer_pos = nil
    has_footer = false
    ok_open, win = pcall(vim.api.nvim_open_win, buf, true, win_cfg)
    if not ok_open then
      if vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
      error("loom.ui.picker: failed to open floating window: " .. tostring(win))
    end
  end

  vim.wo[win].wrap = false
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].foldcolumn = "0"
  vim.wo[win].cursorline = true
  vim.wo[win].spell = false
  pcall(function()
    vim.wo[win].winhighlight = "FloatBorder:LoomPromptBorder,FloatTitle:LoomPromptTitle"
  end)

  local settled = false
  local closed = false
  local augroup = vim.api.nvim_create_augroup("LoomPicker_" .. tostring(buf), { clear = true })

  local function update_footer()
    if not has_footer or not vim.api.nvim_win_is_valid(win) then
      return
    end
    local footer_text = compute_footer(opts, current_query, #visible_items, #all_items)
    local padded = pad_label(footer_text)
    if padded then
      pcall(vim.api.nvim_win_set_config, win, {
        footer = padded,
        footer_pos = "right",
      })
    end
  end

  local function focus_row(target_row)
    if not vim.api.nvim_win_is_valid(win) then
      return
    end
    local line_count = math.max(1, #visible_items)
    local row = clamp(target_row or 1, 1, line_count)
    pcall(vim.api.nvim_win_set_cursor, win, { row, 0 })
    pcall(vim.api.nvim_win_call, win, function()
      pcall(vim.cmd, "normal! zz")
    end)
  end

  local function render(target_row)
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end

    local lines = {}
    local meta = {}

    if #visible_items == 0 then
      lines[1] = EMPTY_PLACEHOLDER
    else
      for i, item in ipairs(visible_items) do
        local line, label_start, label_end, badge_start, badge_end = format_item_line(item)
        lines[i] = line
        meta[i] = {
          item = item,
          line = line,
          label_start = label_start,
          label_end = label_end,
          badge_start = badge_start,
          badge_end = badge_end,
        }
      end
    end

    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false

    vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)

    if #visible_items == 0 then
      vim.api.nvim_buf_set_extmark(buf, M.ns, 0, 0, {
        end_row = 0,
        end_col = #lines[1],
        hl_group = "Comment",
        priority = 100,
      })
    else
      local needle = current_query ~= "" and current_query:lower() or nil
      for i, m in ipairs(meta) do
        local row0 = i - 1
        if m.item.active then
          vim.api.nvim_buf_set_extmark(buf, M.ns, row0, 0, {
            end_row = row0,
            end_col = #m.line,
            hl_group = "LoomActiveModel",
            priority = 100,
          })
          if m.badge_start and m.badge_end then
            vim.api.nvim_buf_set_extmark(buf, M.ns, row0, m.badge_start, {
              end_row = row0,
              end_col = m.badge_end,
              hl_group = "LoomActiveBadge",
              priority = 110,
            })
          end
        elseif m.badge_start and m.badge_end then
          vim.api.nvim_buf_set_extmark(buf, M.ns, row0, m.badge_start, {
            end_row = row0,
            end_col = m.badge_end,
            hl_group = "Comment",
            priority = 100,
          })
        end

        if needle then
          local lower_label = (m.item.label or ""):lower()
          local s, e = lower_label:find(needle, 1, true)
          if s and e then
            vim.api.nvim_buf_set_extmark(buf, M.ns, row0, m.label_start + s - 1, {
              end_row = row0,
              end_col = m.label_start + e,
              hl_group = "LoomPickerFilter",
              priority = 150,
            })
          end
        end
      end
    end

    focus_row(target_row)
    update_footer()
  end

  local handle = {
    buf = buf,
    win = win,
  }

  local function teardown()
    if closed then
      return
    end
    closed = true

    if active_handle == handle then
      active_handle = nil
    end

    pcall(vim.api.nvim_del_augroup_by_id, augroup)

    local was_in_picker = vim.api.nvim_get_current_win() == win
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end

    if was_in_picker and prev_win and vim.api.nvim_win_is_valid(prev_win) then
      pcall(vim.api.nvim_set_current_win, prev_win)
    end
  end

  --- Return a copy of the currently visible (filtered) items.
  ---@return LoomPickerItem[]
  function handle.get_items()
    return vim.deepcopy(visible_items)
  end

  --- Return the item currently under the cursor, or nil if none.
  ---@return LoomPickerItem|nil
  function handle.get_selected()
    if closed or #visible_items == 0 then
      return nil
    end
    local row = 1
    if vim.api.nvim_win_is_valid(win) then
      local ok_cur, cursor = pcall(vim.api.nvim_win_get_cursor, win)
      if ok_cur and type(cursor) == "table" and type(cursor[1]) == "number" then
        row = cursor[1]
      end
    end
    local item = visible_items[row]
    return item and vim.deepcopy(item) or nil
  end

  --- Filter visible items case-insensitively by substring match; pass "" or nil to clear.
  ---@param query string|nil
  ---@return LoomPickerItem[]
  function handle.filter(query)
    if settled or closed then
      return {}
    end
    current_query = type(query) == "string" and query or ""
    local needle = current_query:lower()

    visible_items = {}
    if needle == "" then
      for i, item in ipairs(all_items) do
        visible_items[i] = item
      end
      local active_idx = find_active_index(visible_items, opts.active_id)
      render(active_idx or 1)
    else
      for _, item in ipairs(all_items) do
        local label_match = (item.label or ""):lower():find(needle, 1, true) ~= nil
        local id_match = (item.id or ""):lower():find(needle, 1, true) ~= nil
        if label_match or id_match then
          visible_items[#visible_items + 1] = item
        end
      end
      render(1)
    end

    return handle.get_items()
  end

  --- Select the current item, close the picker, restore focus, and call on_choice.
  ---@return boolean selected
  function handle.select()
    if settled or closed then
      return false
    end
    local selected = handle.get_selected()
    if not selected then
      return false
    end

    settled = true
    teardown()

    if type(on_choice) == "function" then
      on_choice(selected.id, selected)
    end
    return true
  end

  --- Close and cancel the picker, restoring focus and firing on_cancel once if not settled.
  ---@return boolean closed_now
  function handle.close()
    if settled then
      teardown()
      return false
    end
    settled = true
    teardown()

    if type(opts.on_cancel) == "function" then
      opts.on_cancel()
    end
    return true
  end

  local function prompt_filter()
    if settled or closed then
      return
    end
    local input_fn = type(opts.input_fn) == "function" and opts.input_fn
      or function(prompt_text, default_text)
        local cancel_sentinel = "\0"
        local ok, res = pcall(vim.fn.input, {
          prompt = prompt_text,
          default = default_text,
          cancelreturn = cancel_sentinel,
        })
        if not ok or res == cancel_sentinel then
          return nil
        end
        return res
      end

    local res = input_fn("Filter: ", current_query)
    if res ~= nil and not settled and not closed then
      handle.filter(res)
    end
  end

  local kopts = { buffer = buf, silent = true, nowait = true }

  vim.keymap.set("n", "<CR>", function()
    handle.select()
  end, vim.tbl_extend("force", kopts, { desc = "Loom picker select" }))

  vim.keymap.set("n", "q", function()
    handle.close()
  end, vim.tbl_extend("force", kopts, { desc = "Loom picker close" }))

  vim.keymap.set("n", "<C-c>", function()
    handle.close()
  end, vim.tbl_extend("force", kopts, { desc = "Loom picker cancel" }))

  vim.keymap.set("n", "<Esc>", function()
    if current_query ~= "" then
      handle.filter("")
    else
      handle.close()
    end
  end, vim.tbl_extend("force", kopts, { desc = "Loom picker clear filter or close" }))

  vim.keymap.set("n", "/", prompt_filter, vim.tbl_extend("force", kopts, { desc = "Loom picker filter" }))
  vim.keymap.set("n", "f", prompt_filter, vim.tbl_extend("force", kopts, { desc = "Loom picker filter" }))

  vim.keymap.set("n", "c", function()
    handle.filter("")
  end, vim.tbl_extend("force", kopts, { desc = "Loom picker clear filter" }))

  vim.keymap.set("n", "<BS>", function()
    handle.filter("")
  end, vim.tbl_extend("force", kopts, { desc = "Loom picker clear filter" }))

  vim.api.nvim_create_autocmd("WinClosed", {
    group = augroup,
    pattern = tostring(win),
    once = true,
    callback = function()
      handle.close()
    end,
  })

  vim.api.nvim_create_autocmd("BufWipeout", {
    group = augroup,
    buffer = buf,
    once = true,
    callback = function()
      if active_handle == handle then
        active_handle = nil
      end
      local should_cancel = not settled
      settled = true
      closed = true
      pcall(vim.api.nvim_del_augroup_by_id, augroup)

      vim.schedule(function()
        local was_in_picker = vim.api.nvim_get_current_win() == win
        if vim.api.nvim_win_is_valid(win) then
          pcall(vim.api.nvim_win_close, win, true)
        end
        if was_in_picker and prev_win and vim.api.nvim_win_is_valid(prev_win) then
          pcall(vim.api.nvim_set_current_win, prev_win)
        end
      end)

      if should_cancel and type(opts.on_cancel) == "function" then
        opts.on_cancel()
      end
    end,
  })

  active_handle = handle

  local initial_row = find_active_index(visible_items, opts.active_id) or 1
  render(initial_row)

  return handle
end

return M
