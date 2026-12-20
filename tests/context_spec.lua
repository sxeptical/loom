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

    it("returns indent metadata and exact line_indent before cursor", function()
      local py_buf = make_buf({
        "def fib(n):",
        "    if n <= 1:",
      }, { filetype = "python" })
      vim.bo[py_buf].expandtab = true
      vim.bo[py_buf].shiftwidth = 4
      vim.bo[py_buf].tabstop = 4

      local py_indent = context.get_indent_info(py_buf)
      assert_eq(py_indent, { style = "spaces", width = 4, unit = "    " })

      local py_ctx = context.get_cursor_context(py_buf, { row = 1, col = 4 })
      assert_eq(py_ctx.indent, { style = "spaces", width = 4, unit = "    " })
      assert_eq(py_ctx.line_indent, "    ")

      local py_range = context.get_range_context(py_buf, 1, 2)
      assert_eq(py_range.indent, { style = "spaces", width = 4, unit = "    " })

      local tab_buf = make_buf({
        "func main() {",
        "\treturn",
      }, { filetype = "go" })
      vim.bo[tab_buf].expandtab = false
      vim.bo[tab_buf].tabstop = 4
      vim.bo[tab_buf].shiftwidth = 0

      local tab_indent = context.get_indent_info(tab_buf)
      assert_eq(tab_indent, { style = "tabs", width = 4, unit = "\t" })

      local tab_ctx = context.get_cursor_context(tab_buf, { row = 1, col = 1 })
      assert_eq(tab_ctx.indent, { style = "tabs", width = 4, unit = "\t" })
      assert_eq(tab_ctx.line_indent, "\t")

      local tab_range = context.get_range_context(tab_buf, 1, 2)
      assert_eq(tab_range.indent, { style = "tabs", width = 4, unit = "\t" })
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

  describe("detect_workspace_root", function()
    local uv = vim.uv or vim.loop
    local orig_cwd = nil
    local tmp_dirs = {}

    local function make_tmp_dir()
      local d = vim.fn.tempname()
      vim.fn.mkdir(d, "p")
      table.insert(tmp_dirs, d)
      return d
    end

    local function make_file_buf(lines, opts)
      opts = opts or {}
      local buf = vim.api.nvim_create_buf(true, false)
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

    local function canon(p)
      local norm = vim.fs.normalize(p):gsub("/+$", "")
      local real = uv.fs_realpath(norm)
      return real and vim.fs.normalize(real):gsub("/+$", "") or norm
    end

    before_each(function()
      orig_cwd = vim.fn.getcwd()
    end)

    after_each(function()
      if orig_cwd and vim.fn.isdirectory(orig_cwd) == 1 then
        vim.fn.chdir(orig_cwd)
      end
      for _, d in ipairs(tmp_dirs) do
        if vim.fn.isdirectory(d) == 1 then
          vim.fn.delete(d, "rf")
        end
      end
      tmp_dirs = {}
    end)

    it("detects project root via .git, package.json, and pyproject.toml even when getcwd() is elsewhere", function()
      local other_cwd = make_tmp_dir()
      vim.fn.chdir(other_cwd)

      -- 1. .git marker
      local git_proj = make_tmp_dir()
      vim.fn.mkdir(git_proj .. "/.git", "p")
      vim.fn.mkdir(git_proj .. "/src/nested", "p")
      local git_file = git_proj .. "/src/nested/app.lua"
      vim.fn.writefile({ "return 1" }, git_file)
      local git_buf = make_file_buf({ "return 1" }, { filetype = "lua", name = git_file })
      vim.api.nvim_set_current_buf(git_buf)
      assert_eq(canon(context.detect_workspace_root()), canon(git_proj))

      -- 2. package.json marker
      local js_proj = make_tmp_dir()
      vim.fn.writefile({ '{"name":"demo"}' }, js_proj .. "/package.json")
      vim.fn.mkdir(js_proj .. "/lib", "p")
      local js_file = js_proj .. "/lib/index.js"
      vim.fn.writefile({ "export const x = 1;" }, js_file)
      local js_buf = make_file_buf({ "export const x = 1;" }, { filetype = "javascript", name = js_file })
      vim.api.nvim_set_current_buf(js_buf)
      assert_eq(canon(context.detect_workspace_root()), canon(js_proj))

      -- 3. pyproject.toml marker
      local py_proj = make_tmp_dir()
      vim.fn.writefile({ "[project]", 'name = "demo"' }, py_proj .. "/pyproject.toml")
      vim.fn.mkdir(py_proj .. "/pkg/sub", "p")
      local py_file = py_proj .. "/pkg/sub/mod.py"
      vim.fn.writefile({ "x = 1" }, py_file)
      local py_buf = make_file_buf({ "x = 1" }, { filetype = "python", name = py_file })
      vim.api.nvim_set_current_buf(py_buf)
      assert_eq(canon(context.detect_workspace_root()), canon(py_proj))
    end)

    it("falls back to the file's parent directory when no root marker exists (including unsaved new files)", function()
      local other_cwd = make_tmp_dir()
      vim.fn.chdir(other_cwd)

      -- Existing file with no project markers above it
      local plain_dir = make_tmp_dir()
      local sub_dir = plain_dir .. "/notes"
      vim.fn.mkdir(sub_dir, "p")
      local saved_file = sub_dir .. "/todo.txt"
      vim.fn.writefile({ "buy milk" }, saved_file)
      local saved_buf = make_file_buf({ "buy milk" }, { filetype = "text", name = saved_file })
      vim.api.nvim_set_current_buf(saved_buf)
      assert_eq(canon(context.detect_workspace_root()), canon(sub_dir))

      -- Unsaved new file path (file does not exist on disk yet, nor does its nested dir)
      local unsaved_dir = plain_dir .. "/brand_new_dir"
      local unsaved_file = unsaved_dir .. "/draft.lua"
      local unsaved_buf = make_file_buf({ "-- draft" }, { filetype = "lua", name = unsaved_file })
      vim.api.nvim_set_current_buf(unsaved_buf)
      assert_eq(vim.fs.normalize(context.detect_workspace_root()), vim.fs.normalize(unsaved_dir))
    end)

    it("honors explicit opts.cwd override", function()
      local proj = make_tmp_dir()
      vim.fn.mkdir(proj .. "/.git", "p")
      local proj_file = proj .. "/main.lua"
      vim.fn.writefile({ "return true" }, proj_file)
      local buf = make_file_buf({ "return true" }, { filetype = "lua", name = proj_file })
      vim.api.nvim_set_current_buf(buf)

      local explicit = make_tmp_dir()
      assert_eq(context.detect_workspace_root(buf, { cwd = explicit }), explicit)
      assert_eq(context.detect_workspace_root(nil, { cwd = explicit }), explicit)
    end)

    it("falls back to getcwd() when no named file buffer is open", function()
      local custom_cwd = make_tmp_dir()
      vim.fn.chdir(custom_cwd)

      local unnamed = make_file_buf({ "scratch text" }, { filetype = "text" })
      vim.api.nvim_set_current_buf(unnamed)

      assert_eq(canon(context.detect_workspace_root(unnamed)), canon(custom_cwd))
      assert_eq(canon(context.detect_workspace_root()), canon(custom_cwd))
    end)
  end)
end)
