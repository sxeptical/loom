local config = require("loom.config")
local http = require("loom.http")
local diff = require("loom.diff")
local inline_edit = require("loom.inline_edit")
local status = require("loom.ui.status")
local loom = require("loom")

describe("loom.inline_edit", function()
  local created_bufs = {}
  local saved_env = {}
  local diag_ns = vim.api.nvim_create_namespace("loom_inline_edit_spec_diags")

  local function make_buf(lines, opts)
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

  before_each(function()
    saved_env.OPENCODE_API_KEY = vim.env.OPENCODE_API_KEY
    vim.env.OPENCODE_API_KEY = "test-edit-key"
    http._transport = nil
    diff.clear_all()
    status.clear_all()
    config.setup({ state_file = false })
    loom.setup({ state_file = false })
  end)

  after_each(function()
    diff.clear_all()
    status.clear_all()
    http._transport = nil
    for _, buf in ipairs(created_bufs) do
      if vim.api.nvim_buf_is_valid(buf) then
        vim.diagnostic.reset(diag_ns, buf)
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    created_bufs = {}
    vim.env.OPENCODE_API_KEY = saved_env.OPENCODE_API_KEY
    config.setup({ state_file = false })
  end)

  describe("_strip_code_fences", function()
    it("strips complete and mid-stream markdown fences while preserving real indentation", function()
      assert_eq(inline_edit._strip_code_fences("```lua"), "")
      assert_eq(inline_edit._strip_code_fences("```lua\n  local x = 1"), "  local x = 1")
      assert_eq(
        inline_edit._strip_code_fences("```lua\n  local x = 1\n  return x\n```"),
        "  local x = 1\n  return x"
      )
      assert_eq(inline_edit._strip_code_fences("```local y = 2```"), "local y = 2")
      assert_eq(inline_edit._strip_code_fences("    indented()\n    next_line()"), "    indented()\n    next_line()")
    end)
  end)

  describe("_build_messages", function()
    it("includes filepath, filetype, before/selected/after context, LSP diagnostics, and refine context", function()
      local msgs = inline_edit._build_messages({
        filepath = "/repo/app.lua",
        filetype = "lua",
        start_line = 3,
        end_line = 4,
        before = "local M = {}",
        selected = "function M.add(a, b)\n  return a - b\nend",
        after = "return M",
        diagnostics = {
          { lnum = 4, col = 3, severity = "WARN", source = "lua_ls", message = "suspicious subtraction" },
        },
      }, "Fix the bug", {
        previous_prompt = "Make add work",
        previous_code = "function M.add(a, b)\n  return a * b\nend",
      })

      assert_eq(#msgs, 2)
      assert_eq(msgs[1].role, "system")
      assert_match(msgs[1].content, "ONLY the exact replacement code")
      assert_eq(msgs[2].role, "user")
      assert_match(msgs[2].content, "File: /repo/app%.lua %(lua%)")
      assert_match(msgs[2].content, "Target lines: L3%-L4")
      assert_match(msgs[2].content, "Context before:\nlocal M = {}")
      assert_match(msgs[2].content, "Selected code to replace:")
      assert_match(msgs[2].content, "Context after:\nreturn M")
      assert_match(msgs[2].content, "LSP Diagnostics:")
      assert_match(msgs[2].content, "suspicious subtraction")
      assert_match(msgs[2].content, "Previous instruction:\nMake add work")
      assert_match(msgs[2].content, "Previous proposed code:")
      assert_match(msgs[2].content, "Instruction:\nFix the bug")
    end)

    it("includes buffer indentation style and width when ctx.indent is present", function()
      local py_msgs = inline_edit._build_messages({
        filepath = "/repo/app.py",
        filetype = "python",
        indent = { style = "spaces", width = 4, unit = "    " },
        start_line = 2,
        end_line = 3,
        before = "def f(n):",
        selected = "    pass",
        after = "",
      }, "Implement")
      assert_match(py_msgs[2].content, "Indentation: 4 spaces")

      local go_msgs = inline_edit._build_messages({
        filepath = "/repo/main.go",
        filetype = "go",
        indent = { style = "tabs", width = 4, unit = "\t" },
        start_line = 2,
        end_line = 3,
        before = "func f() {",
        selected = "\treturn",
        after = "}",
      }, "Implement")
      assert_match(go_msgs[2].content, "Indentation: tabs %(width 4%)")
    end)
  end)

  describe("live streaming, review, rollback, refine, and :LoomEdit command", function()
    it("streams SSE edits live into the buffer via http._transport, updates loom.status(), and supports accept/reject", function()
      local buf = make_buf({
        "local function calc(a, b)",
        "  return a - b",
        "end",
      }, { filetype = "lua", name = "/tmp/loom_inline_edit_live.lua" })
      vim.api.nvim_set_current_buf(buf)

      vim.diagnostic.set(diag_ns, buf, {
        { lnum = 1, col = 9, severity = vim.diagnostic.severity.ERROR, source = "test_lsp", message = "wrong op" },
      })

      local captured_stdin = nil
      http._transport = function(_cmd, sys_opts, on_exit)
        captured_stdin = sys_opts.stdin
        sys_opts.stdout(nil, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n")
        sys_opts.stdout(nil, 'data: {"choices":[{"delta":{"content":"```lua\\n"}}]}\r\n\r\n')
        sys_opts.stdout(nil, 'data: {"choices":[{"delta":{"content":"  local res = a + b\\n"}}]}\r\n\r\n')
        sys_opts.stdout(nil, 'data: {"choices":[{"delta":{"content":"  return res\\n```"},"finish_reason":"stop"}]}\r\n\r\n')
        sys_opts.stdout(nil, "data: [DONE]\r\n\r\n")
        on_exit({ code = 0 })
        return { kill = function() end }
      end

      assert_eq(inline_edit.status(buf), "idle")
      local session = inline_edit.run({
        bufnr = buf,
        start_line = 2,
        end_line = 2,
        prompt = "sum instead of subtract",
      })
      assert_truthy(session)
      assert_eq(inline_edit.status(buf), "streaming")
      assert_match(loom.status(), "edit:streaming")

      flush_scheduled()

      -- Verify LSP diagnostic made it into the request payload
      local body = vim.json.decode(parse_curl_stdin(captured_stdin).body)
      assert_eq(body.model, "deepseek-v4.1-flash")
      assert_match(body.messages[2].content, "wrong op")

      assert_eq(inline_edit.status(buf), "review")
      assert_match(loom.status(), "edit:review")
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), {
        "local function calc(a, b)",
        "  local res = a + b",
        "  return res",
        "end",
      })

      -- Accept via :LoomAccept keeps edits and returns status to idle
      vim.cmd("LoomAccept")
      assert_eq(inline_edit.status(buf), "idle")
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), {
        "local function calc(a, b)",
        "  local res = a + b",
        "  return res",
        "end",
      })
    end)

    it("rolls back original lines and clears status badge on stream error", function()
      local buf = make_buf({ "keep_a", "orig_line", "keep_b" }, { filetype = "lua" })
      vim.api.nvim_set_current_buf(buf)

      local orig_notify = vim.notify
      local err_notices = {}
      vim.notify = function(msg, level)
        table.insert(err_notices, { msg = msg, level = level })
      end

      http._transport = {
        stream_request = function(opts)
          -- Emit a partial token that modifies the buffer, then fail
          opts.on_sse({ data = '{"choices":[{"delta":{"content":"corrupted_partial"}}]}' })
          opts.on_error({ status = 500, message = "upstream 500" })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      inline_edit.run({
        bufnr = buf,
        start_line = 2,
        end_line = 2,
        prompt = "rewrite",
      })

      vim.notify = orig_notify

      assert_eq(inline_edit.status(buf), "idle")
      assert_eq(diff.has_session(buf), false)
      assert_nil(status.get(buf))
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "keep_a", "orig_line", "keep_b" })
      assert_truthy(#err_notices >= 1)
      assert_match(err_notices[1].msg, "upstream 500")
    end)

    it("does not refine unrelated lines when the edit can no longer be located", function()
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "top", "old", "bot" })
      local original_run = inline_edit.run
      local ran = false
      diff.start_session(buf, { start_line = 2, end_line = 2, prompt = "p" })
      diff.update_lines(buf, { "new=1" })
      diff.finish_streaming(buf)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "header", "top", "new = 1", "bot" })
      inline_edit.run = function()
        ran = true
      end
      local ok, err = pcall(inline_edit.refine, buf, { prompt = "again" })
      inline_edit.run = original_run
      assert_truthy(ok, err)
      assert_eq(ran, false)
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "header", "top", "new = 1", "bot" })
      vim.api.nvim_buf_delete(buf, { force = true })
    end)

    it("refines an active edit against the original baseline and passes previous prompt/code", function()
      local buf = make_buf({ "top", "old_impl()", "bot" }, { filetype = "lua" })
      vim.api.nvim_set_current_buf(buf)

      local requests = {}
      http._transport = {
        stream_request = function(opts)
          table.insert(requests, opts)
          local reply = #requests == 1 and "first_try()" or "refined_impl()"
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

      inline_edit.run({ bufnr = buf, start_line = 2, end_line = 2, prompt = "improve it" })
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "top", "first_try()", "bot" })

      -- Refine with follow-up prompt (programmatic prompt option)
      inline_edit.refine(buf, { prompt = "make it cleaner" })
      assert_eq(#requests, 2)
      assert_match(requests[2].body.messages[2].content, "Selected code to replace:\nold_impl%(%)")
      assert_match(requests[2].body.messages[2].content, "Previous instruction:\nimprove it")
      assert_match(requests[2].body.messages[2].content, "Previous proposed code:\nfirst_try%(%)")
      assert_match(requests[2].body.messages[2].content, "Instruction:\nmake it cleaner")
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "top", "refined_impl()", "bot" })

      -- Rejecting after refine still restores the original baseline ("old_impl()")!
      vim.cmd("LoomReject")
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "top", "old_impl()", "bot" })
      assert_eq(inline_edit.status(buf), "idle")
    end)

    it("supports :[range]LoomEdit <prompt> command directly", function()
      local buf = make_buf({ "l1", "l2", "l3", "l4" }, { filetype = "lua" })
      vim.api.nvim_set_current_buf(buf)

      local seen_req = nil
      http._transport = {
        stream_request = function(opts)
          seen_req = opts
          opts.on_sse({
            data = vim.json.encode({
              choices = { { delta = { content = "L2_NEW\nL3_NEW" }, finish_reason = "stop" } },
            }),
          })
          opts.on_sse({ data = "[DONE]" })
          opts.on_done({ status = 200 })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      vim.cmd("2,3LoomEdit uppercase lines")
      assert_truthy(seen_req)
      assert_match(seen_req.body.messages[2].content, "Target lines: L2%-L3")
      assert_match(seen_req.body.messages[2].content, "Instruction:\nuppercase lines")
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "l1", "L2_NEW", "L3_NEW", "l4" })
      assert_eq(inline_edit.status(buf), "review")
    end)

    it("sends x-opencode-session and preserves the same ID across refine()", function()
      local buf = make_buf({ "top", "orig()", "bot" }, { filetype = "lua" })
      vim.api.nvim_set_current_buf(buf)

      local captured_headers = {}
      http._transport = {
        stream_request = function(opts)
          table.insert(captured_headers, vim.deepcopy(opts.headers))
          local reply = "v" .. #captured_headers .. "()"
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

      local session1 = inline_edit.run({
        bufnr = buf,
        start_line = 2,
        end_line = 2,
        prompt = "first edit",
      })
      assert_truthy(session1)
      assert_match(session1.session_id, "^edit_%x+$")

      -- Refine should reuse the exact same x-opencode-session ID
      local session2 = inline_edit.refine(buf, { prompt = "second pass" })
      assert_truthy(session2)
      assert_eq(session2.session_id, session1.session_id)

      -- Accept and start an unrelated new edit -> new session ID
      inline_edit.accept(buf)
      local session3 = inline_edit.run({
        bufnr = buf,
        start_line = 2,
        end_line = 2,
        prompt = "brand new edit",
      })
      assert_truthy(session3)
      assert_match(session3.session_id, "^edit_%x+$")
      assert_truthy(session3.session_id ~= session1.session_id)

      assert_eq(#captured_headers, 3)
      assert_eq(captured_headers[1]["x-opencode-session"], session1.session_id)
      assert_eq(captured_headers[2]["x-opencode-session"], session1.session_id)
      assert_eq(captured_headers[3]["x-opencode-session"], session3.session_id)
      assert_eq(captured_headers[1]["x-opencode-client"], "loom")
      assert_eq(captured_headers[2]["x-opencode-client"], "loom")
      assert_match(captured_headers[1]["x-opencode-request"], "^req_%x+$")
      assert_match(captured_headers[2]["x-opencode-request"], "^req_%x+$")
      assert_truthy(captured_headers[1]["x-opencode-request"] ~= captured_headers[2]["x-opencode-request"])
    end)

    it("highlights target lines with LoomSelection while open_prompt is open and clears on cancel and submit", function()
      local buf = make_buf({
        "local a = 1",
        "local b = 2",
        "local c = 3",
        "local d = 4",
        "local e = 5",
      }, { filetype = "lua" })
      vim.api.nvim_set_current_buf(buf)

      local hl = vim.api.nvim_get_hl(0, { name = "LoomSelection" })
      assert_eq(hl.link, "Visual")

      local ns = vim.api.nvim_get_namespaces().loom_selection
      assert_truthy(ns)

      local function get_highlighted_rows()
        local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
        local rows = {}
        for _, m in ipairs(marks) do
          assert_eq(m[4].line_hl_group, "LoomSelection")
          table.insert(rows, m[2])
        end
        return rows
      end

      -- Open floating prompt for lines 2..4 -> rows 1, 2, 3 highlighted
      local cancelled = false
      local handle_cancel = inline_edit.open_prompt({
        bufnr = buf,
        start_line = 2,
        end_line = 4,
        start_insert = false,
        on_cancel = function()
          cancelled = true
        end,
      })
      assert_truthy(handle_cancel)
      assert_eq(get_highlighted_rows(), { 1, 2, 3 })

      -- Cancel clears all LoomSelection extmarks
      handle_cancel.cancel()
      assert_eq(cancelled, true)
      assert_eq(get_highlighted_rows(), {})

      -- Open floating prompt again and submit -> clears LoomSelection extmarks and streams edit
      local seen_req = nil
      http._transport = {
        stream_request = function(opts)
          seen_req = opts
          opts.on_sse({
            data = vim.json.encode({
              choices = { { delta = { content = "local b = 20\nlocal c = 30" }, finish_reason = "stop" } },
            }),
          })
          opts.on_sse({ data = "[DONE]" })
          opts.on_done({ status = 200 })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      local handle_submit = inline_edit.open_prompt({
        bufnr = buf,
        start_line = 2,
        end_line = 3,
        default_text = "multiply by 10",
        start_insert = false,
      })
      assert_truthy(handle_submit)
      assert_eq(get_highlighted_rows(), { 1, 2 })

      handle_submit.submit()
      assert_eq(get_highlighted_rows(), {})
      assert_truthy(seen_req)
      assert_match(seen_req.body.messages[2].content, "Target lines: L2%-L3")
      assert_match(seen_req.body.messages[2].content, "Instruction:\nmultiply by 10")
      assert_eq(inline_edit.status(buf), "review")
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), {
        "local a = 1",
        "local b = 20",
        "local c = 30",
        "local d = 4",
        "local e = 5",
      })
    end)

    it("supports :[range]LoomComplete via inline_edit and preserves :LoomComplete without range for ghost", function()
      local buf = make_buf({
        "local M = {}",
        "-- TODO: implement add(a, b)",
        "function M.add(a, b)",
        "end",
        "return M",
      }, { filetype = "lua" })
      vim.api.nvim_set_current_buf(buf)

      local seen_req = nil
      http._transport = {
        stream_request = function(opts)
          seen_req = opts
          opts.on_sse({
            data = vim.json.encode({
              choices = {
                {
                  delta = { content = "function M.add(a, b)\n  return a + b\nend" },
                  finish_reason = "stop",
                },
              },
            }),
          })
          opts.on_sse({ data = "[DONE]" })
          opts.on_done({ status = 200 })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      -- With a range, :2,4LoomComplete runs inline_edit on lines 2-4 with a completion prompt
      vim.cmd("2,4LoomComplete")
      assert_truthy(seen_req)
      assert_match(seen_req.body.messages[2].content, "Target lines: L2%-L4")
      assert_match(seen_req.body.messages[2].content, "Complete")
      assert_eq(inline_edit.status(buf), "review")
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), {
        "local M = {}",
        "function M.add(a, b)",
        "  return a + b",
        "end",
        "return M",
      })

      -- Without a range, :LoomComplete still triggers ghost.trigger({ manual = true })
      local ghost = require("loom.ghost")
      local orig_trigger = ghost.trigger
      local trigger_calls = {}
      ghost.trigger = function(opts)
        table.insert(trigger_calls, opts)
      end

      local ok, err = pcall(function()
        vim.cmd("LoomComplete")
      end)
      ghost.trigger = orig_trigger
      assert_truthy(ok, tostring(err))

      assert_eq(#trigger_calls, 1)
      assert_eq(trigger_calls[1].manual, true)
    end)
  end)
end)
