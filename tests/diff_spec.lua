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

  describe("region tracking", function()
    --- Stage `new_lines` over line 2 of { "a", "T", "d" } in a file buffer, with its own undo step.
    local function stage(new_lines)
      local path = vim.fn.tempname()
      vim.fn.writefile({ "a", "T", "d" }, path)
      vim.cmd("silent edit! " .. path)
      local buf = vim.api.nvim_get_current_buf()
      vim.cmd("let &undolevels = &undolevels")
      diff.start_session(buf, { start_line = 2, end_line = 2 })
      diff.update_lines(buf, new_lines)
      diff.finish_streaming(buf)
      vim.cmd("let &undolevels = &undolevels")
      return buf, path
    end

    local function text(buf)
      return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), ",")
    end

    it("rejects only its own lines after edits above, at the edges, and after undo/redo", function()
      local edits = {
        { "call append(0, 'u')", "u,a,T,d" },
        { "1delete", "T,d" },
        { "1normal! ou", "a,u,T,d" },
        { "2normal! Ou", "a,u,T,d" },
        { "silent undo", "a,T,d" },
        { "silent undo | silent redo", "a,T,d" },
      }
      for _, new_lines in ipairs({ { "N1", "N2", "N3" }, { "N" }, {} }) do
        for _, case in ipairs(edits) do
          local buf = stage(new_lines)
          vim.cmd(case[1])
          diff.reject(buf)
          assert_eq(text(buf), case[2], case[1] .. " with " .. #new_lines .. " new lines")
          vim.cmd("bwipeout!")
        end
      end
    end)

    it("finds its lines again after the whole buffer is rewritten, or leaves the text alone", function()
      local function rewrite(buf, transform)
        local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, transform and transform(lines) or lines)
      end

      for _, new_lines in ipairs({ { "N1", "N2" }, {} }) do
        local buf = stage(new_lines)
        vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "u" })
        rewrite(buf)
        diff.reject(buf)
        assert_eq(text(buf), "u,a,T,d")
        vim.cmd("bwipeout!")
      end

      -- A formatter changed other lines, and the stream is still running
      local buf = stage({ "N1" })
      rewrite(buf, function(lines)
        table.insert(lines, 1, "-- header")
        return lines
      end)
      assert_eq(diff.update_lines(buf, { "N1", "N2" }), true)
      diff.accept(buf)
      assert_eq(text(buf), "-- header,a,N1,N2,d")
      vim.cmd("bwipeout!")

      -- The proposal itself is unrecognisable: nothing may be deleted
      for _, finish in ipairs({ "reject", "update_lines" }) do
        buf = stage({ "N1", "N2" })
        rewrite(buf, function()
          return { "a N1", "N2 d" }
        end)
        diff[finish](buf, { "N3" })
        assert_eq(text(buf), "a N1,N2 d")
        assert_eq(diff.has_session(buf), false)
        vim.cmd("bwipeout!")
      end
    end)

    -- `change(buf)` runs during the review; afterwards reject() must give `expected`.
    local function check_reject(lines, first, last, proposal, change, expected)
      local buf = vim.api.nvim_create_buf(true, false)
      table.insert(created_bufs, buf)
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      vim.cmd("let &undolevels = &undolevels")
      diff.start_session(buf, { start_line = first, end_line = last })
      diff.update_lines(buf, proposal)
      diff.finish_streaming(buf)
      vim.cmd("let &undolevels = &undolevels")
      change(buf)
      diff.reject(buf)
      assert_eq(text(buf), expected)
    end

    local function set_lines(first, last, lines)
      return function(buf)
        vim.api.nvim_buf_set_lines(buf, first, last, false, lines)
      end
    end

    -- What a language server sends for a formatted range of whole lines
    local function lsp_edit(first, last, lines)
      return function(buf)
        vim.lsp.util.apply_text_edits({
          {
            range = { start = { line = first, character = 0 }, ["end"] = { line = last, character = 0 } },
            newText = table.concat(lines, "\n") .. "\n",
          },
        }, buf, "utf-16")
      end
    end

    it("never takes neighbouring code for the proposal when one edit covers both", function()
      local lines = { "x", "", "a(p,q)", "", "old", "", "c(p,q)", "", "z" }
      local formatted = { "a(p, q)", "", "NEW", "", "c(p, q)" }
      for _, change in ipairs({ set_lines(2, 7, formatted), lsp_edit(2, 7, formatted) }) do
        check_reject(lines, 5, 5, { "NEW" }, change, "x,,a(p, q),,old,,c(p, q),,z")
      end

      -- The edit covers one neighbour and one of two proposed lines, which it may also change
      lines = { "a=1", "old", "z" }
      check_reject(lines, 2, 2, { "n1=1", "n2" }, set_lines(0, 2, { "a = 1", "n1=1" }), "a = 1,old,z")
      check_reject(lines, 2, 2, { "n1=1", "n2" }, set_lines(0, 2, { "a = 1", "n1 = 1" }), "a = 1,old,z")
      check_reject(lines, 2, 2, { "n1=1", "n2" }, lsp_edit(2, 4, { "n2", "z;" }), "a=1,old,z;")
    end)

    it("follows whole-buffer formatting by language servers and filters", function()
      check_reject(
        { "f {", "a", "}", "g {", "old", "}" },
        4,
        6,
        { "g {", "new", "}" },
        lsp_edit(0, 6, { "f {", "  a", "}", "g {", "  new", "}" }),
        "f {,  a,},g {,old,}"
      )
      check_reject({ "1", "2", "junk", "3" }, 3, 3, {}, function()
        vim.cmd("silent %!cat")
      end, "1,2,junk,3")
      -- Undoing a whole-buffer filter when the proposal starts at line 1 or spans the whole file
      check_reject({ "old", "b", "c" }, 1, 1, { "p1", "p2" }, function()
        vim.cmd("silent %!cat")
        vim.cmd("silent undo")
      end, "old,b,c")
      check_reject({ "old", "old2" }, 1, 2, { "p1", "p2", "p3" }, function()
        vim.cmd("silent %!cat")
        vim.cmd("silent undo")
      end, "old,old2")
      -- An identical line elsewhere must not be taken for the reformatted proposal
      check_reject(
        { "  }", "", "g", "old", "", "h" },
        4,
        4,
        { "  }" },
        set_lines(0, -1, { "  }", "", "g", "}", "", "h" }),
        "  },,g,old,,h"
      )
    end)

    it("handles lines with NUL bytes", function()
      check_reject({ "a", "x\0y", "c" }, 2, 2, { "p\0q", "r" }, function() end, "a,x\0y,c")
    end)

    it("leaves the text alone when sorting scattered the proposal", function()
      check_reject({ "d", "b", "c", "a" }, 2, 2, { "z" }, function()
        vim.cmd("%sort")
      end, "a,c,d,z")
    end)

    it("never matches an identical block outside the changed range", function()
      local blocks = { "{", "  v = 2", "}", "{", "  v = 1", "}" }
      -- Rewriting record 2 with a line-count change must not jump to record 1 on reject
      check_reject(
        blocks,
        5,
        5,
        { "  v = 2" },
        set_lines(3, 6, { "{", "  v = {", "    2", "  }", "}" }),
        "{,  v = 2,},{,  v = {,    2,  },}"
      )

      -- Same on a subsequent streamed update_lines: must drop session instead of rewriting record 1
      local buf = vim.api.nvim_create_buf(true, false)
      table.insert(created_bufs, buf)
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, blocks)
      diff.start_session(buf, { start_line = 5, end_line = 5 })
      diff.update_lines(buf, { "  v = 2" })
      vim.api.nvim_buf_set_lines(buf, 3, 6, false, { "-- {", "--   v = 2", "-- }" })
      assert_eq(diff.update_lines(buf, { "  v = 2", "  w = 3" }), true)
      assert_eq(text(buf), "{,  v = 2,},-- {,  v = 2,  w = 3,-- }")

      -- When lost via line-count change, later undo still recovers record 2 even after edits above
      check_reject(blocks, 5, 5, { "  v = 2" }, function(b)
        vim.api.nvim_buf_set_lines(b, 3, 6, false, { "{", "  v = {", "    2", "  }", "}" })
        vim.cmd("let &undolevels = &undolevels")
        vim.api.nvim_buf_set_lines(b, 0, 0, false, { "-- header" })
        vim.cmd("let &undolevels = &undolevels")
        -- Restore record 2 in-place (simulating undo of the rewrite after header insert)
        vim.api.nvim_buf_set_lines(b, 4, 9, false, { "{", "  v = 2", "}" })
      end, "-- header,{,  v = 2,},{,  v = 1,}")
    end)

    it("tracks a commented or suffixed block even when a proposed line also exists elsewhere", function()
      local funcs = { "function a()", "  x()", "end", "", "function b()", "  old()", "end" }
      check_reject(
        funcs,
        6,
        7,
        { "  new()", "end" },
        set_lines(4, 7, { "-- function b()", "--   new()", "-- end" }),
        "function a(),  x(),end,,-- function b(),  old(),end"
      )
      check_reject(
        funcs,
        6,
        7,
        { "  new()", "end" },
        set_lines(4, 7, { "function b();", "  new();", "end;" }),
        "function a(),  x(),end,,function b();,  old(),end"
      )
    end)

    it("restores the original after undo, whatever the lines have in common", function()
      check_reject({ "if a", "x", "end", "y" }, 2, 3, { "end" }, function()
        vim.cmd("silent undo")
      end, "if a,x,end,y")
      check_reject({ "if a", "end", "x", "y" }, 2, 3, { "end" }, function()
        vim.cmd("silent undo")
      end, "if a,end,x,y")
      check_reject({ "d", "e" }, 1, 2, {}, function()
        vim.cmd("silent undo | silent redo")
      end, "d,e")
      -- Redoing an insertion proposal and then editing one of its lines still rejects cleanly
      check_reject({ "a", "b" }, 2, 1, { "p1", "p2" }, function()
        vim.cmd("silent undo | silent redo")
        vim.cmd([[execute "2normal! A;"]])
      end, "a,b")
      -- One undo steps back through every version that was streamed
      check_reject({ "a", "T", "d" }, 2, 2, { "N1" }, function(buf)
        for _, version in ipairs({ { "N1", "" }, { "N1", "N2" }, { "x", "y", "N1" }, { "y" }, { "z", "y" }, { "y" } }) do
          diff.update_lines(buf, version)
        end
        vim.cmd("silent undo")
        assert_eq(text(buf), "a,T,d")
      end, "a,T,d")
      -- Two undos in one command bring back a line of the user's, not filter output
      check_reject({ "u1", "u2", "u3" }, 2, 1, { "n1", "n2" }, function()
        vim.cmd("4delete | let &undolevels = &undolevels")
        vim.cmd("silent normal! 2u")
      end, "u1,u2,u3")
      check_reject({ "u1", "u2", "u3" }, 2, 1, { "n1", "n2" }, function()
        vim.cmd("1delete | let &undolevels = &undolevels")
        vim.cmd("silent normal! 2u")
      end, "u1,u2,u3")
    end)

    it("keeps lines the user typed next to the proposal or after undoing it", function()
      local buf = stage({ "N1", "N2" })
      vim.cmd([[execute "3normal! A\<CR>mine"]])
      diff.reject(buf)
      assert_eq(text(buf), "a,T,mine,d")
      vim.cmd("bwipeout!")

      -- Editing the last proposed line and pressing <CR> in the same insert
      buf = stage({ "N1", "N2" })
      vim.cmd([[execute "3normal! A;\<CR>mine1\<CR>mine2"]])
      diff.reject(buf)
      assert_eq(text(buf), "a,T,mine1,mine2,d")
      vim.cmd("bwipeout!")

      -- Editing an earlier proposed line, then inserting lines at the top or bottom edge
      buf = stage({ "N1", "N2" })
      vim.cmd([[execute "2normal! A;"]])
      vim.cmd([[execute "3normal! A\<CR>below"]])
      diff.reject(buf)
      assert_eq(text(buf), "a,T,below,d")
      vim.cmd("bwipeout!")

      buf = stage({ "N1", "N2" })
      vim.cmd([[execute "3normal! A;"]])
      vim.cmd([[execute "2normal! I\<CR>"]])
      vim.cmd([[execute "2normal! Iabove"]])
      diff.reject(buf)
      assert_eq(text(buf), "a,above,T,d")
      vim.cmd("bwipeout!")

      -- Text is streamed in pieces, so an earlier version often ended in the blank line that <CR> adds
      for _, finish_first in ipairs({ true, false }) do
        for _, tweak in ipairs({ "2normal! A;", "3normal! A;" }) do
          buf = make_buf({ "a", "T", "d" })
          vim.api.nvim_set_current_buf(buf)
          diff.start_session(buf, { start_line = 2, end_line = 2 })
          for _, version in ipairs({ { "N1" }, { "N1", "" }, { "N1", "N2" }, { "N1", "N2", "" }, { "N1", "N2" } }) do
            diff.update_lines(buf, version)
          end
          if finish_first then
            diff.finish_streaming(buf)
          end
          vim.cmd([[execute "3normal! A\<CR>mine"]])
          vim.cmd(tweak)
          diff.reject(buf)
          assert_eq(text(buf), "a,T,mine,d")
        end
      end

      -- Text typed in front of the first proposed line, then moved to its own line with <CR>
      for _, first_line in ipairs({ "N1", "  N1" }) do
        for _, first_edit in ipairs({ "3normal! A;", "2normal! A;" }) do
          buf = stage({ first_line, "N2" })
          vim.bo[buf].autoindent = true
          vim.cmd(first_edit)
          vim.cmd([[execute "2normal! Imine\<CR>"]])
          diff.reject(buf)
          assert_eq((text(buf):gsub(" ", "")), "a,mine,T,d")
          vim.cmd("bwipeout!")
        end
      end

      -- A <CR> at the end when the original, rather than an earlier version, ended in a blank line
      check_reject({ "a", "N1", "", "d" }, 2, 3, { "N1" }, function()
        vim.cmd([[execute "2normal! A\<CR>mine"]])
        vim.cmd("2normal! A;")
      end, "a,N1,,mine,d")

      buf = stage({ "N" })
      vim.cmd("silent undo | 2normal! omine")
      diff.reject(buf)
      assert_eq(text(buf), "a,T,mine,d")
      vim.cmd("bwipeout!")
    end)

    it("ignores a plain :doautocmd BufReadPost", function()
      local buf = stage({ "N" })
      vim.cmd("doautocmd BufReadPost")
      assert_eq(diff.has_session(buf), true)
      vim.cmd("bwipeout!")
    end)

    it("keeps streaming into the right place when lines are added above mid-stream", function()
      local buf = stage({ "N1" })
      vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "u1", "u2" })
      diff.update_lines(buf, { "N1", "N2" })
      assert_eq(text(buf), "u1,u2,a,N1,N2,d")
      local session = diff.get_session(buf)
      assert_eq({ session.start_line, session.end_line, session.current_end_line }, { 4, 4, 5 })
      diff.reject(buf)
      assert_eq(text(buf), "u1,u2,a,T,d")
      vim.cmd("bwipeout!")
    end)

    it("leaves an untouched buffer unmodified after reject, but not one the user edited", function()
      local buf = stage({ "N" })
      diff.reject(buf)
      assert_eq(vim.bo[buf].modified, false)
      vim.cmd("bwipeout!")

      buf = stage({ "N" })
      vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "u" })
      diff.reject(buf)
      assert_eq(vim.bo[buf].modified, true)
      vim.cmd("bwipeout!")
    end)

    it("ends the review without touching text when the file is reloaded", function()
      local buf, path = stage({ "N" })
      local resolved = nil
      diff.on_resolved(buf, function(accepted)
        resolved = accepted
      end)
      vim.fn.writefile({ "x", "y", "z", "w" }, path)
      vim.cmd("silent edit!")
      assert_eq(diff.has_session(buf), false)
      assert_eq(resolved, false)
      assert_eq(diff.reject(buf), false)
      assert_eq(text(buf), "x,y,z,w")
      assert_eq(vim.fn.maparg("ga", "n"), "")
      vim.cmd("bwipeout!")
    end)

    it("reports resolution after on_accept, and not to unsubscribed listeners", function()
      local buf = stage({ "N" })
      local events = {}
      diff.get_session(buf).on_accept = function()
        table.insert(events, "on_accept")
      end
      diff.on_resolved(buf, function(accepted)
        table.insert(events, accepted)
      end)
      local unsubscribe = diff.on_resolved(buf, function()
        table.insert(events, "unsubscribed")
      end)
      unsubscribe()
      diff.accept(buf)
      assert_eq(events, { "on_accept", true })
      assert_nil(diff.on_resolved(buf, function() end))
      vim.cmd("bwipeout!")
    end)

    it("restores original lines on reject even if another plugin's on_lines threw during update_lines", function()
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "a", "T", "d" })
      vim.bo[buf].modified = false

      diff.start_session(buf, { start_line = 2, end_line = 2 })
      local boom = true
      vim.api.nvim_buf_attach(buf, false, {
        on_lines = function()
          if boom then
            boom = false
            error("boom from another plugin")
          end
        end,
      })

      local ok, err = pcall(diff.update_lines, buf, { "N1", "N2" })
      assert_eq(ok, false)
      assert_match(tostring(err), "boom from another plugin")
      assert_eq(text(buf), "a,N1,N2,d")

      diff.reject(buf)
      assert_eq(text(buf), "a,T,d")
      assert_eq(vim.bo[buf].modified, false)
      vim.cmd("bwipeout!")
    end)
  end)
end)
