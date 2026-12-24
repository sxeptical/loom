local config = require("loom.config")
local http = require("loom.http")
local ghost = require("loom.ghost")
local loom = require("loom")

describe("loom.ghost", function()
  local created_bufs = {}
  local saved_env = {}

  local function make_buf(lines, opts)
    opts = opts or {}
    local buf = vim.api.nvim_create_buf(true, false)
    table.insert(created_bufs, buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    if opts.filetype then
      vim.bo[buf].filetype = opts.filetype
    end
    if opts.buftype then
      vim.bo[buf].buftype = opts.buftype
    end
    if opts.modifiable ~= nil then
      vim.bo[buf].modifiable = opts.modifiable
    end
    return buf
  end

  local function get_extmarks(buf)
    return vim.api.nvim_buf_get_extmarks(buf, ghost.ns, 0, -1, { details = true })
  end

  before_each(function()
    saved_env.OPENCODE_API_KEY = vim.env.OPENCODE_API_KEY
    vim.env.OPENCODE_API_KEY = "test-ghost-key"
    http._transport = nil
    ghost._clear_cache()
    config.setup({ state_file = false })
    ghost.setup()
  end)

  after_each(function()
    ghost.clear()
    ghost._clear_cache()
    http._transport = nil
    for _, buf in ipairs(created_bufs) do
      if vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    created_bufs = {}
    vim.env.OPENCODE_API_KEY = saved_env.OPENCODE_API_KEY
    config.setup({ state_file = false })
  end)

  describe("_clean_completion", function()
    it("strips markdown code fences while preserving leading indentation", function()
      local fenced = "```lua\n  local x = 1\n  return x\n```"
      assert_eq(ghost._clean_completion(fenced), "  local x = 1\n  return x")

      assert_eq(ghost._clean_completion("```return 42```"), "return 42")
      -- Incomplete opening fence during streaming yields empty string
      assert_eq(ghost._clean_completion("```lua"), "")
      -- Leading spaces without fences are preserved
      assert_eq(ghost._clean_completion("    return x"), "    return x")
      -- Echoed cursor sentinel stripped
      assert_eq(ghost._clean_completion("<|cursor|> + 1"), " + 1")
    end)

    it("strips accidental prefix and suffix overlap with the current line", function()
      -- Model echoes end of prefix ("return ")
      local ctx1 = { line = "  return ", col = 9 }
      assert_eq(ghost._clean_completion("return value", ctx1), "value")

      -- Model duplicates suffix (")") when unbalanced, but keeps balanced "()"
      local ctx2 = { line = "print(x)", col = 7 }
      assert_eq(ghost._clean_completion(" + 1)", ctx2), " + 1")
      assert_eq(ghost._clean_completion(" + foo()", ctx2), " + foo()")

      -- Multi-char suffix overlap stripped
      local ctx3 = { line = "local a = ;", col = 10 }
      assert_eq(ghost._clean_completion("42;", ctx3), "42")
    end)

    it("prevents double-indentation on the first line across cases A-E", function()
      -- Case A: def foo(): (0) -> "    <|cursor|>" (4) + "    if n < 0:\n        return 0"
      local ctx_a = {
        line = "    ",
        col = 4,
        prefix = "def foo():\n    ",
      }
      assert_eq(
        ghost._clean_completion("    if n < 0:\n        return 0", ctx_a),
        "if n < 0:\n        return 0"
      )

      -- Case B: "    a = 1" (4) -> "    <|cursor|>" (4) + "    b = 2"
      local ctx_b = {
        line = "    ",
        col = 4,
        prefix = "    a = 1\n    ",
      }
      assert_eq(ghost._clean_completion("    b = 2", ctx_b), "b = 2")

      -- Case C: "    if n < 0:" (4, block opener) -> "    <|cursor|>" (4) + "        return 0" (8)
      local ctx_c = {
        line = "    ",
        col = 4,
        prefix = "    if n < 0:\n    ",
      }
      assert_eq(ghost._clean_completion("        return 0", ctx_c), "    return 0")

      -- Case D: "    if n < 0:" (4, block opener) -> "    <|cursor|>" (4) + "    return 0" (4, relative +1)
      local ctx_d = {
        line = "    ",
        col = 4,
        prefix = "    if n < 0:\n    ",
      }
      assert_eq(ghost._clean_completion("    return 0", ctx_d), "    return 0")

      -- Case E: def foo(): (0) -> "    <|cursor|>" (4) + "  return 0" (partial 2-space duplicate)
      local ctx_e = {
        line = "    ",
        col = 4,
        prefix = "def foo():\n    ",
      }
      assert_eq(ghost._clean_completion("  return 0", ctx_e), "return 0")
    end)
  end)

  describe("_take_word and _take_line", function()
    it("_take_word splits leading spaces + word, punctuation, and newlines", function()
      local c1, r1 = ghost._take_word("  foo_bar(1)\n  baz")
      assert_eq(c1, "  foo_bar")
      assert_eq(r1, "(1)\n  baz")

      local c2, r2 = ghost._take_word(r1)
      assert_eq(c2, "(")
      assert_eq(r2, "1)\n  baz")

      local c3, r3 = ghost._take_word(r2)
      assert_eq(c3, "1")
      assert_eq(r3, ")\n  baz")

      local c4, r4 = ghost._take_word(r3)
      assert_eq(c4, ")")
      assert_eq(r4, "\n  baz")

      local c5, r5 = ghost._take_word(r4)
      assert_eq(c5, "\n")
      assert_eq(r5, "  baz")

      local c6, r6 = ghost._take_word(r5)
      assert_eq(c6, "  baz")
      assert_eq(r6, "")
    end)

    it("_take_line splits multiline suggestions without leaving stray blank lines", function()
      local c1, r1 = ghost._take_line("line1\n  line2\n\n  line3")
      assert_eq(c1, "line1")
      assert_eq(r1, "\n  line2\n\n  line3")

      local c2, r2 = ghost._take_line(r1)
      assert_eq(c2, "\n  line2")
      assert_eq(r2, "\n\n  line3")

      local c3, r3 = ghost._take_line(r2)
      assert_eq(c3, "\n")
      assert_eq(r3, "\n  line3")

      local c4, r4 = ghost._take_line(r3)
      assert_eq(c4, "\n  line3")
      assert_eq(r4, "")
    end)
  end)

  describe("_render", function()
    it("renders single-line inline virt_text, multiline virt_lines, and newline-first virt_lines", function()
      local buf = make_buf({ "local x = " })

      local id1 = ghost._render(buf, 0, 10, "42")
      assert_truthy(id1)
      local marks1 = get_extmarks(buf)
      assert_eq(#marks1, 1)
      assert_eq(marks1[1][2], 0)
      assert_eq(marks1[1][3], 10)
      assert_eq(marks1[1][4].virt_text, { { "42", "LoomGhost" } })
      assert_eq(marks1[1][4].virt_text_pos, "inline")
      assert_nil(marks1[1][4].virt_lines)

      -- Multiline suggestion
      ghost._render(buf, 0, 10, "function()\n  return 1\nend")
      local marks2 = get_extmarks(buf)
      assert_eq(#marks2, 1)
      assert_eq(marks2[1][4].virt_text, { { "function()", "LoomGhost" } })
      assert_eq(marks2[1][4].virt_lines, {
        { { "  return 1", "LoomGhost" } },
        { { "end", "LoomGhost" } },
      })

      -- Newline-first suggestion (empty first line + virt_lines)
      ghost._render(buf, 0, 10, "\n  local y = 2")
      local marks3 = get_extmarks(buf)
      assert_eq(#marks3, 1)
      assert_nil(marks3[1][4].virt_text)
      assert_eq(marks3[1][4].virt_lines, {
        { { "  local y = 2", "LoomGhost" } },
      })

      -- Clearing with empty string removes extmark
      assert_nil(ghost._render(buf, 0, 10, ""))
      assert_eq(#get_extmarks(buf), 0)
    end)
  end)

  describe("_build_messages", function()
    it("includes buffer indentation style/width, current line indent, and strict newline indent rules", function()
      local msgs = ghost._build_messages({
        filepath = "/repo/fib.py",
        filetype = "python",
        indent = { style = "spaces", width = 4, unit = "    " },
        line = "    ",
        col = 4,
        line_indent = "    ",
        prefix = "def fib(n):\n    ",
        suffix = "",
      })

      assert_eq(#msgs, 2)
      assert_eq(msgs[1].role, "system")
      assert_match(msgs[1].content, "indentation style and width")
      assert_match(msgs[1].content, "column 0")

      assert_eq(msgs[2].role, "user")
      assert_match(msgs[2].content, "File: /repo/fib%.py %(python%)")
      assert_match(msgs[2].content, "Indentation: 4 spaces")
      assert_match(msgs[2].content, "Current line leading indent: 4 spaces")
      assert_match(msgs[2].content, "Do NOT repeat the leading whitespace already before")
      assert_match(msgs[2].content, "4 spaces per indent level")
      assert_match(msgs[2].content, "starts at column 0")
      assert_match(msgs[2].content, "sibling statements on following lines MUST start with 4 spaces")
      assert_match(msgs[2].content, "nested inside a block MUST start with 8 spaces")
      assert_match(msgs[2].content, "valid python code")
    end)
  end)

  describe("streaming, acceptance, dismissal, and invalidation", function()
    it("streams via mocked http._transport into extmarks and supports full accept()", function()
      local buf = make_buf({ "local sum = " }, { filetype = "lua" })
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_win_set_cursor(0, { 1, 11 })

      local captured_stdin = nil
      http._transport = function(_cmd, sys_opts, on_exit)
        captured_stdin = sys_opts.stdin
        sys_opts.stdout(nil, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n")
        sys_opts.stdout(nil, 'data: {"choices":[{"delta":{"content":"```lua\\n"}}]}\r\n\r\n')
        sys_opts.stdout(nil, 'data: {"choices":[{"delta":{"content":"a + b\\n"}}]}\r\n\r\n')
        sys_opts.stdout(nil, 'data: {"choices":[{"delta":{"content":"return sum\\n```"},"finish_reason":"stop"}]}\r\n\r\n')
        sys_opts.stdout(nil, "data: [DONE]\r\n\r\n")
        on_exit({ code = 0 })
        return { kill = function() end }
      end

      assert_eq(ghost.status(), "idle")
      local started = ghost.trigger({ row = 0, col = 12 })
      assert_eq(started, true)
      assert_eq(ghost.status(), "streaming")

      flush_scheduled()

      -- Verify FIM request used completion_model and fast defaults
      local body = vim.json.decode(parse_curl_stdin(captured_stdin).body)
      assert_eq(body.model, "deepseek-v4.1-flash-fast")
      assert_eq(body.max_tokens, 128)
      assert_eq(body.temperature, 0)
      assert_match(body.messages[2].content, "<|cursor|>")

      assert_eq(ghost.status(), "ready")
      assert_eq(ghost.has_suggestion(buf), true)
      assert_eq(ghost.get_suggestion(buf), "a + b\nreturn sum")
      local marks = get_extmarks(buf)
      assert_eq(#marks, 1)
      assert_eq(marks[1][4].virt_text, { { "a + b", "LoomGhost" } })
      assert_eq(marks[1][4].virt_lines, { { { "return sum", "LoomGhost" } } })

      -- Accept full multiline suggestion
      assert_eq(ghost.accept(), true)
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), {
        "local sum = a + b",
        "return sum",
      })
      assert_eq(ghost.has_suggestion(buf), false)
      assert_eq(#get_extmarks(buf), 0)
      assert_eq(ghost.status(), "idle")
      -- Cursor moved to line 2
      local pos = vim.api.nvim_win_get_cursor(0)
      assert_eq(pos[1], 2)
    end)

    it("accept() preserves exact 4/8-space Python indentation across multiline blocks", function()
      local buf = make_buf({
        "def fib(n):",
        "    ",
      }, { filetype = "python" })
      vim.bo[buf].expandtab = true
      vim.bo[buf].shiftwidth = 4
      vim.bo[buf].tabstop = 4
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_win_set_cursor(0, { 2, 4 })

      local completion = "if n < 0:\n        return 0\n    elif n == 1:\n        return 1"
      http._transport = {
        stream_request = function(opts)
          opts.on_sse({
            data = vim.json.encode({
              choices = {
                { delta = { content = completion }, finish_reason = "stop" },
              },
            }),
          })
          opts.on_sse({ data = "[DONE]" })
          opts.on_done({ status = 200 })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      assert_eq(ghost.trigger({ row = 1, col = 4 }), true)
      assert_eq(ghost.get_suggestion(buf), completion)
      assert_eq(ghost.accept(), true)
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), {
        "def fib(n):",
        "    if n < 0:",
        "        return 0",
        "    elif n == 1:",
        "        return 1",
      })
      assert_eq(ghost.has_suggestion(buf), false)
    end)

    it("accept() deduplicates leading indentation end-to-end for cases A-E", function()
      local cases = {
        {
          name = "Case A",
          lines = { "def foo():", "    " },
          row = 1,
          col = 4,
          raw = "    if n < 0:\n        return 0",
          expected_suggestion = "if n < 0:\n        return 0",
          expected_lines = { "def foo():", "    if n < 0:", "        return 0" },
        },
        {
          name = "Case B",
          lines = { "    a = 1", "    " },
          row = 1,
          col = 4,
          raw = "    b = 2",
          expected_suggestion = "b = 2",
          expected_lines = { "    a = 1", "    b = 2" },
        },
        {
          name = "Case C",
          lines = { "    if n < 0:", "    " },
          row = 1,
          col = 4,
          raw = "        return 0",
          expected_suggestion = "    return 0",
          expected_lines = { "    if n < 0:", "        return 0" },
        },
        {
          name = "Case D",
          lines = { "    if n < 0:", "    " },
          row = 1,
          col = 4,
          raw = "    return 0",
          expected_suggestion = "    return 0",
          expected_lines = { "    if n < 0:", "        return 0" },
        },
        {
          name = "Case E",
          lines = { "def foo():", "    " },
          row = 1,
          col = 4,
          raw = "  return 0",
          expected_suggestion = "return 0",
          expected_lines = { "def foo():", "    return 0" },
        },
      }

      for _, case in ipairs(cases) do
        ghost.clear()
        ghost._clear_cache()

        local buf = make_buf(case.lines, { filetype = "python" })
        vim.bo[buf].expandtab = true
        vim.bo[buf].shiftwidth = 4
        vim.bo[buf].tabstop = 4
        vim.api.nvim_set_current_buf(buf)
        vim.api.nvim_win_set_cursor(0, { case.row + 1, case.col })

        http._transport = {
          stream_request = function(opts)
            opts.on_sse({
              data = vim.json.encode({
                choices = {
                  { delta = { content = case.raw }, finish_reason = "stop" },
                },
              }),
            })
            opts.on_sse({ data = "[DONE]" })
            opts.on_done({ status = 200 })
            return { cancel = function() end, is_cancelled = function() return false end }
          end,
        }

        assert_eq(ghost.trigger({ row = case.row, col = case.col }), true, case.name)
        assert_eq(ghost.get_suggestion(buf), case.expected_suggestion, case.name)
        assert_eq(ghost.accept(), true, case.name)
        assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), case.expected_lines, case.name)
        assert_eq(ghost.has_suggestion(buf), false, case.name)
      end
    end)

    it("supports partial accept_word() and accept_line() updating buffer, cursor, and remaining ghost text", function()
      local buf = make_buf({ "local " }, { filetype = "lua" })
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_win_set_cursor(0, { 1, 5 })

      http._transport = {
        stream_request = function(opts)
          opts.on_sse({
            data = vim.json.encode({
              choices = {
                { delta = { content = "foo = 1\nlocal bar = 2\nreturn foo + bar" }, finish_reason = "stop" },
              },
            }),
          })
          opts.on_sse({ data = "[DONE]" })
          opts.on_done({ status = 200 })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      assert_eq(ghost.trigger({ row = 0, col = 6 }), true)
      assert_eq(ghost.get_suggestion(buf), "foo = 1\nlocal bar = 2\nreturn foo + bar")

      -- Accept first word: "foo"
      assert_eq(ghost.accept_word(), true)
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "local foo" })
      assert_eq(ghost.get_suggestion(buf), " = 1\nlocal bar = 2\nreturn foo + bar")
      local marks = get_extmarks(buf)
      assert_eq(#marks, 1)
      assert_eq(marks[1][4].virt_text, { { " = 1", "LoomGhost" } })

      -- Accept rest of first line: " = 1"
      assert_eq(ghost.accept_line(), true)
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "local foo = 1" })
      assert_eq(ghost.get_suggestion(buf), "\nlocal bar = 2\nreturn foo + bar")

      -- Accept second line: "\nlocal bar = 2"
      assert_eq(ghost.accept_line(), true)
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), {
        "local foo = 1",
        "local bar = 2",
      })
      assert_eq(ghost.get_suggestion(buf), "\nreturn foo + bar")
      assert_eq(vim.api.nvim_win_get_cursor(0)[1], 2)

      -- Accept final line: "\nreturn foo + bar"
      assert_eq(ghost.accept_line(), true)
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), {
        "local foo = 1",
        "local bar = 2",
        "return foo + bar",
      })
      assert_eq(ghost.has_suggestion(buf), false)
      assert_eq(#get_extmarks(buf), 0)
    end)

    it("dismiss() cancels active stream and clears extmarks", function()
      local buf = make_buf({ "local x = " })
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_win_set_cursor(0, { 1, 9 })

      local cancelled = false
      local saved_opts
      http._transport = {
        stream_request = function(opts)
          saved_opts = opts
          opts.on_sse({ data = '{"choices":[{"delta":{"content":"123"}}]}' })
          return {
            cancel = function()
              cancelled = true
            end,
            is_cancelled = function()
              return cancelled
            end,
          }
        end,
      }

      assert_eq(ghost.trigger({ row = 0, col = 10 }), true)
      assert_eq(ghost.get_suggestion(buf), "123")
      assert_eq(#get_extmarks(buf), 1)

      assert_eq(ghost.dismiss(), true)
      assert_eq(cancelled, true)
      assert_eq(ghost.has_suggestion(buf), false)
      assert_eq(#get_extmarks(buf), 0)

      -- Late SSE event after dismiss must be ignored
      saved_opts.on_sse({ data = '{"choices":[{"delta":{"content":"456"}}]}' })
      assert_eq(ghost.has_suggestion(buf), false)
      assert_eq(#get_extmarks(buf), 0)
    end)

    it("invalidates stale streamed tokens when changedtick changes or cursor moves", function()
      local buf = make_buf({ "line 1", "line 2" })
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_win_set_cursor(0, { 1, 5 })

      -- Case 1: changedtick changes mid-stream
      local cancelled1 = false
      local saved_opts1
      http._transport = {
        stream_request = function(opts)
          saved_opts1 = opts
          return {
            cancel = function()
              cancelled1 = true
            end,
            is_cancelled = function()
              return cancelled1
            end,
          }
        end,
      }

      assert_eq(ghost.trigger({ row = 0, col = 6 }), true)
      vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "line 1 edited" })

      saved_opts1.on_sse({ data = '{"choices":[{"delta":{"content":"stale"}}]}' })
      saved_opts1.on_done({ status = 200 })

      assert_eq(cancelled1, true)
      assert_eq(ghost.has_suggestion(buf), false)
      assert_eq(#get_extmarks(buf), 0)

      -- Case 2: cursor moves mid-stream
      local cancelled2 = false
      local saved_opts2
      http._transport = {
        stream_request = function(opts)
          saved_opts2 = opts
          return {
            cancel = function()
              cancelled2 = true
            end,
            is_cancelled = function()
              return cancelled2
            end,
          }
        end,
      }

      vim.api.nvim_win_set_cursor(0, { 1, 5 })
      assert_eq(ghost.trigger({ row = 0, col = 6 }), true)
      -- Move cursor to line 2
      vim.api.nvim_win_set_cursor(0, { 2, 0 })

      saved_opts2.on_sse({ data = '{"choices":[{"delta":{"content":"moved"}}]}' })
      saved_opts2.on_done({ status = 200 })

      assert_eq(cancelled2, true)
      assert_eq(ghost.has_suggestion(buf), false)
      assert_eq(#get_extmarks(buf), 0)
    end)

    it("skips non-normal and unmodifiable buffers and toggles via :LoomToggleGhost", function()
      local scratch = make_buf({ "help" }, { buftype = "nofile" })
      vim.api.nvim_set_current_buf(scratch)
      assert_eq(ghost.trigger(), false)

      local readonly = make_buf({ "ro" }, { modifiable = false })
      vim.api.nvim_set_current_buf(readonly)
      assert_eq(ghost.trigger(), false)

      -- :LoomToggleGhost and loom.status()
      local orig_notify = vim.notify
      vim.notify = function() end
      local ok, err = pcall(function()
        loom.setup({ state_file = false, providers = { opencode_go = { api_key = "k" } } })
        assert_eq(ghost.is_enabled(), true)
        assert_match(loom.status(), "ghost:idle")

        vim.cmd("LoomToggleGhost")
        assert_eq(ghost.is_enabled(), false)
        assert_eq(ghost.status(), "disabled")
        assert_match(loom.status(), "ghost:disabled")

        vim.cmd("LoomToggleGhost")
        assert_eq(ghost.is_enabled(), true)
        assert_eq(ghost.status(), "idle")
      end)
      vim.notify = orig_notify
      assert_truthy(ok, tostring(err))
    end)

    it("sends a stable per-buffer x-opencode-session across completions and distinct IDs across buffers", function()
      local buf_a = make_buf({ "local a = " }, { filetype = "lua" })
      local buf_b = make_buf({ "local b = " }, { filetype = "lua" })

      local captured_headers = {}
      http._transport = {
        stream_request = function(opts)
          table.insert(captured_headers, vim.deepcopy(opts.headers))
          opts.on_sse({
            data = vim.json.encode({
              choices = { { delta = { content = "1" }, finish_reason = "stop" } },
            }),
          })
          opts.on_sse({ data = "[DONE]" })
          opts.on_done({ status = 200 })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      -- First completion in buf_a
      vim.api.nvim_set_current_buf(buf_a)
      vim.api.nvim_win_set_cursor(0, { 1, 9 })
      assert_eq(ghost.trigger({ row = 0, col = 10 }), true)
      local sid_a = ghost.get_session_id(buf_a)
      assert_match(sid_a, "^ghost_%x+$")

      -- Second completion in buf_a (bypassing cache with force = true) reuses the exact same session ID
      assert_eq(ghost.trigger({ row = 0, col = 10, force = true }), true)
      assert_eq(ghost.get_session_id(buf_a), sid_a)

      -- Completion in buf_b gets a different session ID
      vim.api.nvim_set_current_buf(buf_b)
      vim.api.nvim_win_set_cursor(0, { 1, 9 })
      assert_eq(ghost.trigger({ row = 0, col = 10 }), true)
      local sid_b = ghost.get_session_id(buf_b)
      assert_match(sid_b, "^ghost_%x+$")
      assert_truthy(sid_b ~= sid_a)

      assert_eq(#captured_headers, 3)
      assert_eq(captured_headers[1]["x-opencode-session"], sid_a)
      assert_eq(captured_headers[2]["x-opencode-session"], sid_a)
      assert_eq(captured_headers[3]["x-opencode-session"], sid_b)
      assert_eq(captured_headers[1]["x-opencode-client"], "loom")
      assert_eq(captured_headers[2]["x-opencode-client"], "loom")
      assert_eq(captured_headers[3]["x-opencode-client"], "loom")
      assert_match(captured_headers[1]["x-opencode-request"], "^req_%x+$")
      assert_match(captured_headers[2]["x-opencode-request"], "^req_%x+$")
      assert_truthy(captured_headers[1]["x-opencode-request"] ~= captured_headers[2]["x-opencode-request"])

      -- Wiping buf_a cleans up its cached session ID via BufWipeout
      vim.api.nvim_buf_delete(buf_a, { force = true })
      assert_nil(ghost.get_session_id(buf_a))
      assert_eq(ghost.get_session_id(buf_b), sid_b)
    end)
  end)

  describe("speed optimizations (type-through, LRU cache, fast defaults)", function()
    it("uses fast defaults (completion_model, debounce_ms, max_tokens, temperature)", function()
      local cfg = config.get()
      assert_eq(cfg.providers.opencode_go.completion_model, "deepseek-v4.1-flash-fast")
      assert_eq(cfg.ghost.debounce_ms, 150)
      assert_eq(cfg.ghost.max_prefix_lines, 60)
      assert_eq(cfg.ghost.max_suffix_lines, 20)
      assert_eq(cfg.ghost.max_tokens, 128)

      local buf = make_buf({ "local x = " }, { filetype = "lua" })
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_win_set_cursor(0, { 1, 10 })

      local captured_body = nil
      http._transport = {
        stream_request = function(opts)
          captured_body = opts.body
          opts.on_sse({
            data = vim.json.encode({
              choices = { { delta = { content = "1" }, finish_reason = "stop" } },
            }),
          })
          opts.on_sse({ data = "[DONE]" })
          opts.on_done({ status = 200 })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      assert_eq(ghost.trigger({ row = 0, col = 10 }), true)
      assert_truthy(captured_body)
      assert_eq(captured_body.model, "deepseek-v4.1-flash-fast")
      assert_eq(captured_body.max_tokens, 128)
      assert_eq(captured_body.temperature, 0)
    end)

    it("slices ghost text instantly on matching TextChangedI type-through and cancels on mismatch", function()
      local buf = make_buf({ ";" }, { filetype = "lua" })
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_win_set_cursor(0, { 1, 0 })

      local request_count = 0
      http._transport = {
        stream_request = function(opts)
          request_count = request_count + 1
          opts.on_sse({
            data = vim.json.encode({
              choices = { { delta = { content = "return a + b" }, finish_reason = "stop" } },
            }),
          })
          opts.on_sse({ data = "[DONE]" })
          opts.on_done({ status = 200 })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      assert_eq(ghost.trigger({ row = 0, col = 0 }), true)
      assert_eq(request_count, 1)
      assert_eq(ghost.get_suggestion(buf), "return a + b")

      -- Simulate user typing "ret" (trailing ";" keeps cursor col 3 unclamped in headless normal mode)
      vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "ret;" })
      vim.api.nvim_win_set_cursor(0, { 1, 3 })
      vim.api.nvim_exec_autocmds("TextChangedI", { buffer = buf })

      assert_eq(request_count, 1)
      assert_eq(ghost.has_suggestion(buf), true)
      assert_eq(ghost.get_suggestion(buf), "urn a + b")
      local marks = get_extmarks(buf)
      assert_eq(#marks, 1)
      assert_eq(marks[1][2], 0)
      assert_eq(marks[1][3], 3)
      assert_eq(marks[1][4].virt_text, { { "urn a + b", "LoomGhost" } })

      -- Typing a non-matching character clears and cancels without keeping ghost text
      vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "retX;" })
      vim.api.nvim_win_set_cursor(0, { 1, 4 })
      vim.api.nvim_exec_autocmds("TextChangedI", { buffer = buf })

      assert_eq(ghost.has_suggestion(buf), false)
      assert_eq(#get_extmarks(buf), 0)
      assert_eq(ghost.status(), "idle")
    end)

    it("returns cached completions instantly without a second HTTP request unless opts.force = true", function()
      local buf = make_buf({ "local ans = " }, { filetype = "lua" })
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_win_set_cursor(0, { 1, 12 })

      local request_count = 0
      http._transport = {
        stream_request = function(opts)
          request_count = request_count + 1
          local reply = request_count == 1 and "42" or "99"
          opts.on_sse({
            data = vim.json.encode({
              choices = { { delta = { content = reply }, finish_reason = "stop" } },
            }),
          })
          opts.on_sse({ data = "[DONE]" })
          opts.on_done({ status = 200 })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      -- First call hits HTTP transport and populates cache
      assert_eq(ghost.trigger({ row = 0, col = 12 }), true)
      assert_eq(request_count, 1)
      assert_eq(ghost.status(), "ready")
      assert_eq(ghost.get_suggestion(buf), "42")

      -- Clear and trigger again at same (filetype, prefix, suffix) -> instant cache hit
      ghost.clear(buf)
      assert_eq(ghost.has_suggestion(buf), false)
      assert_eq(ghost.trigger({ row = 0, col = 12 }), true)
      assert_eq(request_count, 1)
      assert_eq(ghost.status(), "ready")
      assert_eq(ghost.get_suggestion(buf), "42")
      local marks = get_extmarks(buf)
      assert_eq(#marks, 1)
      assert_eq(marks[1][4].virt_text, { { "42", "LoomGhost" } })

      -- opts.force = true bypasses cache and updates the cached value
      assert_eq(ghost.trigger({ row = 0, col = 12, force = true }), true)
      assert_eq(request_count, 2)
      assert_eq(ghost.status(), "ready")
      assert_eq(ghost.get_suggestion(buf), "99")
    end)
  end)
end)
