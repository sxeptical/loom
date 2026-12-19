local prompt = require("loom.ui.prompt")
local status = require("loom.ui.status")

describe("loom.ui", function()
  local created_bufs = {}

  local function make_buf(lines)
    local buf = vim.api.nvim_create_buf(false, true)
    table.insert(created_bufs, buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    return buf
  end

  before_each(function()
    prompt._clear_history()
    status.clear_all()
  end)

  after_each(function()
    status.clear_all()
    prompt._clear_history()
    for _, buf in ipairs(created_bufs) do
      if vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    created_bufs = {}
  end)

  describe("loom.ui.prompt", function()
    it("opens a scratch floating window, submits trimmed text, records history, and guards double-submit", function()
      local orig_win = vim.api.nvim_get_current_win()
      local submitted = {}
      local cancelled = 0

      local h = prompt.open({
        title = "Loom Edit",
        default_text = "   ",
        start_insert = false,
      }, function(text)
        table.insert(submitted, text)
      end, function()
        cancelled = cancelled + 1
      end)

      assert_truthy(vim.api.nvim_buf_is_valid(h.buf))
      assert_truthy(vim.api.nvim_win_is_valid(h.win))
      assert_eq(vim.bo[h.buf].buftype, "nofile")
      assert_eq(vim.bo[h.buf].bufhidden, "wipe")
      assert_eq(vim.bo[h.buf].filetype, "loom-prompt")

      -- Whitespace-only submit is a no-op and keeps window open
      assert_eq(h.submit(), false)
      assert_truthy(vim.api.nvim_win_is_valid(h.win))
      assert_eq(#submitted, 0)

      -- Write multiline prompt and submit
      vim.api.nvim_buf_set_lines(h.buf, 0, -1, false, { "  refactor this  ", "  with types  " })
      assert_eq(h.submit(), true)
      -- Double-submit and subsequent cancel are no-ops
      assert_eq(h.submit(), false)
      assert_eq(h.cancel(), false)

      assert_eq(submitted, { "refactor this  \n  with types" })
      assert_eq(cancelled, 0)
      assert_eq(vim.api.nvim_win_is_valid(h.win), false)
      assert_eq(vim.api.nvim_buf_is_valid(h.buf), false)
      assert_eq(vim.api.nvim_get_current_win(), orig_win)
      assert_eq(prompt.get_history(), { "refactor this  \n  with types" })
    end)

    it("cancels cleanly via handle.cancel() and external window close without double-firing", function()
      local cancel_count = 0
      local h1 = prompt.open({ start_insert = false }, nil, function()
        cancel_count = cancel_count + 1
      end)
      assert_eq(h1.cancel(), true)
      assert_eq(h1.cancel(), false)
      assert_eq(cancel_count, 1)
      assert_eq(vim.api.nvim_win_is_valid(h1.win), false)

      -- External nvim_win_close triggers on_cancel once via WinClosed
      local ext_cancel = 0
      local h2 = prompt.open({ start_insert = false }, nil, function()
        ext_cancel = ext_cancel + 1
      end)
      vim.api.nvim_win_close(h2.win, true)
      assert_eq(ext_cancel, 1)
      assert_eq(vim.api.nvim_buf_is_valid(h2.buf), false)

      -- close() tears down silently without invoking callbacks
      local silent_cancel = 0
      local h3 = prompt.open({ start_insert = false }, nil, function()
        silent_cancel = silent_cancel + 1
      end)
      h3.close()
      assert_eq(silent_cancel, 0)
      assert_eq(vim.api.nvim_win_is_valid(h3.win), false)
    end)

    it("cycles prompt history with <Up>/<Down> while preserving draft text", function()
      local h1 = prompt.open({ default_text = "first prompt", start_insert = false })
      assert_eq(h1.submit(), true)
      local h2 = prompt.open({ default_text = "second prompt", start_insert = false })
      assert_eq(h2.submit(), true)
      assert_eq(prompt.get_history(), { "first prompt", "second prompt" })

      local h3 = prompt.open({ default_text = "my draft", start_insert = false })
      -- Invoke buffer-local <Up> and <Down> keymap callbacks directly
      local maps = vim.api.nvim_buf_get_keymap(h3.buf, "n")
      local up_cb, down_cb
      for _, m in ipairs(maps) do
        if m.lhs == "<Up>" then
          up_cb = m.callback
        elseif m.lhs == "<Down>" then
          down_cb = m.callback
        end
      end
      assert_truthy(up_cb and down_cb)

      up_cb()
      assert_eq(vim.api.nvim_buf_get_lines(h3.buf, 0, -1, false), { "second prompt" })
      up_cb()
      assert_eq(vim.api.nvim_buf_get_lines(h3.buf, 0, -1, false), { "first prompt" })
      down_cb()
      assert_eq(vim.api.nvim_buf_get_lines(h3.buf, 0, -1, false), { "second prompt" })
      down_cb()
      assert_eq(vim.api.nvim_buf_get_lines(h3.buf, 0, -1, false), { "my draft" })

      h3.close()
    end)
  end)

  describe("loom.ui.status", function()
    it("shows, updates, animates spinner, and clears virtual status badges above target line", function()
      local buf = make_buf({ "line 1", "line 2", "line 3" })

      local id = status.show(buf, 1, { text = "Loom: generating...", spinner = true, interval_ms = 20 })
      assert_truthy(id)

      local snap1 = status.get(buf)
      assert_eq(snap1.line, 1)
      assert_eq(snap1.spinner, true)
      assert_eq(snap1.has_timer, true)

      local marks1 = vim.api.nvim_buf_get_extmarks(buf, status.ns, 0, -1, { details = true })
      assert_eq(#marks1, 1)
      assert_eq(marks1[1][2], 1)
      assert_eq(marks1[1][4].virt_lines_above, true)
      assert_eq(marks1[1][4].virt_lines[1][1][1], status.SPINNER_FRAMES[1] .. " Loom: generating...")
      assert_eq(marks1[1][4].virt_lines[1][1][2], "LoomStatus")

      -- Wait for at least one spinner tick
      local advanced = wait_until(function()
        local s = status.get(buf)
        return s ~= nil and s.frame_idx > 1
      end, 400, 10)
      assert_eq(advanced, true)

      -- Update to ready state without spinner: timer must stop
      status.update(buf, { text = "✓ Loom: ready", spinner = false, hl = "LoomDiffAdd" })
      local snap2 = status.get(buf)
      assert_eq(snap2.spinner, false)
      assert_eq(snap2.has_timer, false)

      local marks2 = vim.api.nvim_buf_get_extmarks(buf, status.ns, 0, -1, { details = true })
      assert_eq(#marks2, 1)
      assert_eq(marks2[1][4].virt_lines[1][1], { "✓ Loom: ready", "LoomDiffAdd" })

      -- Clear removes extmark and state
      status.clear(buf)
      assert_nil(status.get(buf))
      assert_eq(#vim.api.nvim_buf_get_extmarks(buf, status.ns, 0, -1, {}), 0)
    end)

    it("cleans up timer automatically when buffer is wiped out and supports clear_all()", function()
      local buf1 = make_buf({ "a" })
      local buf2 = make_buf({ "b" })

      status.show(buf1, 0, { text = "spin1", spinner = true, interval_ms = 20 })
      status.show(buf2, 0, { text = "spin2", spinner = true, interval_ms = 20 })

      vim.api.nvim_buf_delete(buf1, { force = true })
      assert_nil(status.get(buf1))
      assert_truthy(status.get(buf2))

      status.clear_all()
      assert_nil(status.get(buf2))
      assert_eq(#vim.api.nvim_buf_get_extmarks(buf2, status.ns, 0, -1, {}), 0)
    end)
  end)
end)
