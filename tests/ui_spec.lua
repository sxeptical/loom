local prompt = require("loom.ui.prompt")
local status = require("loom.ui.status")
local review_bar = require("loom.ui.review_bar")
local config = require("loom.config")

describe("loom.ui", function()
  local created_bufs = {}

  local function make_buf(lines)
    local buf = vim.api.nvim_create_buf(false, true)
    table.insert(created_bufs, buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    return buf
  end

  before_each(function()
    config.setup({ state_file = false })
    prompt._clear_history()
    status.clear_all()
    review_bar.close_all()
  end)

  after_each(function()
    review_bar.close_all()
    status.clear_all()
    prompt._clear_history()
    for _, buf in ipairs(created_bufs) do
      if vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    created_bufs = {}
    config.setup({ state_file = false })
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

    it("supports multi-chunk opts.chunks in show and update, concatenates status.get().text, and works cleanly on line 1", function()
      local buf = make_buf({ "first line", "second line" })
      local orig_win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(orig_win, buf)

      local initial_chunks = {
        { "✓ Loom: ", "LoomStatus" },
        { "Yes [ga]", "LoomReviewAccept" },
        { " │ ", "Comment" },
        { "✗ No [gr]", "LoomReviewReject" },
      }
      local id = status.show(buf, 0, { chunks = initial_chunks, spinner = false })
      assert_truthy(id)

      local snap1 = status.get(buf)
      assert_truthy(snap1)
      assert_eq(snap1.line, 0)
      assert_eq(snap1.text, "✓ Loom: Yes [ga] │ ✗ No [gr]")
      assert_eq(snap1.chunks, initial_chunks)
      assert_eq(snap1.spinner, false)

      local marks1 = vim.api.nvim_buf_get_extmarks(buf, status.ns, 0, -1, { details = true })
      assert_eq(#marks1, 1)
      assert_eq(marks1[1][2], 0)
      assert_eq(marks1[1][4].virt_lines_above, true)
      assert_eq(marks1[1][4].virt_lines[1], initial_chunks)

      local view = vim.api.nvim_win_call(orig_win, function()
        return vim.fn.winsaveview()
      end)
      assert_eq(view.topline, 1)
      assert_truthy((view.topfill or 0) >= 1)

      -- Update with new chunks
      local updated_chunks = {
        { "✓ Loom: ", "LoomStatus" },
        { "↻ Refine [gf]", "LoomReviewRefine" },
      }
      status.update(buf, { chunks = updated_chunks, spinner = false })
      local snap2 = status.get(buf)
      assert_eq(snap2.text, "✓ Loom: ↻ Refine [gf]")
      assert_eq(snap2.chunks, updated_chunks)

      local marks2 = vim.api.nvim_buf_get_extmarks(buf, status.ns, 0, -1, { details = true })
      assert_eq(#marks2, 1)
      assert_eq(marks2[1][4].virt_lines[1], updated_chunks)

      -- Update back to plain text clears chunks
      status.update(buf, { text = "plain status", hl = "LoomStatus", spinner = false })
      local snap3 = status.get(buf)
      assert_eq(snap3.text, "plain status")
      assert_nil(snap3.chunks)

      local marks3 = vim.api.nvim_buf_get_extmarks(buf, status.ns, 0, -1, { details = true })
      assert_eq(#marks3, 1)
      assert_eq(marks3[1][4].virt_lines[1], { { "plain status", "LoomStatus" } })

      status.clear(buf)
      assert_nil(status.get(buf))
    end)
  end)

  describe("loom.ui.review_bar", function()
    it("opens a non-focusable floating bar with Yes/No/Refine pills and highlight extmarks without stealing focus", function()
      local buf = make_buf({ "def fibonacci(n):", "  return n" })
      local orig_win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(orig_win, buf)

      local info = review_bar.show(buf, { start_line = 1, end_line = 2 })
      assert_truthy(info)
      assert_truthy(vim.api.nvim_buf_is_valid(info.buf))
      assert_truthy(vim.api.nvim_win_is_valid(info.win))
      assert_eq(vim.api.nvim_get_current_win(), orig_win)

      local win_cfg = vim.api.nvim_win_get_config(info.win)
      assert_eq(win_cfg.focusable, false)
      assert_eq(win_cfg.relative, "win")
      assert_eq(win_cfg.win, orig_win)
      assert_truthy(win_cfg.row >= 0)
      assert_truthy(win_cfg.col >= 0)

      assert_eq(vim.bo[info.buf].buftype, "nofile")
      assert_eq(vim.bo[info.buf].bufhidden, "wipe")
      assert_eq(vim.bo[info.buf].modifiable, false)
      assert_eq(vim.bo[info.buf].filetype, "loom-review-bar")

      local line = vim.api.nvim_buf_get_lines(info.buf, 0, 1, false)[1]
      assert_eq(line, info.text)
      assert_match(line, "Yes %[ga%]")
      assert_match(line, "No %[gr%]")
      assert_match(line, "Refine %[gf%]")

      local marks = vim.api.nvim_buf_get_extmarks(info.buf, review_bar.ns, 0, -1, { details = true })
      local hl_texts = {}
      for _, m in ipairs(marks) do
        local start_col = m[3]
        local end_col = m[4].end_col
        local hl = m[4].hl_group
        hl_texts[hl] = hl_texts[hl] or {}
        table.insert(hl_texts[hl], line:sub(start_col + 1, end_col))
      end
      assert_truthy(hl_texts.LoomReviewAccept)
      assert_match(hl_texts.LoomReviewAccept[1], "Yes %[ga%]")
      assert_truthy(hl_texts.LoomReviewReject)
      assert_match(hl_texts.LoomReviewReject[1], "No %[gr%]")
      assert_truthy(hl_texts.LoomReviewRefine)
      assert_match(hl_texts.LoomReviewRefine[1], "Refine %[gf%]")
      assert_eq(#(hl_texts.Comment or {}), 2)

      local snap = review_bar.get(buf)
      assert_truthy(snap)
      assert_eq(snap.win, info.win)
      assert_eq(snap.buf, info.buf)

      review_bar.close(buf)
      assert_nil(review_bar.get(buf))
      assert_eq(vim.api.nvim_win_is_valid(info.win), false)
      assert_eq(vim.api.nvim_buf_is_valid(info.buf), false)
    end)

    it("respects custom keymaps, omits disabled Refine pill, and replaces existing bar for the same buffer", function()
      local buf = make_buf({ "local x = 1" })
      local orig_win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(orig_win, buf)

      config.setup({
        state_file = false,
        inline_edit = {
          keymaps = {
            accept = "<leader>y",
            reject = "<leader>n",
            refine = "<leader>r",
          },
        },
      })

      local first = review_bar.show(buf, { start_line = 1 })
      assert_truthy(first)
      assert_match(first.text, "Yes %[<leader>y%]")
      assert_match(first.text, "No %[<leader>n%]")
      assert_match(first.text, "Refine %[<leader>r%]")

      -- Explicit opts override config and refine_key = false omits Refine pill
      local second = review_bar.show(buf, {
        start_line = 1,
        accept_key = "gy",
        reject_key = "gn",
        refine_key = false,
      })
      assert_truthy(second)
      assert_eq(vim.api.nvim_win_is_valid(first.win), false)
      assert_match(second.text, "Yes %[gy%]")
      assert_match(second.text, "No %[gn%]")
      assert_nil(second.text:find("Refine", 1, true))

      local marks = vim.api.nvim_buf_get_extmarks(second.buf, review_bar.ns, 0, -1, { details = true })
      local hls = {}
      for _, m in ipairs(marks) do
        hls[m[4].hl_group] = true
      end
      assert_eq(hls.LoomReviewAccept, true)
      assert_eq(hls.LoomReviewReject, true)
      assert_nil(hls.LoomReviewRefine)
    end)

    it("returns nil when buffer is not visible in any window and cleans up on BufWipeout and close_all", function()
      local hidden_buf = make_buf({ "not shown" })
      assert_nil(review_bar.show(hidden_buf, { start_line = 1 }))
      assert_nil(review_bar.get(hidden_buf))

      local buf1 = make_buf({ "line 1" })
      local orig_win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(orig_win, buf1)

      local bar1 = review_bar.show(buf1, { start_line = 1 })
      assert_truthy(bar1)
      vim.api.nvim_buf_delete(buf1, { force = true })
      vim.wait(20, function()
        return review_bar.get(buf1) == nil and not vim.api.nvim_win_is_valid(bar1.win)
      end, 5)
      assert_nil(review_bar.get(buf1))
      assert_eq(vim.api.nvim_win_is_valid(bar1.win), false)

      local buf2 = make_buf({ "line 2" })
      vim.api.nvim_win_set_buf(orig_win, buf2)
      local bar2 = review_bar.show(buf2, { start_line = 1 })
      assert_truthy(bar2)
      review_bar.close_all()
      assert_nil(review_bar.get(buf2))
      assert_eq(vim.api.nvim_win_is_valid(bar2.win), false)
    end)
  end)
end)
