local config = require("loom.config")
local http = require("loom.http")
local diff = require("loom.diff")
local status = require("loom.ui.status")
local loop = require("loom.agent.loop")

describe("loom.agent.loop", function()
  local tmp_dir = nil
  local created_bufs = {}
  local saved_env = {}

  local function write_disk(rel_path, lines)
    local full = tmp_dir .. "/" .. rel_path
    vim.fn.mkdir(vim.fn.fnamemodify(full, ":h"), "p")
    vim.fn.writefile(lines, full)
    return full
  end

  before_each(function()
    saved_env.OPENCODE_API_KEY = vim.env.OPENCODE_API_KEY
    vim.env.OPENCODE_API_KEY = "test-agent-key"
    http._transport = nil
    diff.clear_all()
    status.clear_all()
    config.setup({ state_file = false })
    loop.reset()
    tmp_dir = vim.fn.tempname()
    vim.fn.mkdir(tmp_dir, "p")
  end)

  after_each(function()
    loop.reset()
    diff.clear_all()
    status.clear_all()
    http._transport = nil
    for _, buf in ipairs(created_bufs) do
      if vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    created_bufs = {}
    if tmp_dir and vim.fn.isdirectory(tmp_dir) == 1 then
      vim.fn.delete(tmp_dir, "rf")
    end
    tmp_dir = nil
    vim.env.OPENCODE_API_KEY = saved_env.OPENCODE_API_KEY
    config.setup({ state_file = false })
  end)

  it("executes a multi-turn mocked SSE tool loop (read_file -> edit_buffer -> final reply) and records history", function()
    local path = write_disk("hello.lua", { "local msg = 'old'", "return msg" })

    local turn = 0
    local captured_bodies = {}
    http._transport = function(_cmd, sys_opts, on_exit)
      turn = turn + 1
      table.insert(captured_bodies, vim.json.decode(parse_curl_stdin(sys_opts.stdin).body))
      sys_opts.stdout(nil, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n")

      if turn == 1 then
        -- Turn 1: call read_file
        sys_opts.stdout(
          nil,
          "data: "
            .. vim.json.encode({
              choices = {
                {
                  delta = {
                    tool_calls = {
                      {
                        index = 0,
                        id = "call_read",
                        ["function"] = { name = "read_file", arguments = '{"path":"hello.lua"}' },
                      },
                    },
                  },
                  finish_reason = "tool_calls",
                },
              },
            })
            .. "\r\n\r\n"
        )
      elseif turn == 2 then
        -- Turn 2: call edit_buffer
        sys_opts.stdout(
          nil,
          "data: "
            .. vim.json.encode({
              choices = {
                {
                  delta = {
                    tool_calls = {
                      {
                        index = 0,
                        id = "call_edit",
                        ["function"] = {
                          name = "edit_buffer",
                          arguments = vim.json.encode({
                            path = "hello.lua",
                            start_line = 1,
                            end_line = 1,
                            new_content = "local msg = 'new'",
                          }),
                        },
                      },
                    },
                  },
                  finish_reason = "tool_calls",
                },
              },
            })
            .. "\r\n\r\n"
        )
      else
        -- Turn 3: final assistant text
        sys_opts.stdout(nil, 'data: {"choices":[{"delta":{"content":"Updated "}}]}\r\n\r\n')
        sys_opts.stdout(nil, 'data: {"choices":[{"delta":{"content":"hello.lua."},"finish_reason":"stop"}]}\r\n\r\n')
      end
      sys_opts.stdout(nil, "data: [DONE]\r\n\r\n")
      on_exit({ code = 0 })
      return { kill = function() end }
    end

    local session = loop.create_session({ cwd = tmp_dir, auto_approve = false })
    local tokens = {}
    local tool_starts = {}
    local tool_ends = {}
    local done_res = nil
    local err_res = nil

    assert_eq(session.status(), "idle")
    local ok = session.send("Update hello.lua", {
      on_token = function(t)
        table.insert(tokens, t)
      end,
      on_tool_start = function(tc)
        table.insert(tool_starts, tc.name)
      end,
      on_tool_end = function(tc, res_str, is_err)
        table.insert(tool_ends, { name = tc.name, res = res_str, is_err = is_err })
      end,
      on_done = function(res)
        done_res = res
      end,
      on_error = function(e)
        err_res = e
      end,
    })
    assert_eq(ok, true)

    -- Concurrent send while running must be rejected
    assert_eq(session.send("ignored while busy"), false)

    local completed = wait_until(function()
      return done_res ~= nil or err_res ~= nil
    end, 3000, 10)
    assert_eq(completed, true)
    assert_nil(err_res)

    assert_eq(turn, 3)
    assert_eq(session.status(), "idle")
    assert_eq(tokens, { "Updated ", "hello.lua." })
    assert_eq(tool_starts, { "read_file", "edit_buffer" })
    assert_eq(#tool_ends, 2)
    assert_eq(tool_ends[1].is_err, false)
    assert_match(tool_ends[1].res, "1: local msg = 'old'")
    assert_eq(tool_ends[2].is_err, false)
    assert_match(tool_ends[2].res, "Staged live edit on hello%.lua")
    assert_eq(done_res.content, "Updated hello.lua.")

    -- Verify staged diff on target buffer
    local buf = vim.fn.bufnr(path)
    table.insert(created_bufs, buf)
    assert_eq(diff.has_session(buf), true)
    assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "local msg = 'new'", "return msg" })

    -- Verify conversation history (user, assistant+tc, tool, assistant+tc, tool, assistant)
    local msgs = session.get_messages()
    assert_eq(#msgs, 6)
    assert_eq(msgs[1].role, "user")
    assert_eq(msgs[2].role, "assistant")
    assert_eq(msgs[2].tool_calls[1].name, "read_file")
    assert_eq(msgs[3].role, "tool")
    assert_eq(msgs[3].tool_call_id, "call_read")
    assert_eq(msgs[4].role, "assistant")
    assert_eq(msgs[4].tool_calls[1].name, "edit_buffer")
    assert_eq(msgs[5].role, "tool")
    assert_eq(msgs[5].tool_call_id, "call_edit")
    assert_eq(msgs[6].role, "assistant")
    assert_eq(msgs[6].content, "Updated hello.lua.")

    -- Verify dynamic system message included cwd on request
    assert_eq(captured_bodies[1].messages[1].role, "system")
    assert_match(captured_bodies[1].messages[1].content, vim.pesc(tmp_dir))
  end)

  it("enforces max_turns guard so infinite tool loops terminate cleanly", function()
    write_disk("loop.lua", { "x" })

    local calls = 0
    http._transport = {
      stream_request = function(opts)
        calls = calls + 1
        opts.on_sse({
          data = vim.json.encode({
            choices = {
              {
                delta = {
                  tool_calls = {
                    { index = 0, id = "c_" .. calls, ["function"] = { name = "read_file", arguments = '{"path":"loop.lua"}' } },
                  },
                },
                finish_reason = "tool_calls",
              },
            },
          }),
        })
        opts.on_sse({ data = "[DONE]" })
        opts.on_done({ status = 200 })
        return { cancel = function() end, is_cancelled = function() return false end }
      end,
    }

    local session = loop.create_session({ cwd = tmp_dir, max_turns = 2 })
    local done_called = false
    session.send("keep reading", {
      on_done = function()
        done_called = true
      end,
    })

    local finished = wait_until(function()
      return done_called
    end, 2000, 10)
    assert_eq(finished, true)
    assert_eq(calls, 2)
    assert_eq(session.status(), "idle")
  end)

  it("supports stop() cancellation mid-stream and mid-tool execution", function()
    -- 1. Cancel mid-stream
    local stream_cancelled = false
    local saved_stream_opts = nil
    http._transport = {
      stream_request = function(opts)
        saved_stream_opts = opts
        return {
          cancel = function()
            stream_cancelled = true
          end,
          is_cancelled = function()
            return stream_cancelled
          end,
        }
      end,
    }

    local session1 = loop.create_session({ cwd = tmp_dir })
    local cancel_count1 = 0
    local late_tokens = 0
    session1.send("start", {
      on_token = function()
        late_tokens = late_tokens + 1
      end,
      on_cancel = function()
        cancel_count1 = cancel_count1 + 1
      end,
    })
    assert_eq(session1.status(), "running")

    session1.stop()
    assert_eq(stream_cancelled, true)
    assert_eq(session1.status(), "idle")
    assert_eq(cancel_count1, 1)

    -- Late stream events after stop must be ignored
    saved_stream_opts.on_sse({ data = '{"choices":[{"delta":{"content":"late"}}]}' })
    saved_stream_opts.on_done({ status = 200 })
    flush_scheduled()
    assert_eq(late_tokens, 0)

    -- 2. Cancel mid-tool
    local tool_cancelled = false
    local saved_tool_cb = nil
    local custom_tools = {
      definitions = function()
        return {}
      end,
      execute = function(_tc, _opts, cb)
        saved_tool_cb = cb
        return {
          cancel = function()
            tool_cancelled = true
          end,
        }
      end,
    }

    http._transport = {
      stream_request = function(opts)
        opts.on_sse({
          data = vim.json.encode({
            choices = {
              {
                delta = {
                  tool_calls = {
                    { index = 0, id = "tc_slow", ["function"] = { name = "slow_tool", arguments = "{}" } },
                  },
                },
                finish_reason = "tool_calls",
              },
            },
          }),
        })
        opts.on_sse({ data = "[DONE]" })
        opts.on_done({ status = 200 })
        return { cancel = function() end, is_cancelled = function() return false end }
      end,
    }

    local session2 = loop.create_session({ cwd = tmp_dir, tools = custom_tools })
    local cancel_count2 = 0
    local tool_end_called = false
    session2.send("run slow tool", {
      on_tool_end = function()
        tool_end_called = true
      end,
      on_cancel = function()
        cancel_count2 = cancel_count2 + 1
      end,
    })

    assert_eq(session2.status(), "tool")
    session2.stop()
    assert_eq(tool_cancelled, true)
    assert_eq(session2.status(), "idle")
    assert_eq(cancel_count2, 1)

    -- Late tool completion callback after stop must be ignored
    saved_tool_cb("late result", false)
    flush_scheduled()
    assert_eq(tool_end_called, false)
  end)

  describe("conversation history", function()
    local bodies

    --- Mock provider: each entry of `replies` is a list of deltas for one request.
    local function mock(replies)
      bodies = {}
      http._transport = {
        stream_request = function(opts)
          table.insert(bodies, vim.deepcopy(opts.body))
          for _, delta in ipairs(replies[#bodies] or { { content = "ok" } }) do
            opts.on_sse({ data = vim.json.encode({ choices = { { delta = delta } } }) })
          end
          opts.on_sse({ data = "[DONE]" })
          opts.on_done({ status = 200 })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }
    end

    local function calls(...)
      local out = {}
      for i, id in ipairs({ ... }) do
        out[i] = { index = i - 1, id = id, ["function"] = { name = "slow_tool", arguments = "{}" } }
      end
      return { tool_calls = out }
    end

    --- Tools that finish at once, except call ids in `hang`, which never do.
    local function tools(hang)
      return {
        definitions = function()
          return { { name = "slow_tool", description = "", parameters = { type = "object", properties = {} } } }
        end,
        execute = function(tc, _, cb)
          if not hang[tc.id] then
            cb("done " .. tc.id, false)
          end
          return { cancel = function() end }
        end,
      }
    end

    local function send(session, text)
      local result
      session.send(text, {
        on_done = function(res)
          result = res
        end,
      })
      flush_scheduled()
      return result
    end

    --- Every tool call must be followed by exactly one result, in order.
    local function assert_all_answered(messages)
      for i, msg in ipairs(messages) do
        for j, tc in ipairs(msg.tool_calls or {}) do
          local reply = messages[i + j] or {}
          assert_eq({ reply.role, reply.tool_call_id }, { "tool", tc.id })
        end
      end
    end

    it("answers unfinished tool calls on stop() so the chat can continue", function()
      mock({ { calls("a", "b", "c") } })
      local session = loop.create_session({ cwd = tmp_dir, tools = tools({ b = true }) })
      send(session, "go")
      assert_eq(session.status(), "tool")
      session.stop()
      session.stop()

      assert_truthy(send(session, "next"))
      assert_all_answered(bodies[2].messages)
      local roles = vim.tbl_map(function(m)
        return m.role
      end, bodies[2].messages)
      assert_eq(roles, { "system", "user", "assistant", "tool", "tool", "tool", "user" })
      assert_eq(bodies[2].messages[4].content, "done a")
      assert_match(bodies[2].messages[5].content, "Stopped by the user")
    end)

    it("reports an invalid provider setting instead of staying busy", function()
      config.setup({
        state_file = false,
        provider = "bad",
        providers = {
          bad = { adapter = "openai", base_url = "http://localhost:1/v1", model = "m", timeout_ms = "60s" },
        },
      })
      http._transport = nil
      local session = loop.create_session({ cwd = tmp_dir, tools = tools({}) })
      local failure
      session.send("go", {
        on_error = function(err)
          failure = err
        end,
      })
      flush_scheduled()
      assert_truthy(failure)
      assert_eq(session.status(), "idle")
    end)

    it("ignores a connection error that arrives after the reply was complete", function()
      mock({ { calls("a") } })
      local stream = http._transport.stream_request
      local late_error
      http._transport.stream_request = function(opts)
        late_error = late_error or opts.on_error
        return stream(opts)
      end
      local finish_tool
      local slow = tools({})
      slow.execute = function(_, _, cb)
        finish_tool = cb
        return { cancel = function() end }
      end
      local session = loop.create_session({ cwd = tmp_dir, tools = slow })
      local failure
      session.send("go", {
        on_error = function(err)
          failure = err
        end,
      })
      late_error({ status = 200, code = 18, message = "transfer closed" })
      flush_scheduled()
      assert_eq(session.status(), "tool")
      finish_tool("done", false)
      flush_scheduled()
      assert_nil(failure)
      assert_eq(session.status(), "idle")
      assert_all_answered(bodies[2].messages)
    end)

    it("does not send one provider's reasoning to another", function()
      config.setup({
        state_file = false,
        providers = { other = { adapter = "openai", base_url = "https://other.test/v1", api_key = "k", model = "m" } },
      })
      mock({ { { reasoning_content = "private" }, calls("a") } })
      local session = loop.create_session({ cwd = tmp_dir, tools = tools({}) })
      send(session, "go")
      assert_eq(bodies[2].messages[3].reasoning_content, "private")
      config.get().provider = "other"
      send(session, "next")
      assert_nil(bodies[3].messages[3].reasoning_content)
    end)

    it("reports the turn limit and leaves the chat usable", function()
      mock({ { calls("a") }, { calls("b") } })
      local session = loop.create_session({ cwd = tmp_dir, max_turns = 2, tools = tools({}) })
      local res = send(session, "go")
      assert_eq(res.turn_limit, 2)

      res = send(session, "continue")
      assert_nil(res.turn_limit)
      assert_all_answered(bodies[3].messages)
      assert_match(bodies[3].messages[6].content, "Not executed: the limit of 2 turns")
    end)

    it("sends reasoning_content back, unless send_reasoning is false or the server used another field", function()
      local function second_request(first_delta, provider_opts)
        config.setup({ state_file = false, providers = { opencode_go = provider_opts or {} } })
        mock({ { first_delta, calls("a") } })
        send(loop.create_session({ cwd = tmp_dir, tools = tools({}) }), "go")
        return bodies[2].messages[3]
      end
      assert_eq(second_request({ reasoning_content = "because" }).reasoning_content, "because")
      assert_nil(second_request({ reasoning = "because" }).reasoning_content)
      assert_nil(second_request({ reasoning_content = "because" }, { send_reasoning = false }).reasoning_content)
      assert_eq(config.defaults.providers.openai.send_reasoning, false)
    end)

    it("does not swallow an error thrown by the caller's own callback", function()
      mock({ { { content = "hi" } } })
      local session = loop.create_session({ cwd = tmp_dir, tools = tools({}) })
      local ok, err = pcall(session.send, "go", {
        on_done = function()
          error("caller callback boom")
        end,
      })
      assert_eq(ok, false)
      assert_match(tostring(err), "caller callback boom")
      assert_eq(session.status(), "idle")
    end)
  end)

  it("sends the same x-opencode-session across tool turns and follow-ups, and rotates after reset()", function()
    write_disk("note.txt", { "hello from file" })

    local captured_headers = {}
    local call_num = 0
    http._transport = {
      stream_request = function(opts)
        call_num = call_num + 1
        table.insert(captured_headers, vim.deepcopy(opts.headers))
        if call_num == 1 then
          -- Turn 1 of message 1: invoke read_file tool
          opts.on_sse({
            data = vim.json.encode({
              choices = {
                {
                  delta = {
                    tool_calls = {
                      {
                        index = 0,
                        id = "tc_read_1",
                        ["function"] = { name = "read_file", arguments = '{"path":"note.txt"}' },
                      },
                    },
                  },
                  finish_reason = "tool_calls",
                },
              },
            }),
          })
        else
          -- Turn 2 of message 1, message 2 follow-up, and message 3 after reset
          opts.on_sse({
            data = vim.json.encode({
              choices = { { delta = { content = "reply " .. call_num }, finish_reason = "stop" } },
            }),
          })
        end
        opts.on_sse({ data = "[DONE]" })
        opts.on_done({ status = 200 })
        return { cancel = function() end, is_cancelled = function() return false end }
      end,
    }

    local session = loop.create_session({ cwd = tmp_dir })
    local initial_sid = session.get_session_id()
    assert_match(initial_sid, "^chat_%x+$")
    assert_eq(session.session_id, initial_sid)

    local done1 = false
    assert_eq(session.send("Read note.txt", {
      on_done = function()
        done1 = true
      end,
    }), true)
    assert_eq(wait_until(function()
      return done1
    end, 2000, 10), true)

    -- Follow-up message in the same conversation
    local done2 = false
    assert_eq(session.send("Follow-up question", {
      on_done = function()
        done2 = true
      end,
    }), true)
    assert_eq(wait_until(function()
      return done2
    end, 2000, 10), true)

    -- Reset must rotate to a new session ID
    session.reset()
    local rotated_sid = session.get_session_id()
    assert_match(rotated_sid, "^chat_%x+$")
    assert_eq(session.session_id, rotated_sid)
    assert_truthy(rotated_sid ~= initial_sid)

    local done3 = false
    assert_eq(session.send("Fresh conversation", {
      on_done = function()
        done3 = true
      end,
    }), true)
    assert_eq(wait_until(function()
      return done3
    end, 2000, 10), true)

    assert_eq(#captured_headers, 4)
    -- Turns 1, 2 (tool loop) and 3 (follow-up) share the exact same x-opencode-session
    assert_eq(captured_headers[1]["x-opencode-session"], initial_sid)
    assert_eq(captured_headers[2]["x-opencode-session"], initial_sid)
    assert_eq(captured_headers[3]["x-opencode-session"], initial_sid)
    -- Turn 4 after reset() uses the rotated x-opencode-session
    assert_eq(captured_headers[4]["x-opencode-session"], rotated_sid)
    assert_truthy(captured_headers[4]["x-opencode-session"] ~= captured_headers[1]["x-opencode-session"])

    -- Each request has x-opencode-client and a distinct x-opencode-request
    local seen_req_ids = {}
    for _, h in ipairs(captured_headers) do
      assert_eq(h["x-opencode-client"], "loom")
      assert_match(h["x-opencode-request"], "^req_%x+$")
      assert_nil(seen_req_ids[h["x-opencode-request"]])
      seen_req_ids[h["x-opencode-request"]] = true
    end
  end)

  it("auto-detects project root, injects active file and open buffer context, and runs tools in detected root when opts.cwd is omitted", function()
    local uv = vim.uv or vim.loop
    local orig_cwd = vim.fn.getcwd()
    local other_cwd = vim.fn.tempname()
    vim.fn.mkdir(other_cwd, "p")

    local function canon(p)
      local norm = vim.fs.normalize(p):gsub("/+$", "")
      local real = uv.fs_realpath(norm)
      return real and vim.fs.normalize(real):gsub("/+$", "") or norm
    end

    local ok_test, test_err = pcall(function()
      -- Create a temp project with .git marker inside tmp_dir
      vim.fn.mkdir(tmp_dir .. "/.git", "p")
      local main_path = write_disk("src/main.lua", {
        "local M = {}",
        "M.value = 1",
        "return M",
      })
      local helper_path = write_disk("src/helper.lua", {
        "return function(x) return x + 1 end",
      })

      -- Change Neovim's cwd to a completely different directory
      vim.fn.chdir(other_cwd)

      -- Open helper buffer first (listed normal buffer)
      local helper_buf = vim.api.nvim_create_buf(true, false)
      table.insert(created_bufs, helper_buf)
      vim.api.nvim_buf_set_name(helper_buf, helper_path)
      vim.api.nvim_buf_set_lines(helper_buf, 0, -1, false, { "return function(x) return x + 1 end" })
      vim.bo[helper_buf].filetype = "lua"

      -- Open active main buffer and place cursor at line 2
      local main_buf = vim.api.nvim_create_buf(true, false)
      table.insert(created_bufs, main_buf)
      vim.api.nvim_buf_set_name(main_buf, main_path)
      vim.api.nvim_buf_set_lines(main_buf, 0, -1, false, {
        "local M = {}",
        "M.value = 1",
        "return M",
      })
      vim.bo[main_buf].filetype = "lua"
      vim.api.nvim_set_current_buf(main_buf)
      vim.api.nvim_win_set_cursor(0, { 2, 0 })

      local turn = 0
      local captured_bodies = {}
      http._transport = function(_cmd, sys_opts, on_exit)
        turn = turn + 1
        table.insert(captured_bodies, vim.json.decode(parse_curl_stdin(sys_opts.stdin).body))
        sys_opts.stdout(nil, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n")

        if turn == 1 then
          -- Turn 1: list_files in detected workspace root
          sys_opts.stdout(
            nil,
            "data: "
              .. vim.json.encode({
                choices = {
                  {
                    delta = {
                      tool_calls = {
                        {
                          index = 0,
                          id = "call_list",
                          ["function"] = { name = "list_files", arguments = "{}" },
                        },
                      },
                    },
                    finish_reason = "tool_calls",
                  },
                },
              })
              .. "\r\n\r\n"
          )
        elseif turn == 2 then
          -- Turn 2: read_file relative to detected root
          sys_opts.stdout(
            nil,
            "data: "
              .. vim.json.encode({
                choices = {
                  {
                    delta = {
                      tool_calls = {
                        {
                          index = 0,
                          id = "call_read",
                          ["function"] = { name = "read_file", arguments = '{"path":"src/main.lua"}' },
                        },
                      },
                    },
                    finish_reason = "tool_calls",
                  },
                },
              })
              .. "\r\n\r\n"
          )
        elseif turn == 3 then
          -- Turn 3: edit_buffer relative to detected root
          sys_opts.stdout(
            nil,
            "data: "
              .. vim.json.encode({
                choices = {
                  {
                    delta = {
                      tool_calls = {
                        {
                          index = 0,
                          id = "call_edit",
                          ["function"] = {
                            name = "edit_buffer",
                            arguments = vim.json.encode({
                              path = "src/main.lua",
                              start_line = 2,
                              end_line = 2,
                              new_content = "M.value = 42",
                            }),
                          },
                        },
                      },
                    },
                    finish_reason = "tool_calls",
                  },
                },
              })
              .. "\r\n\r\n"
          )
        else
          sys_opts.stdout(nil, 'data: {"choices":[{"delta":{"content":"Done."},"finish_reason":"stop"}]}\r\n\r\n')
        end
        sys_opts.stdout(nil, "data: [DONE]\r\n\r\n")
        on_exit({ code = 0 })
        return { kill = function() end }
      end

      -- Notice: opts.cwd is NOT passed!
      local session = loop.create_session({ auto_approve = false })
      local tool_ends = {}
      local done_res = nil
      local err_res = nil

      assert_eq(session.send("Update M.value to 42", {
        on_tool_end = function(tc, res_str, is_err)
          table.insert(tool_ends, { name = tc.name, res = res_str, is_err = is_err })
        end,
        on_done = function(res)
          done_res = res
        end,
        on_error = function(e)
          err_res = e
        end,
      }), true)

      local completed = wait_until(function()
        return done_res ~= nil or err_res ~= nil
      end, 3000, 10)
      assert_eq(completed, true)
      assert_nil(err_res)
      assert_eq(turn, 4)

      -- Inspect system prompt sent to provider
      local sys_msg = captured_bodies[1].messages[1]
      assert_eq(sys_msg.role, "system")
      local root_in_prompt = sys_msg.content:match("Workspace root: ([^\n]+)")
      assert_truthy(root_in_prompt)
      assert_eq(canon(root_in_prompt), canon(tmp_dir))
      assert_match(sys_msg.content, "Active file: src/main%.lua")
      assert_match(sys_msg.content, "lua")
      assert_match(sys_msg.content, "L2")
      assert_match(sys_msg.content, "Other open buffers:")
      assert_match(sys_msg.content, "src/helper%.lua")

      -- Verify all 3 tools operated inside the detected project root
      assert_eq(#tool_ends, 3)
      assert_eq(tool_ends[1].name, "list_files")
      assert_eq(tool_ends[1].is_err, false)
      assert_match(tool_ends[1].res, "src/main%.lua")
      assert_match(tool_ends[1].res, "src/helper%.lua")

      assert_eq(tool_ends[2].name, "read_file")
      assert_eq(tool_ends[2].is_err, false)
      assert_match(tool_ends[2].res, "2: M%.value = 1")

      assert_eq(tool_ends[3].name, "edit_buffer")
      assert_eq(tool_ends[3].is_err, false)
      assert_match(tool_ends[3].res, "Staged live edit on src/main%.lua")
      assert_eq(diff.has_session(main_buf), true)
      assert_eq(vim.api.nvim_buf_get_lines(main_buf, 0, -1, false), {
        "local M = {}",
        "M.value = 42",
        "return M",
      })
    end)

    vim.fn.chdir(orig_cwd)
    if vim.fn.isdirectory(other_cwd) == 1 then
      vim.fn.delete(other_cwd, "rf")
    end
    if not ok_test then
      error(test_err)
    end
  end)

  it("preserves explicit opts.cwd even when an editor buffer from another project is active", function()
    local other_proj = vim.fn.tempname()
    vim.fn.mkdir(other_proj .. "/.git", "p")

    local ok_test, test_err = pcall(function()
      -- Write a file in explicit cwd (tmp_dir)
      write_disk("explicit_only.txt", { "from explicit cwd" })

      -- Open a buffer in other_proj
      local other_file = other_proj .. "/elsewhere.lua"
      vim.fn.writefile({ "return 'other'" }, other_file)
      local other_buf = vim.api.nvim_create_buf(true, false)
      table.insert(created_bufs, other_buf)
      vim.api.nvim_buf_set_name(other_buf, other_file)
      vim.api.nvim_buf_set_lines(other_buf, 0, -1, false, { "return 'other'" })
      vim.bo[other_buf].filetype = "lua"
      vim.api.nvim_set_current_buf(other_buf)

      local turn = 0
      local captured_bodies = {}
      http._transport = function(_cmd, sys_opts, on_exit)
        turn = turn + 1
        table.insert(captured_bodies, vim.json.decode(parse_curl_stdin(sys_opts.stdin).body))
        sys_opts.stdout(nil, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n")
        if turn == 1 then
          sys_opts.stdout(
            nil,
            "data: "
              .. vim.json.encode({
                choices = {
                  {
                    delta = {
                      tool_calls = {
                        {
                          index = 0,
                          id = "call_read_explicit",
                          ["function"] = { name = "read_file", arguments = '{"path":"explicit_only.txt"}' },
                        },
                      },
                    },
                    finish_reason = "tool_calls",
                  },
                },
              })
              .. "\r\n\r\n"
          )
        else
          sys_opts.stdout(nil, 'data: {"choices":[{"delta":{"content":"Read explicit."},"finish_reason":"stop"}]}\r\n\r\n')
        end
        sys_opts.stdout(nil, "data: [DONE]\r\n\r\n")
        on_exit({ code = 0 })
        return { kill = function() end }
      end

      local session = loop.create_session({ cwd = tmp_dir })
      local tool_ends = {}
      local done_res = nil
      assert_eq(session.send("Read explicit_only.txt", {
        on_tool_end = function(tc, res_str, is_err)
          table.insert(tool_ends, { name = tc.name, res = res_str, is_err = is_err })
        end,
        on_done = function(res)
          done_res = res
        end,
      }), true)

      assert_eq(wait_until(function()
        return done_res ~= nil
      end, 3000, 10), true)

      local sys_msg = captured_bodies[1].messages[1]
      assert_eq(sys_msg.role, "system")
      assert_match(sys_msg.content, "Workspace root: " .. vim.pesc(tmp_dir))
      assert_eq(#tool_ends, 1)
      assert_eq(tool_ends[1].is_err, false)
      assert_match(tool_ends[1].res, "1: from explicit cwd")
    end)

    if vim.fn.isdirectory(other_proj) == 1 then
      vim.fn.delete(other_proj, "rf")
    end
    if not ok_test then
      error(test_err)
    end
  end)
end)
