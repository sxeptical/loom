local config = require("loom.config")
local tools = require("loom.agent.tools")
local diff = require("loom.diff")
local status = require("loom.ui.status")
local openai = require("loom.providers.openai")
local anthropic = require("loom.providers.anthropic")
local gemini = require("loom.providers.gemini")

describe("loom.agent.tools", function()
  local tmp_dir = nil
  local created_bufs = {}
  local diag_ns = vim.api.nvim_create_namespace("loom_agent_tools_spec_diags")

  local function exec_sync(tool_call, opts)
    local done = false
    local res_str, is_err
    tools.execute(tool_call, opts, function(result, err_flag)
      res_str = result
      is_err = err_flag
      done = true
    end)
    local ok = wait_until(function()
      return done
    end, 3000, 10)
    assert_eq(ok, true, "tool execution timed out: " .. tostring(tool_call.name))
    return res_str, is_err
  end

  local function write_disk(rel_path, lines)
    local full = tmp_dir .. "/" .. rel_path
    vim.fn.mkdir(vim.fn.fnamemodify(full, ":h"), "p")
    vim.fn.writefile(lines, full)
    return full
  end

  before_each(function()
    config.setup({ state_file = false })
    diff.clear_all()
    status.clear_all()
    tmp_dir = vim.fn.tempname()
    vim.fn.mkdir(tmp_dir, "p")
  end)

  after_each(function()
    config.setup({ state_file = false })
    diff.clear_all()
    status.clear_all()
    for _, buf in ipairs(created_bufs) do
      if vim.api.nvim_buf_is_valid(buf) then
        vim.diagnostic.reset(diag_ns, buf)
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    created_bufs = {}
    if tmp_dir and vim.fn.isdirectory(tmp_dir) == 1 then
      vim.fn.delete(tmp_dir, "rf")
    end
    tmp_dir = nil
  end)

  describe("definitions", function()
    it("exports all 6 tools in a normalized schema accepted by openai, anthropic, and gemini adapters", function()
      local defs = tools.definitions()
      assert_eq(#defs, 6)

      local names = {}
      for _, d in ipairs(defs) do
        names[d.name] = true
      end
      assert_truthy(names.read_file)
      assert_truthy(names.list_files)
      assert_truthy(names.grep)
      assert_truthy(names.get_diagnostics)
      assert_truthy(names.edit_buffer)
      assert_truthy(names.run_command)

      -- Every provider adapter should build a valid JSON-encodable request with these definitions
      local o = openai.build_request({ model = "m" }, { messages = {}, tools = defs })
      local a = anthropic.build_request({ model = "m" }, { messages = {}, tools = defs })
      local g = gemini.build_request({ model = "m" }, { messages = {}, tools = defs })
      assert_eq(#o.body.tools, 6)
      assert_eq(#a.body.tools, 6)
      assert_eq(#g.body.tools[1].functionDeclarations, 6)
      assert_truthy(vim.json.encode(o.body))
      assert_truthy(vim.json.encode(a.body))
      assert_truthy(vim.json.encode(g.body))
    end)
  end)

  describe("read_file", function()
    it("reads disk files with line ranges and reads live unsaved Neovim buffers first", function()
      local path = write_disk("src/demo.lua", { "line one", "line two", "line three", "line four" })

      local out, is_err = exec_sync({
        name = "read_file",
        arguments = { path = "src/demo.lua", start_line = 2, end_line = 3 },
      }, { cwd = tmp_dir })
      assert_eq(is_err, false)
      assert_eq(out, "2: line two\n3: line three")

      -- Load into Neovim buffer and make an unsaved in-memory edit
      local buf = vim.fn.bufadd(path)
      table.insert(created_bufs, buf)
      vim.fn.bufload(buf)
      vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "UNSAVED BUFFER EDIT" })

      local live_out, live_err = exec_sync({
        name = "read_file",
        arguments = vim.json.encode({ path = "src/demo.lua", start_line = 1, end_line = 3 }),
      }, { cwd = tmp_dir })
      assert_eq(live_err, false)
      assert_eq(live_out, "1: line one\n2: UNSAVED BUFFER EDIT\n3: line three")
    end)

    it("rejects path traversal outside workspace root", function()
      local out, is_err = exec_sync({
        name = "read_file",
        arguments = { path = "../../etc/passwd" },
      }, { cwd = tmp_dir })
      assert_eq(is_err, true)
      assert_match(out, "outside workspace")
    end)
  end)

  describe("list_files and grep", function()
    it("lists workspace files deterministically skipping .git and node_modules, and greps matches", function()
      write_disk("a.lua", { "local needle = 1", "return needle" })
      write_disk("sub/b.lua", { "local other = 2", "local needle = 3" })
      write_disk("sub/deep/c.lua", { "local deep = true" })
      write_disk(".git/HEAD", { "ref: refs/heads/main" })
      write_disk("node_modules/pkg/index.js", { "needle" })

      local list_all, err1 = exec_sync({ name = "list_files", arguments = {} }, { cwd = tmp_dir })
      assert_eq(err1, false)
      assert_eq(list_all, "a.lua\nsub/b.lua\nsub/deep/c.lua")

      local list_depth1, err2 = exec_sync({
        name = "list_files",
        arguments = { max_depth = 1 },
      }, { cwd = tmp_dir })
      assert_eq(err2, false)
      assert_eq(list_depth1, "a.lua")

      -- grep (rg or fallback)
      local grep_out, err3 = exec_sync({
        name = "grep",
        arguments = { pattern = "needle" },
      }, { cwd = tmp_dir })
      assert_eq(err3, false)
      assert_eq(grep_out, "a.lua:1:local needle = 1\na.lua:2:return needle\nsub/b.lua:2:local needle = 3")

      -- Also verify pure-Lua grep fallback produces identical matches
      local fallback_out, err4 = exec_sync({
        name = "grep",
        arguments = { pattern = "needle" },
      }, { cwd = tmp_dir, force_lua_grep = true })
      assert_eq(err4, false)
      assert_eq(fallback_out, grep_out)
    end)
  end)

  describe("get_diagnostics", function()
    it("reads live vim.diagnostic diagnostics for a target file or all loaded buffers", function()
      local path = write_disk("diag_file.lua", { "local x = 1", "return y" })
      local buf = vim.fn.bufadd(path)
      table.insert(created_bufs, buf)
      vim.fn.bufload(buf)

      local clean_out, clean_err = exec_sync({
        name = "get_diagnostics",
        arguments = { path = "diag_file.lua" },
      }, { cwd = tmp_dir })
      assert_eq(clean_err, false)
      assert_eq(clean_out, "No diagnostics.")

      vim.diagnostic.set(diag_ns, buf, {
        { lnum = 1, col = 7, severity = vim.diagnostic.severity.ERROR, source = "lua_ls", message = "undefined global y" },
      })

      local out, err = exec_sync({
        name = "get_diagnostics",
        arguments = { path = "diag_file.lua" },
      }, { cwd = tmp_dir })
      assert_eq(err, false)
      assert_match(out, "diag_file%.lua:")
      assert_match(out, "ERROR %(lua_ls%): undefined global y")
    end)
  end)

  describe("edit_buffer", function()
    it("stages a live loom.diff review session on the target file buffer supporting accept and reject", function()
      local path = write_disk("edit_me.lua", { "local a = 1", "local b = 2", "return a + b" })

      local out, is_err = exec_sync({
        name = "edit_buffer",
        arguments = {
          path = "edit_me.lua",
          start_line = 2,
          end_line = 2,
          new_content = "local b = 20\nlocal c = 30",
        },
      }, { cwd = tmp_dir, auto_approve = false })

      assert_eq(is_err, false)
      assert_match(out, "Staged live edit on edit_me%.lua")

      local buf = vim.fn.bufnr(path)
      table.insert(created_bufs, buf)
      assert_truthy(buf > 0)
      assert_eq(diff.has_session(buf), true)
      assert_eq(diff.get_session(buf).state, "review")
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), {
        "local a = 1",
        "local b = 20",
        "local c = 30",
        "return a + b",
      })

      -- Reject restores exact original buffer lines
      assert_eq(diff.reject(buf), true)
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), {
        "local a = 1",
        "local b = 2",
        "return a + b",
      })

      -- Stage again and accept keeps the new lines
      local _, err2 = exec_sync({
        name = "edit_buffer",
        arguments = {
          path = "edit_me.lua",
          start_line = 2,
          end_line = 2,
          new_content = "local b = 99",
        },
      }, { cwd = tmp_dir, auto_approve = false })
      assert_eq(err2, false)
      assert_eq(diff.accept(buf), true)
      assert_eq(diff.has_session(buf), false)
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), {
        "local a = 1",
        "local b = 99",
        "return a + b",
      })
    end)

    it("auto-accepts staged edits when auto_approve is enabled via config or opts", function()
      local path = write_disk("auto_edit.lua", { "local x = 1", "return x" })

      -- Via config.set_auto_approve(true)
      config.set_auto_approve(true)
      local out1, err1 = exec_sync({
        name = "edit_buffer",
        arguments = {
          path = "auto_edit.lua",
          start_line = 1,
          end_line = 1,
          new_content = "local x = 42",
        },
      }, { cwd = tmp_dir })

      assert_eq(err1, false)
      assert_match(out1, "auto%-approved")
      local buf = vim.fn.bufnr(path)
      table.insert(created_bufs, buf)
      assert_truthy(buf > 0)
      assert_eq(diff.has_session(buf), false)
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), {
        "local x = 42",
        "return x",
      })

      -- Explicit opts.auto_approve = false overrides config.is_auto_approve() == true
      local out_stage, err_stage = exec_sync({
        name = "edit_buffer",
        arguments = {
          path = "auto_edit.lua",
          start_line = 1,
          end_line = 1,
          new_content = "local x = 77",
        },
      }, { cwd = tmp_dir, auto_approve = false })

      assert_eq(err_stage, false)
      assert_match(out_stage, "Staged live edit")
      assert_eq(diff.has_session(buf), true)
      assert_eq(diff.reject(buf), true)

      -- Via explicit opts.auto_approve = true while config is false
      config.set_auto_approve(false)
      local out2, err2 = exec_sync({
        name = "edit_buffer",
        arguments = {
          path = "auto_edit.lua",
          start_line = 2,
          end_line = 2,
          new_content = "return x + 1",
        },
      }, { cwd = tmp_dir, auto_approve = true })

      assert_eq(err2, false)
      assert_match(out2, "auto%-approved")
      assert_eq(diff.has_session(buf), false)
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), {
        "local x = 42",
        "return x + 1",
      })
    end)
  end)

  describe("run_command", function()
    it("never executes when confirmation is denied and executes with exit code + stdout when approved", function()
      local sentinel = tmp_dir .. "/should_not_exist"
      local denied_out, denied_err = exec_sync({
        name = "run_command",
        arguments = { command = "touch " .. sentinel },
      }, {
        cwd = tmp_dir,
        confirm_fn = function(_cmd, _cwd, decide)
          decide(false)
        end,
      })

      assert_eq(denied_err, false)
      assert_eq(denied_out, "Command rejected by user.")
      assert_eq(vim.fn.filereadable(sentinel), 0)

      local approved_out, approved_err = exec_sync({
        name = "run_command",
        arguments = { command = "printf 'hello_loom'" },
      }, {
        cwd = tmp_dir,
        confirm_fn = function(cmd, _cwd, decide)
          assert_match(cmd, "hello_loom")
          decide(true)
        end,
      })

      assert_eq(approved_err, false)
      assert_match(approved_out, "Exit code: 0")
      assert_match(approved_out, "hello_loom")
    end)

    it("skips vim.fn.confirm when auto_approve is enabled, while still honoring explicit opts.confirm_fn", function()
      local orig_confirm = vim.fn.confirm
      local confirm_calls = 0
      vim.fn.confirm = function()
        confirm_calls = confirm_calls + 1
        return 2
      end

      local ok, err = pcall(function()
        -- 1. Enabled via config.set_auto_approve(true)
        config.set_auto_approve(true)
        local out1, err1 = exec_sync({
          name = "run_command",
          arguments = { command = "printf 'auto_cfg_ok'" },
        }, { cwd = tmp_dir })
        assert_eq(err1, false)
        assert_match(out1, "Exit code: 0")
        assert_match(out1, "auto_cfg_ok")
        assert_eq(confirm_calls, 0)

        -- 2. Enabled via opts.auto_approve = true (with config false)
        config.set_auto_approve(false)
        local out2, err2 = exec_sync({
          name = "run_command",
          arguments = { command = "printf 'auto_opt_ok'" },
        }, { cwd = tmp_dir, auto_approve = true })
        assert_eq(err2, false)
        assert_match(out2, "Exit code: 0")
        assert_match(out2, "auto_opt_ok")
        assert_eq(confirm_calls, 0)

        -- 3. Explicit opts.confirm_fn still overrides auto_approve = true
        config.set_auto_approve(true)
        local sentinel = tmp_dir .. "/confirm_override_blocked"
        local custom_calls = 0
        local out3, err3 = exec_sync({
          name = "run_command",
          arguments = { command = "touch " .. sentinel },
        }, {
          cwd = tmp_dir,
          auto_approve = true,
          confirm_fn = function(_cmd, _cwd, decide)
            custom_calls = custom_calls + 1
            decide(false)
          end,
        })
        assert_eq(err3, false)
        assert_eq(out3, "Command rejected by user.")
        assert_eq(custom_calls, 1)
        assert_eq(confirm_calls, 0)
        assert_eq(vim.fn.filereadable(sentinel), 0)
      end)

      vim.fn.confirm = orig_confirm
      assert_truthy(ok, tostring(err))
    end)
  end)
end)
