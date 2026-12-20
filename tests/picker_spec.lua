local config = require("loom.config")
local http = require("loom.http")
local loom = require("loom")
local picker = require("loom.ui.picker")

describe("loom.ui.picker", function()
  local open_handles = {}
  local orig_notify = nil

  local function track(h)
    table.insert(open_handles, h)
    return h
  end

  local function find_keymap(buf, mode, lhs)
    local maps = vim.api.nvim_buf_get_keymap(buf, mode)
    for _, m in ipairs(maps) do
      if m.lhs == lhs then
        return m.callback
      end
    end
    return nil
  end

  local function get_extmarks_on_row(buf, row0)
    local all = vim.api.nvim_buf_get_extmarks(buf, picker.ns, { row0, 0 }, { row0, -1 }, { details = true })
    return all
  end

  local function has_hl(marks, hl_group)
    for _, m in ipairs(marks) do
      if m[4] and m[4].hl_group == hl_group then
        return true, m
      end
    end
    return false, nil
  end

  before_each(function()
    open_handles = {}
    orig_notify = vim.notify
    http._transport = nil
    config.setup({
      state_file = false,
      providers = {
        opencode_go = { api_key = "test-picker-key" },
      },
    })
  end)

  after_each(function()
    for _, h in ipairs(open_handles) do
      if h and type(h.close) == "function" then
        pcall(h.close)
      end
    end
    local active = picker.get_active()
    if active then
      pcall(active.close)
    end
    open_handles = {}
    http._transport = nil
    if orig_notify then
      vim.notify = orig_notify
    end
    config.setup({ state_file = false })
  end)

  it("renders active item with bullet, [active] badge, LoomActiveModel highlight, and aligned non-active items", function()
    local h = track(picker.open(
      {
        "alpha-model",
        "kimi-k3",
        { id = "glm-5.3-flash", label = "glm-5.3-flash", badge = "[completion]" },
      },
      {
        title = "Select Model",
        active_id = "kimi-k3",
      }
    ))

    assert_truthy(vim.api.nvim_buf_is_valid(h.buf))
    assert_truthy(vim.api.nvim_win_is_valid(h.win))
    assert_eq(picker.get_active(), h)

    assert_eq(vim.bo[h.buf].buftype, "nofile")
    assert_eq(vim.bo[h.buf].bufhidden, "wipe")
    assert_eq(vim.bo[h.buf].filetype, "loom-picker")
    assert_eq(vim.bo[h.buf].modifiable, false)
    assert_eq(vim.wo[h.win].cursorline, true)
    assert_eq(vim.wo[h.win].wrap, false)

    local lines = vim.api.nvim_buf_get_lines(h.buf, 0, -1, false)
    assert_eq(lines, {
      "  alpha-model",
      "● kimi-k3  [active]",
      "  glm-5.3-flash  [completion]",
    })

    -- Row 0 (alpha-model): no active highlight
    local marks0 = get_extmarks_on_row(h.buf, 0)
    assert_eq(#marks0, 0)

    -- Row 1 (kimi-k3): LoomActiveModel across full line + LoomActiveBadge on [active]
    local marks1 = get_extmarks_on_row(h.buf, 1)
    local ok_active, active_mark = has_hl(marks1, "LoomActiveModel")
    assert_eq(ok_active, true)
    assert_eq(active_mark[3], 0)
    assert_eq(active_mark[4].end_col, #lines[2])

    local ok_badge, badge_mark = has_hl(marks1, "LoomActiveBadge")
    assert_eq(ok_badge, true)
    assert_eq(lines[2]:sub(badge_mark[3] + 1, badge_mark[4].end_col), "[active]")

    -- Row 2 (glm-5.3-flash): secondary badge highlighted with Comment, not LoomActiveModel
    local marks2 = get_extmarks_on_row(h.buf, 2)
    assert_eq((has_hl(marks2, "LoomActiveModel")), false)
    local ok_secondary, sec_mark = has_hl(marks2, "Comment")
    assert_eq(ok_secondary, true)
    assert_eq(lines[3]:sub(sec_mark[3] + 1, sec_mark[4].end_col), "[completion]")
  end)

  it("auto-positions initial cursor on the active item even mid-list (item #22 of 38)", function()
    local items = {}
    for i = 1, 38 do
      items[i] = string.format("model-%02d", i)
    end

    local h = track(picker.open(items, {
      title = "OpenCode Go Models",
      active_id = "model-22",
      max_height = 12,
    }))

    local cursor = vim.api.nvim_win_get_cursor(h.win)
    assert_eq(cursor[1], 22)

    local selected = h.get_selected()
    assert_truthy(selected)
    assert_eq(selected.id, "model-22")
    assert_eq(selected.active, true)
    assert_eq(selected.badge, "[active]")

    -- Active line is rendered with bullet & LoomActiveModel highlight
    local line22 = vim.api.nvim_buf_get_lines(h.buf, 21, 22, false)[1]
    assert_eq(line22, "● model-22  [active]")
    assert_eq((has_hl(get_extmarks_on_row(h.buf, 21), "LoomActiveModel")), true)

    -- Window height is clamped to max_height (or editor height in small headless terminals)
    local win_cfg = vim.api.nvim_win_get_config(h.win)
    assert_truthy(win_cfg.height <= 12)
  end)

  it("selecting via select() and <CR> passes raw model ID, closes float, restores focus, and guards double-select", function()
    local orig_win = vim.api.nvim_get_current_win()
    local chosen = {}
    local cancel_count = 0

    local h1 = track(picker.open(
      { "model-alpha", "kimi-k3", "model-omega" },
      {
        active_id = "kimi-k3",
        on_cancel = function()
          cancel_count = cancel_count + 1
        end,
      },
      function(id, item)
        table.insert(chosen, { id = id, item = item })
      end
    ))

    -- Initial cursor is already on active item "kimi-k3" (row 2)
    assert_eq(vim.api.nvim_win_get_cursor(h1.win)[1], 2)
    assert_eq(h1.select(), true)
    -- Double-select and subsequent close are safe no-ops
    assert_eq(h1.select(), false)
    assert_eq(h1.close(), false)

    assert_eq(#chosen, 1)
    assert_eq(chosen[1].id, "kimi-k3")
    assert_eq(chosen[1].item.id, "kimi-k3")
    assert_eq(chosen[1].item.active, true)
    assert_eq(cancel_count, 0)
    assert_eq(vim.api.nvim_win_is_valid(h1.win), false)
    assert_eq(vim.api.nvim_buf_is_valid(h1.buf), false)
    assert_nil(picker.get_active())
    assert_eq(vim.api.nvim_get_current_win(), orig_win)

    -- Also verify buffer-local <CR> normal-mode keymap selects current row's raw ID
    local cr_chosen = {}
    local h2 = track(picker.open(
      { "model-alpha", "kimi-k3", "model-omega" },
      { active_id = "kimi-k3" },
      function(id)
        table.insert(cr_chosen, id)
      end
    ))

    local cr_cb = find_keymap(h2.buf, "n", "<CR>")
    assert_truthy(cr_cb)
    vim.api.nvim_win_set_cursor(h2.win, { 3, 0 })
    cr_cb()

    assert_eq(cr_chosen, { "model-omega" })
    assert_eq(vim.api.nvim_win_is_valid(h2.win), false)
    assert_eq(vim.api.nvim_get_current_win(), orig_win)
  end)

  it("filters case-insensitively, preserves LoomActiveModel + LoomPickerFilter highlights, handles empty matches, and restores on clear", function()
    local chosen = {}
    local input_calls = {}
    local next_input = "KIMI"

    local h = track(picker.open(
      {
        "gpt-4o",
        "kimi-k2",
        "kimi-k3",
        "glm-5.3-flash",
        "claude-sonnet-4",
      },
      {
        active_id = "kimi-k3",
        input_fn = function(prompt_text, default_text)
          table.insert(input_calls, { prompt = prompt_text, default = default_text })
          return next_input
        end,
      },
      function(id)
        table.insert(chosen, id)
      end
    ))

    assert_eq(#h.get_items(), 5)
    assert_eq(vim.api.nvim_win_get_cursor(h.win)[1], 3)

    -- Trigger '/' keymap which invokes input_fn("Filter: ", "") -> "KIMI"
    local slash_cb = find_keymap(h.buf, "n", "/")
    assert_truthy(slash_cb)
    slash_cb()

    assert_eq(#input_calls, 1)
    assert_eq(input_calls[1].prompt, "Filter: ")
    assert_eq(input_calls[1].default, "")

    local filtered = h.get_items()
    assert_eq(#filtered, 2)
    assert_eq(filtered[1].id, "kimi-k2")
    assert_eq(filtered[2].id, "kimi-k3")

    local flines = vim.api.nvim_buf_get_lines(h.buf, 0, -1, false)
    assert_eq(flines, {
      "  kimi-k2",
      "● kimi-k3  [active]",
    })

    -- Both rows have LoomPickerFilter match extmark on "kimi"
    local ok_f0, fm0 = has_hl(get_extmarks_on_row(h.buf, 0), "LoomPickerFilter")
    assert_eq(ok_f0, true)
    assert_eq(flines[1]:sub(fm0[3] + 1, fm0[4].end_col), "kimi")

    local marks1 = get_extmarks_on_row(h.buf, 1)
    assert_eq((has_hl(marks1, "LoomActiveModel")), true)
    local ok_f1, fm1 = has_hl(marks1, "LoomPickerFilter")
    assert_eq(ok_f1, true)
    assert_eq(flines[2]:sub(fm1[3] + 1, fm1[4].end_col), "kimi")

    -- Window footer updates to reflect active filter when footer is supported
    local win_cfg = vim.api.nvim_win_get_config(h.win)
    if win_cfg.footer then
      local footer_str = type(win_cfg.footer) == "string" and win_cfg.footer or vim.inspect(win_cfg.footer)
      assert_match(footer_str, "filter: KIMI %(2/5%)")
    end

    -- Non-matching filter shows placeholder and makes select() a safe no-op
    local empty = h.filter("zzz-no-such-model")
    assert_eq(#empty, 0)
    assert_nil(h.get_selected())
    assert_eq(h.select(), false)
    assert_eq(#chosen, 0)
    assert_truthy(vim.api.nvim_win_is_valid(h.win))
    assert_match(vim.api.nvim_buf_get_lines(h.buf, 0, -1, false)[1], "no matching items")

    -- Clearing filter via filter("") restores full list and focuses active item again
    local restored = h.filter("")
    assert_eq(#restored, 5)
    assert_eq(vim.api.nvim_win_get_cursor(h.win)[1], 3)
    assert_eq(h.get_selected().id, "kimi-k3")
    assert_eq((has_hl(get_extmarks_on_row(h.buf, 2), "LoomActiveModel")), true)

    -- Filtering via 'f' keymap and clearing via 'c' keymap
    local f_cb = find_keymap(h.buf, "n", "f")
    local c_cb = find_keymap(h.buf, "n", "c")
    assert_truthy(f_cb and c_cb)
    next_input = "glm"
    f_cb()
    assert_eq(#h.get_items(), 1)
    assert_eq(h.get_items()[1].id, "glm-5.3-flash")
    c_cb()
    assert_eq(#h.get_items(), 5)
    assert_eq(vim.api.nvim_win_get_cursor(h.win)[1], 3)

    h.close()
  end)

  it("cancels cleanly via close(), q, <Esc> (clearing filter first), and external window close firing on_cancel once", function()
    local orig_win = vim.api.nvim_get_current_win()

    -- 1. close() cancels once without calling on_choice
    local choice_count = 0
    local cancel_count = 0
    local h1 = track(picker.open(
      { "a", "b" },
      {
        on_cancel = function()
          cancel_count = cancel_count + 1
        end,
      },
      function()
        choice_count = choice_count + 1
      end
    ))
    assert_eq(h1.close(), true)
    assert_eq(h1.close(), false)
    assert_eq(choice_count, 0)
    assert_eq(cancel_count, 1)
    assert_eq(vim.api.nvim_win_is_valid(h1.win), false)
    assert_eq(vim.api.nvim_buf_is_valid(h1.buf), false)
    assert_eq(vim.api.nvim_get_current_win(), orig_win)

    -- 2. 'q' keymap closes immediately even when filtered
    local q_choices = 0
    local q_cancels = 0
    local h2 = track(picker.open(
      { "kimi-k3", "gpt-4o" },
      {
        on_cancel = function()
          q_cancels = q_cancels + 1
        end,
      },
      function()
        q_choices = q_choices + 1
      end
    ))
    h2.filter("kimi")
    assert_eq(#h2.get_items(), 1)
    local q_cb = find_keymap(h2.buf, "n", "q")
    assert_truthy(q_cb)
    q_cb()
    assert_eq(q_choices, 0)
    assert_eq(q_cancels, 1)
    assert_eq(vim.api.nvim_win_is_valid(h2.win), false)
    assert_eq(vim.api.nvim_get_current_win(), orig_win)

    -- 3. '<Esc>' clears filter first without closing; second '<Esc>' closes and fires on_cancel once
    local esc_choices = 0
    local esc_cancels = 0
    local h3 = track(picker.open(
      { "kimi-k3", "gpt-4o", "glm-5.3-flash" },
      {
        active_id = "glm-5.3-flash",
        on_cancel = function()
          esc_cancels = esc_cancels + 1
        end,
      },
      function()
        esc_choices = esc_choices + 1
      end
    ))
    local esc_cb = find_keymap(h3.buf, "n", "<Esc>")
    assert_truthy(esc_cb)
    h3.filter("kimi")
    assert_eq(#h3.get_items(), 1)

    esc_cb()
    assert_truthy(vim.api.nvim_win_is_valid(h3.win))
    assert_eq(#h3.get_items(), 3)
    assert_eq(vim.api.nvim_win_get_cursor(h3.win)[1], 3)
    assert_eq(esc_cancels, 0)

    esc_cb()
    assert_eq(vim.api.nvim_win_is_valid(h3.win), false)
    assert_eq(esc_choices, 0)
    assert_eq(esc_cancels, 1)
    assert_eq(vim.api.nvim_get_current_win(), orig_win)

    -- 4. External nvim_win_close fires on_cancel once via WinClosed
    local ext_cancels = 0
    local h4 = track(picker.open(
      { "a", "b" },
      {
        on_cancel = function()
          ext_cancels = ext_cancels + 1
        end,
      }
    ))
    vim.api.nvim_win_close(h4.win, true)
    assert_eq(ext_cancels, 1)
    assert_eq(vim.api.nvim_buf_is_valid(h4.buf), false)
    assert_nil(picker.get_active())
  end)

  describe("loom.select_model end-to-end", function()
    local function mock_models(ids)
      local data = {}
      for i, id in ipairs(ids) do
        data[i] = { id = id }
      end
      http._transport = {
        request_json = function(opts)
          opts.on_done({ data = data }, 200)
          return {
            cancel = function() end,
            is_cancelled = function()
              return false
            end,
          }
        end,
      }
    end

    it("opens floating picker for chat role with active chat model highlighted and switches chat model on select", function()
      local notices = {}
      vim.notify = function(msg, level)
        table.insert(notices, { msg = msg, level = level })
      end

      mock_models({
        "alpha-1",
        "deepseek-v4.1-flash",
        "deepseek-v4.1-flash-fast",
        "kimi-k2",
        "kimi-k4",
        "zeta-9",
      })

      -- Default opencode_go models: model = "deepseek-v4.1-flash", completion_model = "deepseek-v4.1-flash-fast"
      loom.select_model("chat")
      local h = picker.get_active()
      assert_truthy(h, "expected floating picker to be open for chat role")
      track(h)

      -- Initial cursor is on active chat model "deepseek-v4.1-flash" (row 2)
      assert_eq(vim.api.nvim_win_get_cursor(h.win)[1], 2)
      local lines = vim.api.nvim_buf_get_lines(h.buf, 0, -1, false)
      assert_eq(lines[2], "● deepseek-v4.1-flash  [active]")
      assert_eq(lines[3], "  deepseek-v4.1-flash-fast  [completion]")
      assert_eq((has_hl(get_extmarks_on_row(h.buf, 1), "LoomActiveModel")), true)
      assert_eq((has_hl(get_extmarks_on_row(h.buf, 0), "LoomActiveModel")), false)

      -- Filter to "kimi-k4" and select it
      h.filter("kimi-k4")
      assert_eq(#h.get_items(), 1)
      assert_eq(h.select(), true)

      assert_eq(config.get_provider().model, "kimi-k4")
      assert_eq(config.get_provider().completion_model, "deepseek-v4.1-flash-fast")
      assert_nil(picker.get_active())
      assert_truthy(#notices >= 1)
      assert_match(notices[#notices].msg, "set chat model to kimi%-k4")

      -- Re-opening chat picker now highlights kimi-k4 as [active] and tags deepseek-v4.1-flash-fast as [completion]
      loom.select_model("chat")
      local h2 = picker.get_active()
      assert_truthy(h2)
      track(h2)
      local lines2 = vim.api.nvim_buf_get_lines(h2.buf, 0, -1, false)
      assert_eq(lines2[3], "  deepseek-v4.1-flash-fast  [completion]")
      assert_eq(lines2[5], "● kimi-k4  [active]")
      assert_eq((has_hl(get_extmarks_on_row(h2.buf, 4), "LoomActiveModel")), true)
      assert_eq((has_hl(get_extmarks_on_row(h2.buf, 2), "LoomActiveModel")), false)
      h2.close()
    end)

    it("opens floating picker for completion role with active completion model highlighted and switches completion model on select", function()
      local notices = {}
      vim.notify = function(msg, level)
        table.insert(notices, { msg = msg, level = level })
      end

      -- Keep default completion_model ("deepseek-v4.1-flash-fast") while using a distinct chat model
      assert_eq(config.set_model("kimi-k4", "chat"), true)

      mock_models({
        "alpha-1",
        "deepseek-v4.1-flash-fast",
        "glm-5.4-turbo",
        "kimi-k4",
      })

      loom.select_model("completion")
      local h = picker.get_active()
      assert_truthy(h, "expected floating picker to be open for completion role")
      track(h)

      -- Initial cursor is on active completion model "deepseek-v4.1-flash-fast" (row 2 after list_models sort)
      assert_eq(vim.api.nvim_win_get_cursor(h.win)[1], 2)
      local lines = vim.api.nvim_buf_get_lines(h.buf, 0, -1, false)
      assert_eq(lines[2], "● deepseek-v4.1-flash-fast  [active]")
      assert_eq(lines[4], "  kimi-k4  [chat]")
      assert_eq((has_hl(get_extmarks_on_row(h.buf, 1), "LoomActiveModel")), true)
      assert_eq((has_hl(get_extmarks_on_row(h.buf, 3), "LoomActiveModel")), false)

      -- Move to row 3 ("glm-5.4-turbo") and select
      vim.api.nvim_win_set_cursor(h.win, { 3, 0 })
      assert_eq(h.select(), true)

      assert_eq(config.get_provider().completion_model, "glm-5.4-turbo")
      assert_eq(config.get_provider().model, "kimi-k4")
      assert_match(notices[#notices].msg, "set completion model to glm%-5%.4%-turbo")
    end)

    it("highlights both chat and completion models for role='all' and updates both on select", function()
      local notices = {}
      vim.notify = function(msg, level)
        table.insert(notices, { msg = msg, level = level })
      end

      -- When chat and completion share the same model, role='all' shows [active]
      assert_eq(config.set_model("deepseek-v4.1-flash", "all"), true)
      mock_models({
        "deepseek-v4.1-flash",
        "unified-pro",
      })
      loom.select_model("all")
      local h_same = picker.get_active()
      assert_truthy(h_same)
      track(h_same)
      local same_lines = vim.api.nvim_buf_get_lines(h_same.buf, 0, -1, false)
      assert_eq(same_lines[1], "● deepseek-v4.1-flash  [active]")
      assert_eq(same_lines[2], "  unified-pro")
      assert_eq((has_hl(get_extmarks_on_row(h_same.buf, 0), "LoomActiveModel")), true)
      h_same.close()

      -- When chat and completion differ, role='all' highlights both with [chat] and [completion]
      assert_eq(config.set_model("kimi-k3", "chat"), true)
      assert_eq(config.set_model("glm-5.3-flash", "completion"), true)

      mock_models({
        "glm-5.3-flash",
        "kimi-k3",
        "unified-pro",
      })

      loom.select_model("all")
      local h = picker.get_active()
      assert_truthy(h)
      track(h)

      local lines = vim.api.nvim_buf_get_lines(h.buf, 0, -1, false)
      assert_eq(lines[1], "● glm-5.3-flash  [completion]")
      assert_eq(lines[2], "● kimi-k3  [chat]")
      assert_eq(lines[3], "  unified-pro")
      assert_eq(vim.api.nvim_win_get_cursor(h.win)[1], 2)
      assert_eq((has_hl(get_extmarks_on_row(h.buf, 0), "LoomActiveModel")), true)
      assert_eq((has_hl(get_extmarks_on_row(h.buf, 1), "LoomActiveModel")), true)

      vim.api.nvim_win_set_cursor(h.win, { 3, 0 })
      assert_eq(h.select(), true)

      assert_eq(config.get_provider().model, "unified-pro")
      assert_eq(config.get_provider().completion_model, "unified-pro")
      assert_match(notices[#notices].msg, "set all model to unified%-pro")
    end)

    it("warns and does not open picker when provider returns an empty model list", function()
      local notices = {}
      vim.notify = function(msg, level)
        table.insert(notices, { msg = msg, level = level })
      end

      mock_models({})
      loom.select_model("chat")

      assert_nil(picker.get_active())
      assert_eq(#notices, 1)
      assert_eq(notices[1].level, vim.log.levels.WARN)
      assert_match(notices[1].msg, "no models returned")
    end)
  end)
end)
