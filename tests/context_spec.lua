local context = require("loom.context")
local config = require("loom.config")

describe("loom.context", function()
  local created_bufs = {}
  local diag_ns = vim.api.nvim_create_namespace("loom_context_spec_diags")

  local function make_buf(lines, opts)
    opts = opts or {}
    local buf = vim.api.nvim_create_buf(false, true)
    table.insert(created_bufs, buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    if opts.filetype then
      vim.bo[buf].filetype = opts.filetype
    end
    if opts.name then
      vim.api.nvim_buf_set_name(buf, opts.name)
    end
    return buf
  end

  before_each(function()
    config.setup({ state_file = false })
  end)

  after_each(function()
    for _, buf in ipairs(created_bufs) do
      if vim.api.nvim_buf_is_valid(buf) then
        vim.diagnostic.reset(diag_ns, buf)
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    created_bufs = {}
    config.setup({ state_file = false })
  end)

  describe("get_cursor_context", function()
    it("extracts filepath, filetype, changedtick, row, col, line, prefix, and suffix", function()
      local buf = make_buf({
        "local a = 1",
        "local b = 2",
        "local sum = a + b",
        "return sum",
      }, { filetype = "lua", name = "/tmp/loom_ctx_test.lua" })

      vim.api.nvim_set_current_buf(buf)
      -- 1-indexed line 3 ("local sum = a + b"), 0-indexed col 12 ("local sum = ")
      vim.api.nvim_win_set_cursor(0, { 3, 12 })

      local ctx = context.get_cursor_context(0)
      assert_eq(ctx.bufnr, buf)
      assert_eq(ctx.changedtick, vim.api.nvim_buf_get_changedtick(buf))
      assert_match(ctx.filepath, "loom_ctx_test%.lua$")
      assert_eq(ctx.filetype, "lua")
      assert_eq(ctx.row, 2)
      assert_eq(ctx.col, 12)
      assert_eq(ctx.line, "local sum = a + b")
      assert_eq(ctx.prefix, "local a = 1\nlocal b = 2\nlocal sum = ")
      assert_eq(ctx.suffix, "a + b\nreturn sum")
    end)

    it("truncates prefix and suffix according to max_prefix_lines and max_suffix_lines", function()
      local lines = {}
      for i = 1, 20 do
        lines[i] = string.format("line_%02d_left|line_%02d_right", i, i)
      end
      local buf = make_buf(lines, { filetype = "text" })

      -- Cursor at 0-indexed row 9 (line_10), col 12 (right before '|')
      local ctx = context.get_cursor_context(buf, {
        row = 9,
        col = 12,
        max_prefix_lines = 3,
        max_suffix_lines = 2,
      })

      assert_eq(ctx.prefix, "line_08_left|line_08_right\nline_09_left|line_09_right\nline_10_left")
      assert_eq(ctx.suffix, "|line_10_right\nline_11_left|line_11_right")

      -- Single-line caps (1 = current line fragment only) and 0 = empty
      local ctx1 = context.get_cursor_context(buf, {
        row = 9,
        col = 12,
        max_prefix_lines = 1,
        max_suffix_lines = 1,
      })
      assert_eq(ctx1.prefix, "line_10_left")
      assert_eq(ctx1.suffix, "|line_10_right")

      local ctx0 = context.get_cursor_context(buf, {
        row = 9,
        col = 12,
        max_prefix_lines = 0,
        max_suffix_lines = 0,
      })
      assert_eq(ctx0.prefix, "")
      assert_eq(ctx0.suffix, "")
    end)

    it("clamps out-of-range row/col overrides safely", function()
      local buf = make_buf({ "abc", "def" })
      local ctx = context.get_cursor_context(buf, { row = 99, col = 999 })
      assert_eq(ctx.row, 1)
      assert_eq(ctx.col, 3)
      assert_eq(ctx.prefix, "abc\ndef")
      assert_eq(ctx.suffix, "")
    end)
  end)

  describe("get_diagnostics and format_diagnostics", function()
    it("normalizes, filters by overlapping line range, sorts deterministically, and formats diagnostics", function()
      local buf = make_buf({
        "line 1",
        "line 2",
        "line 3",
        "line 4",
        "line 5",
      }, { filetype = "lua" })

      vim.diagnostic.set(diag_ns, buf, {
        { lnum = 3, col = 2, severity = vim.diagnostic.severity.WARN, message = "unused var", source = "lua_ls" },
        { lnum = 1, col = 0, end_lnum = 2, severity = vim.diagnostic.severity.ERROR, message = "syntax error", source = "luacheck" },
        { lnum = 3, col = 2, severity = vim.diagnostic.severity.ERROR, message = "type mismatch", source = "lua_ls" },
        { lnum = 0, col = 4, severity = vim.diagnostic.severity.HINT, message = "consider local" },
        { lnum = 4, col = 1, severity = vim.diagnostic.severity.INFO, message = "line 5 info\nsecond line", source = "linter" },
      })

      local all = context.get_diagnostics(buf)
      assert_eq(#all, 5)
      -- Sorted by (lnum, col, severity_rank, message)
      assert_eq(all[1], { lnum = 1, col = 5, severity = "HINT", message = "consider local", source = "" })
      assert_eq(all[2], { lnum = 2, col = 1, severity = "ERROR", message = "syntax error", source = "luacheck" })
      -- At line 4 col 3, ERROR ranks before WARN
      assert_eq(all[3], { lnum = 4, col = 3, severity = "ERROR", message = "type mismatch", source = "lua_ls" })
      assert_eq(all[4], { lnum = 4, col = 3, severity = "WARN", message = "unused var", source = "lua_ls" })
      assert_eq(all[5], { lnum = 5, col = 2, severity = "INFO", message = "line 5 info\nsecond line", source = "linter" })

      -- Range [3, 4] includes the multi-line diag starting at line 2 ending at line 3, plus line 4 diags
      local ranged = context.get_diagnostics(buf, 4, 3) -- reversed bounds should swap
      assert_eq(#ranged, 3)
      assert_eq(ranged[1].message, "syntax error")
      assert_eq(ranged[2].message, "type mismatch")
      assert_eq(ranged[3].message, "unused var")

      -- Formatting
      assert_eq(context.format_diagnostics({}), "")
      assert_eq(context.format_diagnostics(nil), "")
      local formatted = context.format_diagnostics({ all[1], all[3], all[5] })
      assert_eq(
        formatted,
        table.concat({
          "- [line 1:5] HINT: consider local",
          "- [line 4:3] ERROR (lua_ls): type mismatch",
          "- [line 5:2] INFO (linter): line 5 info",
          "  second line",
        }, "\n")
      )
    end)
  end)

  describe("get_range_context", function()
    it("collects before, selected, after, and range-scoped diagnostics, swapping reversed bounds", function()
      local buf = make_buf({
        "l1",
        "l2",
        "l3",
        "l4",
        "l5",
        "l6",
        "l7",
      }, { filetype = "lua", name = "/tmp/loom_range_test.lua" })

      vim.diagnostic.set(diag_ns, buf, {
        { lnum = 0, col = 0, severity = vim.diagnostic.severity.WARN, message = "outside before", source = "s" },
        { lnum = 3, col = 1, severity = vim.diagnostic.severity.ERROR, message = "inside range", source = "s" },
        { lnum = 6, col = 0, severity = vim.diagnostic.severity.INFO, message = "outside after", source = "s" },
      })

      local ctx = context.get_range_context(buf, 5, 3, {
        max_before_lines = 1,
        max_after_lines = 1,
      })

      assert_eq(ctx.bufnr, buf)
      assert_eq(ctx.filetype, "lua")
      assert_match(ctx.filepath, "loom_range_test%.lua$")
      assert_eq(ctx.start_line, 3)
      assert_eq(ctx.end_line, 5)
      assert_eq(ctx.before, "l2")
      assert_eq(ctx.selected, "l3\nl4\nl5")
      assert_eq(ctx.selected_lines, { "l3", "l4", "l5" })
      assert_eq(ctx.after, "l6")
      assert_eq(#ctx.diagnostics, 1)
      assert_eq(ctx.diagnostics[1].message, "inside range")

      -- include_diagnostics = false omits diagnostics
      local no_diag = context.get_range_context(buf, 3, 5, { include_diagnostics = false })
      assert_eq(no_diag.diagnostics, {})
    end)
  end)
end)
