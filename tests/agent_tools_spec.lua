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

  describe("edit_buffer and the file on disk", function()
    local function edit_call(path, first, last, content)
      return {
        name = "edit_buffer",
        arguments = { path = path, start_line = first, end_line = last, new_content = content },
      }
    end

    local function edit(path, first, last, content, opts)
      local out, is_err = exec_sync(
        edit_call(path, first, last, content),
        vim.tbl_extend("force", { cwd = tmp_dir, auto_approve = true }, opts or {})
      )
      local buf = vim.fn.bufnr(tmp_dir .. "/" .. path)
      if buf > 0 then
        table.insert(created_bufs, buf)
      end
      return out, is_err, buf
    end

    local function run(command)
      return (exec_sync({ name = "run_command", arguments = { command = command } }, { cwd = tmp_dir, auto_approve = true }))
    end

    it("saves approved edits so run_command and grep see them", function()
      local path = write_disk("s.lua", { "old", "z" })
      local out, is_err, buf = edit("s.lua", 1, 1, "new")
      assert_eq(is_err, false)
      assert_match(out, "Saved to disk")
      assert_eq(vim.fn.readfile(path), { "new", "z" })
      assert_eq(vim.bo[buf].modified, false)
      assert_match(run("cat s.lua"), "new")
      assert_match((exec_sync({ name = "grep", arguments = { pattern = "new" } }, { cwd = tmp_dir })), "s%.lua:1:new")
    end)

    it("saves a staged edit only once the user accepts it", function()
      local path = write_disk("ask.lua", { "old" })
      local _, _, buf = edit("ask.lua", 1, 1, "new", { auto_approve = false })
      assert_eq(vim.fn.readfile(path), { "old" })
      local out = run("cat ask.lua")
      assert_match(out, "old")
      assert_match(out, "ask%.lua %(edit awaiting review%)")
      diff.accept(buf)
      assert_eq(vim.fn.readfile(path), { "new" })
    end)

    it("creates new files, including parent directories, without a stray blank line", function()
      local out = edit("sub/dir/new.lua", 1, 0, "one\ntwo\n")
      assert_match(out, "Saved to disk")
      assert_eq(vim.fn.readfile(tmp_dir .. "/sub/dir/new.lua"), { "one", "two" })
    end)

    it("does not save over the user's own unsaved changes, and says so", function()
      local path = write_disk("mine.lua", { "a", "b" })
      vim.cmd("silent edit " .. path)
      vim.api.nvim_buf_set_lines(0, 0, 0, false, { "user" })
      local out = edit("mine.lua", 3, 3, "B")
      assert_match(out, "Not saved to disk: the buffer also has other unsaved changes")
      assert_eq(vim.fn.readfile(path), { "a", "b" })
      assert_match(run("cat mine.lua"), "unsaved changes in the editor: mine%.lua")
    end)

    it("does not overwrite a file that changed on disk during review", function()
      local path = write_disk("race.lua", { "a" })
      local _, _, buf = edit("race.lua", 1, 1, "agent", { auto_approve = false })
      vim.fn.writefile({ "someone else" }, path)
      diff.accept(buf)
      assert_eq(vim.fn.readfile(path), { "someone else" })
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "agent" })
    end)

    it("does not overwrite a same-size replacement with preserved timestamp during review", function()
      local uv = vim.uv or vim.loop
      local path = write_disk("race_same_stamp.lua", { "aaa" })
      assert_truthy(uv.fs_utime(path, 1700000000, 1700000000))
      local before_st = assert(uv.fs_stat(path))

      local _, _, buf = edit("race_same_stamp.lua", 1, 1, "agent", { auto_approve = false })
      vim.fn.writefile({ "bbb" }, path)
      assert_truthy(uv.fs_utime(path, before_st.atime.sec, before_st.mtime.sec))
      local after_st = assert(uv.fs_stat(path))
      assert_eq(after_st.mtime.sec, before_st.mtime.sec)
      assert_eq(after_st.mtime.nsec, before_st.mtime.nsec)
      assert_eq(after_st.size, before_st.size)

      diff.accept(buf)
      assert_eq(vim.fn.readfile(path), { "bbb" })
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "agent" })
      assert_eq(vim.bo[buf].modified, true)
    end)

    it("does not overwrite a same-size replacement with preserved timestamp on retry of unsaved edits", function()
      local uv = vim.uv or vim.loop
      config.setup({ state_file = false, agent = { auto_save = false } })
      local path = write_disk("retry_same_stamp.lua", { "aaa", "bbb" })
      assert_truthy(uv.fs_utime(path, 1700000000, 1700000000))
      local before_st = assert(uv.fs_stat(path))

      edit("retry_same_stamp.lua", 1, 1, "AAA")
      vim.fn.writefile({ "xxx", "bbb" }, path)
      assert_truthy(uv.fs_utime(path, 1700000000, 1700000000))
      local after_st = assert(uv.fs_stat(path))
      assert_eq(after_st.mtime.sec, before_st.mtime.sec)
      assert_eq(after_st.mtime.nsec, before_st.mtime.nsec)
      assert_eq(after_st.size, before_st.size)

      config.setup({ state_file = false })
      local out = edit("retry_same_stamp.lua", 2, 2, "BBB")
      assert_match(out, "Not saved to disk: the file on disk differs from what the buffer was loaded from")
      assert_eq(vim.fn.readfile(path), { "xxx", "bbb" })
    end)

    it("distinguishes NUL and \\1 bytes in same-size replacements with preserved timestamp", function()
      local uv = vim.uv or vim.loop
      local path = tmp_dir .. "/race_nul.bin"
      local function write_bytes(bytes)
        local fd = assert(uv.fs_open(path, "w", tonumber("644", 8)))
        assert(uv.fs_write(fd, bytes, 0))
        assert(uv.fs_close(fd))
      end
      local function read_bytes()
        local fd = assert(uv.fs_open(path, "r", tonumber("666", 8)))
        local fst = assert(uv.fs_fstat(fd))
        local data = assert(uv.fs_read(fd, fst.size, 0))
        assert(uv.fs_close(fd))
        return data
      end

      write_bytes("a\0b\n")
      assert_truthy(uv.fs_utime(path, 1700000000, 1700000000))
      local before_st = assert(uv.fs_stat(path))

      local _, _, buf = edit("race_nul.bin", 1, 1, "agent", { auto_approve = false })
      write_bytes("a\1b\n")
      assert_truthy(uv.fs_utime(path, 1700000000, 1700000000))
      local after_st = assert(uv.fs_stat(path))
      assert_eq(after_st.mtime.sec, before_st.mtime.sec)
      assert_eq(after_st.mtime.nsec, before_st.mtime.nsec)
      assert_eq(after_st.size, before_st.size)

      diff.accept(buf)
      assert_eq(read_bytes(), "a\1b\n")
    end)

    it("respects agent.auto_save = false", function()
      config.setup({ state_file = false, agent = { auto_save = false } })
      local path = write_disk("off.lua", { "a" })
      assert_match(edit("off.lua", 1, 1, "b"), "Not saved to disk: agent%.auto_save is off")
      assert_eq(vim.fn.readfile(path), { "a" })
    end)

    it("tells the agent to re-read when an on-save hook reformats the file", function()
      write_disk("fmt.lua", { "a" })
      local id = vim.api.nvim_create_autocmd("BufWritePre", {
        pattern = "*fmt.lua",
        callback = function()
          vim.api.nvim_buf_set_lines(0, 0, 0, false, { "-- header" })
        end,
      })
      local out = edit("fmt.lua", 1, 1, "b")
      vim.api.nvim_del_autocmd(id)
      assert_match(out, "read the file again")
    end)

    it("notices when an on-save hook rewrites the file behind the buffer", function()
      local path = write_disk("ext.lua", { "a", "", "", "b" })
      local id = vim.api.nvim_create_autocmd("BufWritePost", {
        pattern = "*ext.lua",
        callback = function()
          vim.fn.writefile({ "A", "", "b" }, path)
        end,
      })
      local out, _, buf = edit("ext.lua", 1, 1, "A")
      vim.api.nvim_del_autocmd(id)
      assert_match(out, "read the file again")
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "A", "", "b" })
    end)

    it("reports a save as done when only a later hook failed", function()
      local path = write_disk("hook.lua", { "a" })
      local id = vim.api.nvim_create_autocmd("BufWritePost", { pattern = "*hook.lua", command = "NoSuchCommand" })
      local out = edit("hook.lua", 1, 1, "b")
      vim.api.nvim_del_autocmd(id)
      assert_eq(vim.fn.readfile(path), { "b" })
      assert_match(out, "Saved to disk%. An on%-save hook failed: E492")
      assert_nil(out:find("traceback", 1, true))
    end)

    it("refuses an edit whose line numbers predate a change on disk", function()
      local path = write_disk("moved.lua", { "one", "two" })
      edit("moved.lua", 1, 1, "ONE")
      vim.fn.writefile({ "header", "ONE", "two" }, path)
      local out, is_err = edit("moved.lua", 2, 2, "TWO")
      assert_eq(is_err, true)
      assert_match(out, "changed on disk")
      assert_eq(vim.fn.readfile(path), { "header", "ONE", "two" })
      assert_match(edit("moved.lua", 3, 3, "TWO"), "Saved to disk")
    end)

    it("reads a file created after its empty buffer was opened", function()
      vim.cmd("silent edit " .. tmp_dir .. "/late.lua")
      table.insert(created_bufs, vim.api.nvim_get_current_buf())
      run("echo created > late.lua")
      assert_match((exec_sync({ name = "read_file", arguments = { path = "late.lua" } }, { cwd = tmp_dir })), "1: created")
    end)

    it("never writes a deleted file's old text back unless the edit replaces all of it", function()
      local path = write_disk("gone.lua", { "old1", "old2" })
      edit("gone.lua", 1, 1, "old one")
      run("rm gone.lua")
      local read = exec_sync({ name = "read_file", arguments = { path = "gone.lua" } }, { cwd = tmp_dir })
      assert_match(read, "no longer exists on disk")
      local out, is_err = edit("gone.lua", 1, 0, "fresh")
      assert_eq(is_err, true)
      assert_match(out, "replace lines 1%-2")
      assert_eq(vim.fn.filereadable(path), 0)
      assert_match(edit("gone.lua", 1, 2, "fresh"), "Saved to disk")
      assert_eq(vim.fn.readfile(path), { "fresh" })
    end)

    it("does not write read-only files, and blames the right cause on the next edit too", function()
      local path = write_disk("ro.lua", { "a", "b" })
      vim.fn.setfperm(path, "r--r--r--")
      vim.o.confirm = true
      local first, second = edit("ro.lua", 1, 1, "A"), edit("ro.lua", 2, 2, "B")
      local confirm = vim.o.confirm
      vim.o.confirm = false
      assert_eq(confirm, true)
      assert_match(first, "Not saved to disk: the file is read%-only")
      assert_match(second, "Not saved to disk: the file is read%-only")
      assert_eq(vim.fn.readfile(path), { "a", "b" })
    end)

    it("saves into an empty file that was touched after it was opened", function()
      for _, name in ipairs({ "existing.py", "new.py" }) do
        if name == "existing.py" then
          write_disk(name, {})
        end
        vim.cmd("silent edit " .. tmp_dir .. "/" .. name)
        table.insert(created_bufs, vim.api.nvim_get_current_buf())
        run("sleep 0.05; touch -t 203001010000 " .. name)
        assert_match(edit(name, 1, 1, "x = 1"), "Saved to disk")
        assert_eq(vim.fn.readfile(tmp_dir .. "/" .. name), { "x = 1" })
      end
    end)

    it("keeps line endings that a command converted", function()
      for _, case in ipairs({ { "\r", "" }, { "", "\r" } }) do
        local from, to = case[1], case[2]
        local path = tmp_dir .. "/eol" .. #from .. ".txt"
        vim.fn.writefile({ "a" .. from, "b" .. from, "" }, path, "b")
        vim.cmd("silent edit " .. path)
        table.insert(created_bufs, vim.api.nvim_get_current_buf())
        vim.fn.writefile({ "a" .. to, "b" .. to, "" }, path, "b")
        assert_match(edit("eol" .. #from .. ".txt", 2, 2, "B"), "Saved to disk")
        assert_eq(vim.fn.readfile(path, "b"), { "a" .. to, "B" .. to, "" })
      end
    end)

    it("retries the save of its own earlier edit", function()
      config.setup({ state_file = false, agent = { auto_save = false } })
      local path = write_disk("retry.lua", { "a", "b" })
      edit("retry.lua", 1, 1, "A")
      config.setup({ state_file = false })
      assert_match(edit("retry.lua", 2, 2, "B"), "Saved to disk")
      assert_eq(vim.fn.readfile(path), { "A", "B" })
    end)

    it("saves mixed line endings, but not text the file's encoding cannot hold", function()
      local path = tmp_dir .. "/mixed.txt"
      vim.fn.writefile({ "a\r", "b", "" }, path, "b")
      assert_match(edit("mixed.txt", 2, 2, "B"), "Saved to disk")
      assert_eq(vim.fn.readfile(path, "b"), { "a\r", "B", "" })

      path = tmp_dir .. "/latin1.txt"
      vim.fn.writefile({ "caf\xe9", "x", "" }, path, "b")
      assert_match(edit("latin1.txt", 2, 2, "a \u{2192} b"), "characters that latin1 cannot store")
      assert_eq(vim.fn.readfile(path, "b"), { "caf\xe9", "x", "" })
    end)

    it("reloads a clean buffer that a command changed on disk before reading or editing it", function()
      local path = write_disk("gen.lua", { "a", "b" })
      edit("gen.lua", 1, 1, "A")
      run("printf 'one\\ntwo\\nthree\\n' > gen.lua")
      assert_match((exec_sync({ name = "read_file", arguments = { path = "gen.lua" } }, { cwd = tmp_dir })), "3: three")
      assert_match(edit("gen.lua", 3, 3, "THREE"), "Saved to disk")
      assert_eq(vim.fn.readfile(path), { "one", "two", "THREE" })
    end)

    it("queues a second edit to a file until the first is accepted, keeping both", function()
      local path = write_disk("two.lua", { "one", "two", "three" })
      local _, _, buf = edit("two.lua", 1, 1, "ONE", { auto_approve = false })
      local result
      tools.execute(edit_call("two.lua", 3, 3, "THREE"), { cwd = tmp_dir, auto_approve = false }, function(out, is_err)
        result = { out, is_err }
      end)
      flush_scheduled()
      assert_nil(result)
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "ONE", "two", "three" })

      diff.accept(buf)
      wait_until(function()
        return result ~= nil
      end, 1000, 5)
      assert_eq(result[2], false)
      assert_match(result[1], "Staged live edit")
      diff.accept(buf)
      assert_eq(vim.fn.readfile(path), { "ONE", "two", "THREE" })
    end)

    it("fails a queued edit when the first is rejected, and drops it when cancelled", function()
      write_disk("rej.lua", { "one", "two" })
      local _, _, buf = edit("rej.lua", 1, 1, "ONE", { auto_approve = false })
      local result
      tools.execute(edit_call("rej.lua", 2, 2, "TWO"), { cwd = tmp_dir, auto_approve = true }, function(out, is_err)
        result = { out, is_err }
      end)
      diff.reject(buf)
      wait_until(function()
        return result ~= nil
      end, 1000, 5)
      assert_eq(result[2], true)
      assert_match(result[1], "Read the file again")

      edit("rej.lua", 1, 1, "ONE", { auto_approve = false })
      local handle = tools.execute(edit_call("rej.lua", 2, 2, "TWO"), { cwd = tmp_dir, auto_approve = true }, function() end)
      handle.cancel()
      diff.accept(buf)
      flush_scheduled()
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "ONE", "two" })
    end)

    it("never discards the user's own pending inline edit", function()
      local path = write_disk("inline.lua", { "one", "two" })
      vim.cmd("silent edit " .. path)
      local buf = vim.api.nvim_get_current_buf()
      diff.start_session(buf, { start_line = 1, end_line = 1 })
      diff.update_lines(buf, { "user edit" })
      diff.finish_streaming(buf)
      local result
      tools.execute(edit_call("inline.lua", 2, 2, "TWO"), { cwd = tmp_dir, auto_approve = true }, function(out, is_err)
        result = { out, is_err }
      end)
      flush_scheduled()
      assert_nil(result)
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "user edit", "two" })
      diff.accept(buf)
      wait_until(function()
        return result ~= nil
      end, 1000, 5)
      assert_match(result[1], "Read the file again")
      table.insert(created_bufs, buf)
    end)

    it("cleans up the diff session and restores lines when another plugin's on_lines throws", function()
      local path = write_disk("on_lines.lua", { "a", "b", "c", "d" })
      vim.cmd("silent edit " .. path)
      local buf = vim.api.nvim_get_current_buf()
      table.insert(created_bufs, buf)

      local boom = true
      vim.api.nvim_buf_attach(buf, false, {
        on_lines = function()
          if boom then
            boom = false
            error("boom from another plugin")
          end
        end,
      })

      local out1, err1 = edit("on_lines.lua", 1, 1, "A1\nA2", { auto_approve = true })
      assert_eq(err1, true)
      assert_match(out1, "boom from another plugin")
      assert_eq(diff.has_session(buf), false)
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "a", "b", "c", "d" })
      assert_eq(vim.bo[buf].modified, false)

      local out2, err2 = edit("on_lines.lua", 3, 3, "C", { auto_approve = true })
      assert_eq(err2, false)
      assert_match(out2, "Saved to disk")
      assert_eq(diff.has_session(buf), false)
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "a", "b", "C", "d" })
      assert_eq(vim.fn.readfile(path), { "a", "b", "C", "d" })
    end)

    it("cleans up the diff session when a buffer becomes nomodifiable while an edit is queued", function()
      local path = write_disk("nomod.lua", { "one", "two", "three" })
      local _, _, buf = edit("nomod.lua", 1, 1, "ONE", { auto_approve = false })
      local result
      tools.execute(edit_call("nomod.lua", 2, 2, "TWO"), { cwd = tmp_dir, auto_approve = true }, function(out, is_err)
        result = { out, is_err }
      end)
      flush_scheduled()
      assert_nil(result)

      vim.bo[buf].modifiable = false
      diff.accept(buf)
      assert_eq(
        wait_until(function()
          return result ~= nil
        end, 1000, 5),
        true
      )
      assert_eq(result[2], true)
      assert_match(result[1], "Edit failed:")
      assert_eq(diff.has_session(buf), false)
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "ONE", "two", "three" })

      vim.bo[buf].modifiable = true
      local out3, err3 = edit("nomod.lua", 3, 3, "THREE", { auto_approve = true })
      assert_eq(err3, false)
      assert_match(out3, "Saved to disk")
      assert_eq(diff.has_session(buf), false)
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "ONE", "two", "THREE" })
      assert_eq(vim.fn.readfile(path), { "ONE", "two", "THREE" })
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
