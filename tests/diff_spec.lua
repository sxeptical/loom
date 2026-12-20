local diff = require("loom.diff")
local config = require("loom.config")
local status = require("loom.ui.status")
local review_bar = require("loom.ui.review_bar")

describe("loom.diff", function()
  local created_bufs = {}

  local function make_buf(lines)
    local buf = vim.api.nvim_create_buf(false, true)
    table.insert(created_bufs, buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    return buf
  end

  local function get_diff_extmarks(buf)
    return vim.api.nvim_buf_get_extmarks(buf, diff.ns, 0, -1, { details = true })
  end

  before_each(function()
    config.setup({ state_file = false })
    diff.clear_all()
    status.clear_all()
    review_bar.close_all()
  end)

  after_each(function()
    diff.clear_all()
    status.clear_all()
    review_bar.close_all()
    for _, buf in ipairs(created_bufs) do
      if vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    created_bufs = {}
    config.setup({ state_file = false })
  end)

  it("streams live buffer updates, renders LoomDiffAdd and virtual LoomDiffDelete extmarks, and keeps edits on accept", function()
    local buf = make_buf({
      "local a = 1",
      "local b = 2",
      "local c = 3",
      "return a + b + c",
    })

    local accepted_session = nil
    local session = diff.start_session(buf, {
      start_line = 2,
      end_line = 3,
      prompt = "update b and c",
      on_accept = function(s)
        accepted_session = s
      end,
    })

    assert_eq(diff.has_session(buf), true)
    assert_eq(session.state, "streaming")
    assert_eq(session.original_lines, { "local b = 2", "local c = 3" })

    -- First streaming write (expansion: 2 lines -> 3 lines)
    assert_eq(diff.update_lines(buf, { "local b = 20", "local c = 30", "local d = 40" }), true)
    assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), {
      "local a = 1",
      "local b = 20",
      "local c = 30",
      "local d = 40",
      "return a + b + c",
    })
    assert_eq(session.current_end_line, 4)

    -- Verify LoomDiffAdd extmarks on added/modified lines and LoomDiffDelete virtual lines
    local marks = get_diff_extmarks(buf)
    local add_rows = {}
    local delete_virt = {}
    for _, m in ipairs(marks) do
      local d = m[4]
      if d.line_hl_group == "LoomDiffAdd" then
        table.insert(add_rows, m[2])
      end
      if d.virt_lines then
        for _, vl in ipairs(d.virt_lines) do
          table.insert(delete_virt, vl[1])
        end
      end
    end
    assert_eq(add_rows, { 1, 2, 3 })
    assert_eq(delete_virt, {
      { "- local b = 2", "LoomDiffDelete" },
      { "- local c = 3", "LoomDiffDelete" },
    })

    -- Finish streaming -> review state + color-coded inline status badge (no floating review_bar)
    assert_eq(diff.finish_streaming(buf), true)
    assert_eq(session.state, "review")
    local badge = status.get(buf)
    assert_truthy(badge)
    assert_match(badge.text, "Yes %[ga%]")
    assert_match(badge.text, "No %[gr%]")
    assert_match(badge.text, "Refine %[gf%]")
    assert_eq(badge.spinner, false)
    assert_nil(review_bar.get(buf))

    -- Accept keeps edits, clears extmarks & status badge, fires on_accept
    assert_eq(diff.accept(buf), true)
    assert_eq(diff.has_session(buf), false)
    assert_truthy(accepted_session)
    assert_eq(#get_diff_extmarks(buf), 0)
    assert_nil(status.get(buf))
    assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), {
      "local a = 1",
      "local b = 20",
      "local c = 30",
      "local d = 40",
      "return a + b + c",
    })
  end)

  it("restores exact original lines on reject for expansions, shrinks, whole-buffer delete, and pure insertions", function()
    -- 1. Expansion then shrink then reject
    local buf1 = make_buf({ "top", "orig1", "orig2", "orig3", "bottom" })
    local rejected = false
    local stream_cancelled = false
    diff.start_session(buf1, {
      start_line = 2,
      end_line = 4,
      on_reject = function()
        rejected = true
      end,
    })
    diff.set_stream(buf1, {
      cancel = function()
        stream_cancelled = true
      end,
    })
    diff.update_lines(buf1, { "x1", "x2", "x3", "x4", "x5" })
    diff.update_lines(buf1, { "only_one" })
    assert_eq(vim.api.nvim_buf_get_lines(buf1, 0, -1, false), { "top", "only_one", "bottom" })

    assert_eq(diff.reject(buf1), true)
    assert_eq(rejected, true)
    assert_eq(stream_cancelled, true)
    assert_eq(diff.has_session(buf1), false)
    assert_eq(#get_diff_extmarks(buf1), 0)
    assert_eq(vim.api.nvim_buf_get_lines(buf1, 0, -1, false), { "top", "orig1", "orig2", "orig3", "bottom" })

    -- 2. Pure insertion (end_line = start_line - 1) then reject
    local buf2 = make_buf({ "first", "second" })
    diff.start_session(buf2, {
      start_line = 2,
      end_line = 1,
      original_lines = {},
    })
    diff.update_lines(buf2, { "inserted 1", "inserted 2" })
    assert_eq(vim.api.nvim_buf_get_lines(buf2, 0, -1, false), { "first", "inserted 1", "inserted 2", "second" })

    assert_eq(diff.reject(buf2), true)
    assert_eq(vim.api.nvim_buf_get_lines(buf2, 0, -1, false), { "first", "second" })

    -- 3. Whole-buffer deletion then reject
    local buf3 = make_buf({ "alpha", "beta" })
    diff.start_session(buf3, { start_line = 1, end_line = 2 })
    diff.update_lines(buf3, {})
    assert_eq(diff.reject(buf3), true)
    assert_eq(vim.api.nvim_buf_get_lines(buf3, 0, -1, false), { "alpha", "beta" })
  end)

  it("attaches buffer-local review keymaps on finish_streaming and restores pre-existing maps on accept/reject", function()
    local buf = make_buf({ "hello" })

    -- Pre-existing buffer-local Lua callback on ga and string RHS on gr; nothing on gf
    local prior_ga_called = 0
    vim.keymap.set("n", "ga", function()
      prior_ga_called = prior_ga_called + 1
    end, { buffer = buf, desc = "prior ga" })
    vim.keymap.set("n", "gr", ":echo 'prior gr'<CR>", { buffer = buf, silent = true, desc = "prior gr" })

    diff.start_session(buf, { start_line = 1, end_line = 1 })
    diff.update_lines(buf, { "world" })
    diff.finish_streaming(buf)

    -- During review, ga/gr/gf are bound to Loom review actions
    local during_ga = vim.api.nvim_buf_call(buf, function()
      return vim.fn.maparg("ga", "n", false, true)
    end)
    local during_gf = vim.api.nvim_buf_call(buf, function()
      return vim.fn.maparg("gf", "n", false, true)
    end)
    assert_match(during_ga.desc, "Loom: accept")
    assert_match(during_gf.desc, "Loom: refine")

    -- Reject restores exact prior buffer-local maps and deletes gf
    diff.reject(buf)

    local after_ga = vim.api.nvim_buf_call(buf, function()
      return vim.fn.maparg("ga", "n", false, true)
    end)
    local after_gr = vim.api.nvim_buf_call(buf, function()
      return vim.fn.maparg("gr", "n", false, true)
    end)
    local after_gf = vim.api.nvim_buf_call(buf, function()
      return vim.fn.maparg("gf", "n", false, true)
    end)

    assert_eq(after_ga.desc, "prior ga")
    after_ga.callback()
    assert_eq(prior_ga_called, 1)
    assert_eq(after_gr.rhs, ":echo 'prior gr'<CR>")
    assert_eq(after_gr.desc, "prior gr")
    assert_eq(next(after_gf), nil)
  end)

  it("renders only color-coded inline status (no floating review_bar) on finish_streaming and cleans it up on accept, reject, clear_all, and BufWipeout", function()
    local orig_win = vim.api.nvim_get_current_win()

    -- 1. finish_streaming (start_line = 1) -> color-coded inline status, NO floating review_bar, accept clears it
    local buf1 = make_buf({ "def fibonacci(n):", "  pass" })
    vim.api.nvim_win_set_buf(orig_win, buf1)

    diff.start_session(buf1, { start_line = 1, end_line = 2 })
    diff.update_lines(buf1, { "def fibonacci(n):", "  return n if n <= 1 else fibonacci(n - 1) + fibonacci(n - 2)" })
    assert_eq(diff.finish_streaming(buf1), true)

    assert_nil(review_bar.get(buf1))
    assert_eq(vim.api.nvim_get_current_win(), orig_win)

    local badge1 = status.get(buf1)
    assert_truthy(badge1)
    assert_eq(badge1.line, 0)
    assert_eq(badge1.spinner, false)
    assert_match(badge1.text, "Yes %[ga%]")
    assert_match(badge1.text, "No %[gr%]")
    assert_match(badge1.text, "Refine %[gf%]")

    local marks1 = vim.api.nvim_buf_get_extmarks(buf1, status.ns, 0, -1, { details = true })
    assert_eq(#marks1, 1)
    assert_eq(marks1[1][2], 0)
    assert_eq(marks1[1][4].virt_lines_above, true)
    local hl_map1 = {}
    for _, chunk in ipairs(marks1[1][4].virt_lines[1]) do
      hl_map1[chunk[2]] = (hl_map1[chunk[2]] or "") .. chunk[1]
    end
    assert_match(hl_map1.LoomStatus, "Loom:")
    assert_match(hl_map1.LoomReviewAccept, "Yes %[ga%]")
    assert_match(hl_map1.LoomReviewReject, "No %[gr%]")
    assert_match(hl_map1.LoomReviewRefine, "Refine %[gf%]")

    assert_eq(diff.accept(buf1), true)
    assert_nil(status.get(buf1))
    assert_nil(review_bar.get(buf1))
    assert_eq(#vim.api.nvim_buf_get_extmarks(buf1, status.ns, 0, -1, {}), 0)

    -- 2. finish_streaming -> reject clears inline status (and omits Refine when disabled)
    config.setup({
      state_file = false,
      inline_edit = {
        keymaps = {
          accept = "gy",
          reject = "gn",
          refine = false,
        },
      },
    })
    local buf2 = make_buf({ "line 1" })
    vim.api.nvim_win_set_buf(orig_win, buf2)
    diff.start_session(buf2, { start_line = 1, end_line = 1 })
    diff.update_lines(buf2, { "updated line 1" })
    assert_eq(diff.finish_streaming(buf2), true)
    assert_nil(review_bar.get(buf2))
    local badge2 = status.get(buf2)
    assert_truthy(badge2)
    assert_match(badge2.text, "Yes %[gy%]")
    assert_match(badge2.text, "No %[gn%]")
    assert_nil(badge2.text:find("Refine", 1, true))

    assert_eq(diff.reject(buf2), true)
    assert_nil(status.get(buf2))
    assert_nil(review_bar.get(buf2))
    assert_eq(#vim.api.nvim_buf_get_extmarks(buf2, status.ns, 0, -1, {}), 0)

    -- 3. finish_streaming -> clear_all clears inline status
    config.setup({ state_file = false })
    local buf3 = make_buf({ "alpha" })
    vim.api.nvim_win_set_buf(orig_win, buf3)
    diff.start_session(buf3, { start_line = 1, end_line = 1 })
    diff.update_lines(buf3, { "beta" })
    assert_eq(diff.finish_streaming(buf3), true)
    assert_truthy(status.get(buf3))
    assert_nil(review_bar.get(buf3))

    diff.clear_all()
    assert_nil(status.get(buf3))
    assert_nil(review_bar.get(buf3))
    assert_eq(#vim.api.nvim_buf_get_extmarks(buf3, status.ns, 0, -1, {}), 0)

    -- 4. finish_streaming -> BufWipeout clears inline status
    local buf4 = make_buf({ "wiped" })
    vim.api.nvim_win_set_buf(orig_win, buf4)
    diff.start_session(buf4, { start_line = 1, end_line = 1 })
    diff.update_lines(buf4, { "wiped updated" })
    assert_eq(diff.finish_streaming(buf4), true)
    assert_truthy(status.get(buf4))
    assert_nil(review_bar.get(buf4))

    vim.api.nvim_buf_delete(buf4, { force = true })
    vim.wait(20, function()
      return status.get(buf4) == nil
    end, 5)
    assert_nil(status.get(buf4))
    assert_nil(review_bar.get(buf4))
  end)
end)
