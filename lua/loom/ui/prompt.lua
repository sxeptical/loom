local M = {}

local DEFAULT_TITLE = "Loom"
local DEFAULT_FOOTER = "<CR> submit · <S-CR>/<C-j> newline · <Esc> cancel"
local MAX_HISTORY = 100

---@type string[]
local history = {}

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

local function push_history(text)
  if type(text) ~= "string" or text == "" then
    return
  end
  if history[#history] == text then
    return
  end
  table.insert(history, text)
  while #history > MAX_HISTORY do
    table.remove(history, 1)
  end
end

--- Return a copy of submitted prompt history (oldest to newest).
---@return string[]
function M.get_history()
  return vim.deepcopy(history)
end

--- Clear module-level prompt history (primarily for tests).
function M._clear_history()
  history = {}
end

local function build_win_config(opts, default_lines, anchor_win)
  local editor_cols = math.max(1, vim.o.columns)
  local cmdheight = vim.o.cmdheight or 1
  local editor_lines = math.max(1, vim.o.lines - cmdheight)

  local border = "rounded"
  local border_w = editor_cols >= 4 and 2 or 0
  local border_h = editor_lines >= 4 and 2 or 0
  if border_w == 0 or border_h == 0 then
    border = "none"
  end

  local max_width = math.max(1, editor_cols - border_w)
  local max_height = math.max(1, editor_lines - border_h)

  local default_w = math.min(64, math.max(24, editor_cols - 6))
  local width = opts.width and math.floor(opts.width) or default_w
  width = clamp(width, 1, max_width)

  local default_h = math.max(3, math.min(10, #default_lines))
  local height = opts.height and math.floor(opts.height) or default_h
  height = clamp(height, 1, max_height)

  local total_w = width + border_w
  local total_h = height + border_h
  local max_row = math.max(0, editor_lines - total_h)
  local max_col = math.max(0, editor_cols - total_w)
  local center_row = math.max(0, math.floor((editor_lines - total_h) / 2))
  local center_col = math.max(0, math.floor((editor_cols - total_w) / 2))

  local rel = opts.relative or "cursor"
  local win_relative = "editor"
  local row = center_row
  local col = center_col

  if rel == "editor" then
    win_relative = "editor"
    row = opts.row ~= nil and clamp(math.floor(opts.row), 0, max_row) or center_row
    col = opts.col ~= nil and clamp(math.floor(opts.col), 0, max_col) or center_col
  else
    -- Anchor near cursor when screen position is known and fits; otherwise clamp/center.
    local pos = nil
    if anchor_win and vim.api.nvim_win_is_valid(anchor_win) then
      local ok_cur, cursor = pcall(vim.api.nvim_win_get_cursor, anchor_win)
      if ok_cur and cursor then
        local ok_sp, sp = pcall(vim.fn.screenpos, anchor_win, cursor[1], cursor[2] + 1)
        if ok_sp and type(sp) == "table" and (sp.row or 0) > 0 and (sp.col or 0) > 0 then
          pos = sp
        end
      end
    end

    if pos and editor_cols >= total_w and editor_lines >= total_h then
      local cur_row = pos.row - 1
      local cur_col = pos.col - 1
      local is_current_anchor = anchor_win == vim.api.nvim_get_current_win()

      if opts.row ~= nil or opts.col ~= nil then
        local off_r = opts.row ~= nil and math.floor(opts.row) or 1
        local off_c = opts.col ~= nil and math.floor(opts.col) or 0
        local sr = cur_row + off_r
        local sc = cur_col + off_c
        if is_current_anchor and sr >= 0 and sr <= max_row and sc >= 0 and sc <= max_col then
          win_relative = "cursor"
          row = off_r
          col = off_c
        else
          win_relative = "editor"
          row = clamp(sr, 0, max_row)
          col = clamp(sc, 0, max_col)
        end
      else
        local below_row = cur_row + 1
        local above_row = cur_row - total_h
        if is_current_anchor and below_row <= max_row and cur_col <= max_col then
          win_relative = "cursor"
          row = 1
          col = 0
        elseif is_current_anchor and above_row >= 0 and cur_col <= max_col then
          win_relative = "cursor"
          row = -total_h
          col = 0
        else
          win_relative = "editor"
          if below_row <= max_row then
            row = below_row
          elseif above_row >= 0 then
            row = above_row
          else
            row = clamp(below_row, 0, max_row)
          end
          col = clamp(cur_col, 0, max_col)
        end
      end
    else
      win_relative = "editor"
      row = center_row
      col = center_col
    end
  end

  local cfg = {
    relative = win_relative,
    row = row,
    col = col,
    width = width,
    height = height,
    style = "minimal",
    border = border,
    zindex = 50,
  }

  if border ~= "none" then
    local title_text = opts.title ~= nil and opts.title or DEFAULT_TITLE
    local padded_title = pad_label(title_text)
    if padded_title then
      cfg.title = padded_title
      cfg.title_pos = "left"
    end

    if vim.fn.has("nvim-0.10") == 1 and opts.footer ~= false then
      local footer_text = opts.footer ~= nil and opts.footer or DEFAULT_FOOTER
      local padded_footer = pad_label(footer_text)
      if padded_footer then
        cfg.footer = padded_footer
        cfg.footer_pos = "right"
      end
    end
  end

  return cfg
end

local function set_buf_text_and_cursor(buf, win, text)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local lines = (type(text) == "string" and text ~= "")
      and vim.split(text, "\n", { plain = true })
    or { "" }
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  if win and vim.api.nvim_win_is_valid(win) then
    local last_row = #lines
    local last_col = #(lines[last_row] or "")
    pcall(vim.api.nvim_win_set_cursor, win, { last_row, last_col })
  end
end

local function stop_insert_if_needed()
  local ok_mode, mode_info = pcall(vim.api.nvim_get_mode)
  if ok_mode and type(mode_info) == "table" and type(mode_info.mode) == "string" then
    local m = mode_info.mode:sub(1, 1)
    if m == "i" or m == "R" then
      pcall(vim.cmd, "stopinsert")
    end
  end
end

---@class LoomPromptOpts
---@field title? string
---@field default_text? string
---@field width? integer
---@field height? integer
---@field anchor_win? integer
---@field row? integer
---@field col? integer
---@field relative? "cursor"|"editor"
---@field footer? string|boolean
---@field start_insert? boolean

---@class LoomPromptHandle
---@field buf integer
---@field win integer
---@field close fun()
---@field submit fun(): boolean
---@field cancel fun(): boolean

--- Open a floating prompt window for user input.
---@param opts LoomPromptOpts|nil
---@param on_submit fun(text: string)|nil
---@param on_cancel fun()|nil
---@return LoomPromptHandle
function M.open(opts, on_submit, on_cancel)
  opts = opts or {}
  ensure_highlights()

  local prev_win = (opts.anchor_win and vim.api.nvim_win_is_valid(opts.anchor_win))
      and opts.anchor_win
    or vim.api.nvim_get_current_win()

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "loom-prompt"
  vim.bo[buf].modifiable = true
  vim.bo[buf].undofile = false

  local default_lines = (type(opts.default_text) == "string" and opts.default_text ~= "")
      and vim.split(opts.default_text, "\n", { plain = true })
    or { "" }
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, default_lines)

  local win_cfg = build_win_config(opts, default_lines, prev_win)
  local ok_open, win = pcall(vim.api.nvim_open_win, buf, true, win_cfg)
  if not ok_open then
    -- Fallback without footer/title if an older or constrained UI rejects them
    win_cfg.footer = nil
    win_cfg.footer_pos = nil
    ok_open, win = pcall(vim.api.nvim_open_win, buf, true, win_cfg)
    if not ok_open then
      if vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
      error("loom.ui.prompt: failed to open floating window: " .. tostring(win))
    end
  end

  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].foldcolumn = "0"
  vim.wo[win].cursorline = false
  vim.wo[win].spell = false
  pcall(function()
    vim.wo[win].winhighlight = "FloatBorder:LoomPromptBorder,FloatTitle:LoomPromptTitle"
  end)

  -- Place cursor at the end of default text
  local last_row = #default_lines
  local last_col = #(default_lines[last_row] or "")
  pcall(vim.api.nvim_win_set_cursor, win, { last_row, last_col })

  local settled = false
  local closed = false
  local augroup = vim.api.nvim_create_augroup("LoomPrompt_" .. tostring(buf), { clear = true })

  -- History navigation state local to this prompt session
  local history_idx = nil
  local draft_text = nil

  local function teardown()
    if closed then
      return
    end
    closed = true

    pcall(vim.api.nvim_del_augroup_by_id, augroup)

    local was_in_prompt = vim.api.nvim_get_current_win() == win
    if was_in_prompt then
      stop_insert_if_needed()
    end

    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end

    if was_in_prompt and prev_win and vim.api.nvim_win_is_valid(prev_win) then
      pcall(vim.api.nvim_set_current_win, prev_win)
    end
  end

  local handle = {
    buf = buf,
    win = win,
  }

  --- Close the prompt silently without invoking on_submit or on_cancel.
  function handle.close()
    if settled and closed then
      return
    end
    settled = true
    teardown()
  end

  --- Submit trimmed prompt text if non-empty; saves to history, closes, calls on_submit.
  ---@return boolean submitted
  function handle.submit()
    if settled then
      return false
    end
    if not vim.api.nvim_buf_is_valid(buf) then
      settled = true
      teardown()
      return false
    end

    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local raw = table.concat(lines, "\n")
    local text = vim.trim(raw)
    if text == "" then
      return false
    end

    settled = true
    push_history(text)
    teardown()

    if type(on_submit) == "function" then
      on_submit(text)
    end
    return true
  end

  --- Cancel the prompt, close window, and invoke on_cancel once.
  ---@return boolean cancelled
  function handle.cancel()
    if settled then
      return false
    end
    settled = true
    teardown()

    if type(on_cancel) == "function" then
      on_cancel()
    end
    return true
  end

  local function history_prev()
    if settled or #history == 0 or not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    if history_idx == nil then
      draft_text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
      history_idx = #history
    elseif history_idx > 1 then
      history_idx = history_idx - 1
    end
    set_buf_text_and_cursor(buf, win, history[history_idx])
  end

  local function history_next()
    if settled or history_idx == nil or not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    if history_idx < #history then
      history_idx = history_idx + 1
      set_buf_text_and_cursor(buf, win, history[history_idx])
    else
      history_idx = nil
      local restore = draft_text or ""
      draft_text = nil
      set_buf_text_and_cursor(buf, win, restore)
    end
  end

  local kopts = { buffer = buf, silent = true, nowait = true }

  -- Submit on <CR> in normal and insert modes
  vim.keymap.set({ "n", "i" }, "<CR>", function()
    handle.submit()
  end, vim.tbl_extend("force", kopts, { desc = "Loom prompt submit" }))

  -- Multi-line newline insertion in insert mode (noremap avoids triggering <CR> submit)
  vim.keymap.set("i", "<C-j>", "<CR>", vim.tbl_extend("force", kopts, { desc = "Loom prompt newline" }))
  vim.keymap.set("i", "<S-CR>", "<CR>", vim.tbl_extend("force", kopts, { desc = "Loom prompt newline" }))

  -- Cancel keymaps
  vim.keymap.set("n", "<Esc>", function()
    handle.cancel()
  end, vim.tbl_extend("force", kopts, { desc = "Loom prompt cancel" }))
  vim.keymap.set("n", "q", function()
    handle.cancel()
  end, vim.tbl_extend("force", kopts, { desc = "Loom prompt cancel" }))
  vim.keymap.set({ "n", "i" }, "<C-c>", function()
    handle.cancel()
  end, vim.tbl_extend("force", kopts, { desc = "Loom prompt cancel" }))

  -- Prompt history cycling
  vim.keymap.set("n", "<Up>", history_prev, vim.tbl_extend("force", kopts, { desc = "Loom prompt history prev" }))
  vim.keymap.set("n", "<Down>", history_next, vim.tbl_extend("force", kopts, { desc = "Loom prompt history next" }))
  vim.keymap.set("i", "<C-p>", history_prev, vim.tbl_extend("force", kopts, { desc = "Loom prompt history prev" }))
  vim.keymap.set("i", "<C-n>", history_next, vim.tbl_extend("force", kopts, { desc = "Loom prompt history next" }))

  -- Clean up safely if window or buffer is closed externally (e.g. :q or nvim_win_close)
  vim.api.nvim_create_autocmd("WinClosed", {
    group = augroup,
    pattern = tostring(win),
    once = true,
    callback = function()
      if not settled then
        handle.cancel()
      else
        teardown()
      end
    end,
  })

  vim.api.nvim_create_autocmd("BufWipeout", {
    group = augroup,
    buffer = buf,
    once = true,
    callback = function()
      if not settled then
        handle.cancel()
      else
        teardown()
      end
    end,
  })

  -- Enter insert mode asynchronously so visual-mode mappings or immediate close() behave cleanly
  if opts.start_insert ~= false then
    vim.schedule(function()
      if not settled and not closed and vim.api.nvim_win_is_valid(win) and vim.api.nvim_get_current_win() == win then
        pcall(vim.cmd, "startinsert!")
      end
    end)
  end

  return handle
end

return M
