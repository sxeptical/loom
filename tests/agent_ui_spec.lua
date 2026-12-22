local config = require("loom.config")
local http = require("loom.http")
local diff = require("loom.diff")
local status = require("loom.ui.status")
local loop = require("loom.agent.loop")
local ui = require("loom.agent.ui")
local loom = require("loom")

describe("loom.agent.ui", function()
  local saved_env = {}

  local function read_transcript()
    local st = ui.get_state()
    if not st.chat_buf then
      return ""
    end
    return table.concat(vim.api.nvim_buf_get_lines(st.chat_buf, 0, -1, false), "\n")
  end

  before_each(function()
    saved_env.OPENCODE_API_KEY = vim.env.OPENCODE_API_KEY
    vim.env.OPENCODE_API_KEY = "test-agent-ui-key"
    http._transport = nil
    diff.clear_all()
    status.clear_all()
    config.setup({ state_file = false })
    loom.setup({ state_file = false })
    ui.reset()
    ui.close()
  end)

  after_each(function()
    ui.reset()
    ui.close()
    diff.clear_all()
    status.clear_all()
    http._transport = nil
    vim.env.OPENCODE_API_KEY = saved_env.OPENCODE_API_KEY
    config.setup({ state_file = false })
  end)

  it("opens, closes, and toggles the 2-pane sidebar while preserving focus and history", function()
    local orig_win = vim.api.nvim_get_current_win()
    assert_eq(ui.is_open(), false)

    local opened = ui.open()
    assert_eq(ui.is_open(), true)
    assert_truthy(vim.api.nvim_win_is_valid(opened.chat_win))
    assert_truthy(vim.api.nvim_win_is_valid(opened.input_win))
    assert_eq(vim.bo[opened.chat_buf].filetype, "markdown")
    assert_eq(vim.bo[opened.chat_buf].modifiable, false)
    assert_eq(vim.bo[opened.input_buf].filetype, "loom-chat-input")
    assert_eq(vim.api.nvim_get_current_win(), opened.input_win)
    assert_eq(ui.get_origin_win(), orig_win)

    -- Toggle closes and restores focus to origin window
    ui.toggle()
    assert_eq(ui.is_open(), false)
    assert_eq(vim.api.nvim_get_current_win(), orig_win)

    -- :LoomChat with no args toggles open again
    vim.cmd("LoomChat")
    assert_eq(ui.is_open(), true)

    ui.close()
    assert_eq(ui.is_open(), false)
  end)

  it("streams assistant response and tool logs into transcript buffer and supports :LoomChat / :LoomChatReset", function()
    local turn = 0
    http._transport = {
      stream_request = function(opts)
        turn = turn + 1
        if turn == 1 then
          opts.on_sse({
            data = vim.json.encode({
              choices = {
                {
                  delta = {
                    tool_calls = {
                      {
                        index = 0,
                        id = "ui_tc_1",
                        ["function"] = { name = "get_diagnostics", arguments = "{}" },
                      },
                    },
                  },
                  finish_reason = "tool_calls",
                },
              },
            }),
          })
        else
          opts.on_sse({ data = '{"choices":[{"delta":{"content":"All "}}]}' })
          opts.on_sse({ data = '{"choices":[{"delta":{"content":"clear!"},"finish_reason":"stop"}]}' })
        end
        opts.on_sse({ data = "[DONE]" })
        opts.on_done({ status = 200 })
        return { cancel = function() end, is_cancelled = function() return false end }
      end,
    }

    -- Send directly via :LoomChat <prompt> (auto-opens sidebar)
    vim.cmd("LoomChat Check diagnostics")
    assert_eq(ui.is_open(), true)

    local settled = wait_until(function()
      return loop.status() == "idle" and turn == 2
    end, 2000, 10)
    assert_eq(settled, true)

    local transcript = read_transcript()
    assert_match(transcript, "## You\nCheck diagnostics")
    assert_match(transcript, "> Tool: get_diagnostics%(%) %-> No diagnostics%.")
    assert_match(transcript, "## Loom\nAll clear!")

    -- Closing preserves transcript and history
    ui.close()
    assert_eq(#loop.default().get_messages() > 0, true)
    assert_match(read_transcript(), "All clear!")

    -- :LoomChatReset clears session history and transcript buffer
    vim.cmd("LoomChatReset")
    assert_eq(#loop.default().get_messages(), 0)
    assert_eq(read_transcript(), "")
  end)

  it("renders multi-line provider errors and tool names without throwing", function()
    http._transport = {
      stream_request = function(opts)
        opts.on_error({ status = 500, message = "bad gateway\n<html>\r\n</html>" })
        return { cancel = function() end, is_cancelled = function() return false end }
      end,
    }
    assert_eq(ui.send("hi"), true)
    flush_scheduled()
    assert_match(read_transcript(), "> Error: [^\n]*bad gateway\n<html>\n</html>")

    http._transport.stream_request = function(opts)
      local call = { index = 0, id = "x", ["function"] = { name = "odd\nname", arguments = "{}" } }
      if not read_transcript():find("odd", 1, true) then
        opts.on_sse({ data = vim.json.encode({ choices = { { delta = { tool_calls = { call } } } } }) })
      end
      opts.on_done({ status = 200 })
      return { cancel = function() end, is_cancelled = function() return false end }
    end
    assert_eq(ui.send("again"), true)
    flush_scheduled()
    assert_match(read_transcript(), "> Tool: odd name%(%) %->")
    assert_eq(loop.default().status(), "idle")
  end)

  it("tells the user when the agent paused at the turn limit", function()
    config.setup({ state_file = false, agent = { max_turns = 1 } })
    http._transport = {
      stream_request = function(opts)
        local call = { index = 0, id = "x", ["function"] = { name = "list_files", arguments = "{}" } }
        opts.on_sse({ data = vim.json.encode({ choices = { { delta = { tool_calls = { call } } } } }) })
        opts.on_done({ status = 200 })
        return { cancel = function() end, is_cancelled = function() return false end }
      end,
    }
    assert_eq(ui.send("hi"), true)
    flush_scheduled()
    assert_match(read_transcript(), "Paused: reached the limit of 1 turns")
  end)

  it("reflects agent:running and agent:tool in loom.status() and stops cleanly via :LoomChatStop", function()
    local cancelled = false
    http._transport = {
      stream_request = function(_opts)
        -- Stay open in running state until stopped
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

    assert_eq(ui.send("Long running task"), true)
    assert_eq(loop.status(), "running")
    assert_match(loom.status(), "agent:running")

    -- :LoomChatStop cancels stream, appends _Stopped._, and returns status to idle
    vim.cmd("LoomChatStop")
    assert_eq(cancelled, true)
    assert_eq(loop.status(), "idle")
    assert_match(read_transcript(), "_Stopped%._")

    -- Verify loom.status() also reflects agent:tool while a tool is running
    local orig_exec = require("loom.agent.tools").execute
    local pending_cb = nil
    require("loom.agent.tools").execute = function(_tc, _opts, cb)
      pending_cb = cb
      return { cancel = function() end }
    end

    http._transport = {
      stream_request = function(opts)
        opts.on_sse({
          data = vim.json.encode({
            choices = {
              {
                delta = {
                  tool_calls = {
                    { index = 0, id = "tc_wait", ["function"] = { name = "read_file", arguments = '{"path":"x"}' } },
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

    local ok, err = pcall(function()
      assert_eq(ui.send("Trigger tool"), true)
      assert_truthy(pending_cb)
      assert_eq(loop.status(), "tool")
      assert_match(loom.status(), "agent:tool")
      ui.stop()
      assert_eq(loop.status(), "idle")
    end)

    require("loom.agent.tools").execute = orig_exec
    assert_truthy(ok, tostring(err))
  end)

  it("toggles auto-approve mode in the chat UI and applies mid-session toggles immediately in agent/loop.lua", function()
    local tmp_dir = vim.fn.tempname()
    vim.fn.mkdir(tmp_dir, "p")
    local file_path = tmp_dir .. "/mid_session.lua"
    vim.fn.writefile({ "local v = 1", "return v" }, file_path)

    local orig_confirm = vim.fn.confirm
    local confirm_calls = 0
    vim.fn.confirm = function()
      confirm_calls = confirm_calls + 1
      return 2
    end

    local ok, err = pcall(function()
      -- UI toggle appends transcript notes and updates loom.status()
      ui.open()
      assert_eq(config.is_auto_approve(), true)
      assert_match(loom.status(), "auto:on")
      assert_eq(ui.toggle_auto_approve(), false)
      assert_match(read_transcript(), "_Auto mode: OFF_")
      assert_eq(loom.status():find("auto:on", 1, true), nil)
      assert_eq(ui.toggle_auto_approve(), true)
      assert_match(read_transcript(), "_Auto mode: ON %(commands & edits auto%-approved%)_")
      assert_match(loom.status(), "auto:on")
      assert_eq(ui.toggle_auto_approve(), false)
      assert_match(read_transcript(), "_Auto mode: OFF_")
      assert_eq(loom.status():find("auto:on", 1, true), nil)

      -- Create a single agent/loop session and toggle config.set_auto_approve mid-session
      local session = loop.create_session({ cwd = tmp_dir })
      local turn = 0
      http._transport = {
        stream_request = function(opts)
          turn = turn + 1
          if turn == 1 then
            -- First prompt: auto_approve is OFF -> edit_buffer should stage diff for review
            opts.on_sse({
              data = vim.json.encode({
                choices = {
                  {
                    delta = {
                      tool_calls = {
                        {
                          index = 0,
                          id = "mid_tc_1",
                          ["function"] = {
                            name = "edit_buffer",
                            arguments = vim.json.encode({
                              path = "mid_session.lua",
                              start_line = 1,
                              end_line = 1,
                              new_content = "local v = 2",
                            }),
                          },
                        },
                      },
                    },
                    finish_reason = "tool_calls",
                  },
                },
              }),
            })
          elseif turn == 2 then
            opts.on_sse({ data = '{"choices":[{"delta":{"content":"staged"},"finish_reason":"stop"}]}' })
          elseif turn == 3 then
            -- Second prompt on SAME session after toggling auto_approve ON -> auto-accepts edit & skips confirm
            opts.on_sse({
              data = vim.json.encode({
                choices = {
                  {
                    delta = {
                      tool_calls = {
                        {
                          index = 0,
                          id = "mid_tc_2",
                          ["function"] = {
                            name = "edit_buffer",
                            arguments = vim.json.encode({
                              path = "mid_session.lua",
                              start_line = 1,
                              end_line = 1,
                              new_content = "local v = 3",
                            }),
                          },
                        },
                        {
                          index = 1,
                          id = "mid_tc_3",
                          ["function"] = {
                            name = "run_command",
                            arguments = vim.json.encode({ command = "printf 'mid_ok'" }),
                          },
                        },
                      },
                    },
                    finish_reason = "tool_calls",
                  },
                },
              }),
            })
          else
            opts.on_sse({ data = '{"choices":[{"delta":{"content":"auto_done"},"finish_reason":"stop"}]}' })
          end
          opts.on_sse({ data = "[DONE]" })
          opts.on_done({ status = 200 })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      -- Run 1 with auto_approve = false
      local run1_done = false
      local tool_results = {}
      session.send("First edit", {
        on_tool_end = function(tc, res)
          tool_results[tc.id] = res
        end,
        on_done = function()
          run1_done = true
        end,
      })
      assert_eq(wait_until(function()
        return run1_done
      end, 3000, 10), true)

      local buf = vim.fn.bufnr(file_path)
      assert_truthy(buf > 0)
      assert_eq(diff.has_session(buf), true)
      assert_match(tool_results.mid_tc_1, "Staged live edit")
      assert_eq(diff.accept(buf), true)

      -- Toggle auto_approve ON mid-session without recreating session
      config.set_auto_approve(true)

      -- Run 2 on the same session
      local run2_done = false
      session.send("Second edit and run", {
        on_tool_end = function(tc, res)
          tool_results[tc.id] = res
        end,
        on_done = function()
          run2_done = true
        end,
      })
      assert_eq(wait_until(function()
        return run2_done
      end, 3000, 10), true)

      assert_eq(diff.has_session(buf), false)
      assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "local v = 3", "return v" })
      assert_match(tool_results.mid_tc_2, "auto%-approved")
      assert_match(tool_results.mid_tc_3, "Exit code: 0")
      assert_match(tool_results.mid_tc_3, "mid_ok")
      assert_eq(confirm_calls, 0)
    end)

    vim.fn.confirm = orig_confirm
    local buf = vim.fn.bufnr(file_path)
    if buf > 0 and vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    if vim.fn.isdirectory(tmp_dir) == 1 then
      vim.fn.delete(tmp_dir, "rf")
    end
    assert_truthy(ok, tostring(err))
  end)

  describe("visual selection context and :[range]LoomChat", function()
    local created_bufs = {}
    local diag_ns = vim.api.nvim_create_namespace("loom_agent_ui_spec_diags")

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

    after_each(function()
      for _, buf in ipairs(created_bufs) do
        if vim.api.nvim_buf_is_valid(buf) then
          vim.diagnostic.reset(diag_ns, buf)
          pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end
      end
      created_bufs = {}
    end)

    it("attaches selection context (file, range, code, diagnostics) via open_with_selection, sends once, and clears pending selection", function()
      local buf = make_buf({
        "local M = {}",
        "function M.div(a, b)",
        "  return a / b",
        "end",
        "return M",
      }, { filetype = "lua", name = "/tmp/loom_visual_chat_ctx.lua" })
      vim.api.nvim_set_current_buf(buf)

      vim.diagnostic.set(diag_ns, buf, {
        {
          lnum = 2,
          col = 11,
          severity = vim.diagnostic.severity.WARN,
          source = "test_lsp",
          message = "possible divide by zero",
        },
      })

      -- Register visual-mode keymap check
      local xmap = vim.fn.maparg(config.get().agent.keymaps.toggle, "x", false, true)
      assert_truthy(type(xmap) == "table" and xmap.lhs ~= nil)

      -- Capture outgoing provider messages
      local captured_messages = {}
      http._transport = {
        stream_request = function(opts)
          table.insert(captured_messages, vim.deepcopy(opts.body.messages))
          opts.on_sse({ data = '{"choices":[{"delta":{"content":"Looks good."},"finish_reason":"stop"}]}' })
          opts.on_sse({ data = "[DONE]" })
          opts.on_done({ status = 200 })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      -- Open sidebar with selection via :2,4LoomChat (no prompt)
      vim.cmd("2,4LoomChat")
      assert_eq(ui.is_open(), true)

      local st = ui.get_state()
      assert_truthy(st.pending_selection)
      assert_eq(st.pending_selection.start_line, 2)
      assert_eq(st.pending_selection.end_line, 4)
      assert_match(read_transcript(), "_Attached selection: .*loom_visual_chat_ctx%.lua L2%-L4_")

      -- Next prompt includes selection context + diagnostics, and clears pending_selection
      assert_eq(ui.send("Guard against zero"), true)
      assert_nil(ui.get_state().pending_selection)

      local settled1 = wait_until(function()
        return loop.status() == "idle" and #captured_messages == 1
      end, 2000, 10)
      assert_eq(settled1, true)

      local expected_path = vim.pesc(vim.api.nvim_buf_get_name(buf))
      local first_user_msg = captured_messages[1][#captured_messages[1]]
      assert_eq(first_user_msg.role, "user")
      assert_match(first_user_msg.content, "File: " .. expected_path .. " %(lua%) L2%-L4")
      assert_match(first_user_msg.content, "```lua\nfunction M%.div%(a, b%)\n  return a / b\nend\n```")
      assert_match(first_user_msg.content, "LSP Diagnostics:")
      assert_match(first_user_msg.content, "possible divide by zero")
      assert_match(first_user_msg.content, "Guard against zero")

      -- Follow-up prompt must NOT re-attach the cleared selection context
      assert_eq(ui.send("Follow up question"), true)
      local settled2 = wait_until(function()
        return loop.status() == "idle" and #captured_messages == 2
      end, 2000, 10)
      assert_eq(settled2, true)

      local second_user_msg = captured_messages[2][#captured_messages[2]]
      assert_eq(second_user_msg.role, "user")
      assert_eq(second_user_msg.content, "Follow up question")

      -- ui.reset() also clears any unconsumed pending_selection
      ui.open_with_selection({ bufnr = buf, start_line = 1, end_line = 2 })
      assert_truthy(ui.get_state().pending_selection)
      ui.reset()
      assert_nil(ui.get_state().pending_selection)
    end)

    it("sends immediately with selected code on :[range]LoomChat <prompt> and preserves range-less :LoomChat", function()
      local buf = make_buf({
        "local x = 10",
        "local y = x * 2",
        "return y",
      }, { filetype = "lua", name = "/tmp/loom_visual_chat_immediate.lua" })
      vim.api.nvim_set_current_buf(buf)

      local captured_messages = {}
      http._transport = {
        stream_request = function(opts)
          table.insert(captured_messages, vim.deepcopy(opts.body.messages))
          opts.on_sse({ data = '{"choices":[{"delta":{"content":"Explained."},"finish_reason":"stop"}]}' })
          opts.on_sse({ data = "[DONE]" })
          opts.on_done({ status = 200 })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      -- :2,3LoomChat <prompt> opens sidebar and sends immediately with selection context
      vim.cmd("2,3LoomChat Explain these lines")
      assert_eq(ui.is_open(), true)
      assert_nil(ui.get_state().pending_selection)

      local settled1 = wait_until(function()
        return loop.status() == "idle" and #captured_messages == 1
      end, 2000, 10)
      assert_eq(settled1, true)

      local expected_path = vim.pesc(vim.api.nvim_buf_get_name(buf))
      local user_msg = captured_messages[1][#captured_messages[1]]
      assert_eq(user_msg.role, "user")
      assert_match(user_msg.content, "File: " .. expected_path .. " %(lua%) L2%-L3")
      assert_match(user_msg.content, "local y = x %* 2\nreturn y")
      assert_match(user_msg.content, "Explain these lines")

      -- Range-less :LoomChat still toggles closed and open without attaching selection
      vim.cmd("LoomChat")
      assert_eq(ui.is_open(), false)
      vim.cmd("LoomChat")
      assert_eq(ui.is_open(), true)
      assert_nil(ui.get_state().pending_selection)

      -- Range-less :LoomChat <prompt> sends plain prompt without selection context
      vim.cmd("LoomChat Plain question")
      local settled2 = wait_until(function()
        return loop.status() == "idle" and #captured_messages == 2
      end, 2000, 10)
      assert_eq(settled2, true)

      local plain_msg = captured_messages[2][#captured_messages[2]]
      assert_eq(plain_msg.role, "user")
      assert_eq(plain_msg.content, "Plain question")
    end)
  end)

  describe("UI polish (winbars, extmarks, spinner, focus_input)", function()
    local function get_extmarks(buf, ns_name)
      local ns = vim.api.nvim_create_namespace(ns_name)
      return vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
    end

    local function has_virt_line_text(marks, needle)
      for _, mark in ipairs(marks) do
        local details = mark[4] or {}
        if type(details.virt_lines) == "table" then
          for _, vline in ipairs(details.virt_lines) do
            local combined = {}
            for _, chunk in ipairs(vline) do
              combined[#combined + 1] = chunk[1] or ""
            end
            if table.concat(combined):find(needle, 1, true) then
              return true
            end
          end
        end
      end
      return false
    end

    local function has_virt_text(marks, needle, expected_hl)
      for _, mark in ipairs(marks) do
        local details = mark[4] or {}
        if type(details.virt_text) == "table" then
          for _, chunk in ipairs(details.virt_text) do
            if type(chunk[1]) == "string" and chunk[1]:find(needle, 1, true) then
              if not expected_hl or chunk[2] == expected_hl then
                return true
              end
            end
          end
        end
      end
      return false
    end

    local function has_line_hl(marks, hl_group)
      for _, mark in ipairs(marks) do
        local details = mark[4] or {}
        if details.line_hl_group == hl_group then
          return true
        end
      end
      return false
    end

    it("renders dynamic winbars on chat_win and input_win with mode pill updates and safe % escaping", function()
      local opened = ui.open()
      local provider = config.get_provider()

      local chat_wb = vim.wo[opened.chat_win].winbar
      local input_wb = vim.wo[opened.input_win].winbar

      assert_match(chat_wb, vim.pesc(provider.model))
      assert_match(chat_wb, "%[AUTO%]")
      assert_match(input_wb, "Prompt")
      assert_match(input_wb, "<CR> send")
      assert_match(input_wb, "q close")

      -- Toggling auto-approve updates the chat_win mode pill
      assert_eq(ui.toggle_auto_approve(), false)
      assert_match(vim.wo[opened.chat_win].winbar, "%[ASK%]")
      assert_eq(ui.toggle_auto_approve(), true)
      assert_match(vim.wo[opened.chat_win].winbar, "%[AUTO%]")

      -- :LoomAuto also refreshes the winbar
      vim.cmd("LoomAuto off")
      assert_match(vim.wo[opened.chat_win].winbar, "%[ASK%]")
      vim.cmd("LoomAuto on")
      assert_match(vim.wo[opened.chat_win].winbar, "%[AUTO%]")

      -- Safe % escaping for model names containing '%'
      local ok_set = config.set_model("model%100%test", "chat")
      assert_eq(ok_set, true)
      ui.refresh_ui()
      local escaped_wb = vim.wo[opened.chat_win].winbar
      assert_truthy(escaped_wb:find("model%%100%%test", 1, true) ~= nil)
    end)

    it("renders empty-state welcome extmark on open/reset and clears it once a message is sent", function()
      http._transport = {
        stream_request = function(opts)
          opts.on_sse({ data = '{"choices":[{"delta":{"content":"Hello!"},"finish_reason":"stop"}]}' })
          opts.on_sse({ data = "[DONE]" })
          opts.on_done({ status = 200 })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      local opened = ui.open()
      local marks_initial = get_extmarks(opened.chat_buf, "loom_chat_ui")
      assert_eq(has_virt_line_text(marks_initial, "Loom"), true)
      assert_eq(has_virt_line_text(marks_initial, "Shortcuts"), true)

      -- Sending a message clears the welcome extmark
      assert_eq(ui.send("Hi there"), true)
      assert_eq(wait_until(function()
        return loop.status() == "idle"
      end, 2000, 10), true)

      local marks_after_send = get_extmarks(opened.chat_buf, "loom_chat_ui")
      assert_eq(has_virt_line_text(marks_after_send, "Shortcuts"), false)

      -- Reset restores the welcome extmark
      ui.reset()
      local marks_after_reset = get_extmarks(opened.chat_buf, "loom_chat_ui")
      assert_eq(has_virt_line_text(marks_after_reset, "Loom"), true)
      assert_eq(has_virt_line_text(marks_after_reset, "Shortcuts"), true)
    end)

    it("renders input placeholder extmark when empty, hides on typing, and restores after submit", function()
      http._transport = {
        stream_request = function(opts)
          opts.on_sse({ data = '{"choices":[{"delta":{"content":"Done."},"finish_reason":"stop"}]}' })
          opts.on_sse({ data = "[DONE]" })
          opts.on_done({ status = 200 })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      local opened = ui.open()
      local marks_empty = get_extmarks(opened.input_buf, "loom_chat_input")
      assert_eq(has_virt_text(marks_empty, "Ask Loom", "LoomChatPlaceholder"), true)

      -- Typing text hides the placeholder extmark
      vim.api.nvim_buf_set_lines(opened.input_buf, 0, -1, false, { "Explain this" })
      vim.api.nvim_exec_autocmds("TextChanged", { buffer = opened.input_buf })
      local marks_typed = get_extmarks(opened.input_buf, "loom_chat_input")
      assert_eq(#marks_typed, 0)

      -- Submitting from input_buf clears input and restores placeholder
      assert_eq(ui.send(), true)
      assert_eq(wait_until(function()
        return loop.status() == "idle"
      end, 2000, 10), true)

      assert_eq(vim.api.nvim_buf_get_lines(opened.input_buf, 0, -1, false), { "" })
      local marks_restored = get_extmarks(opened.input_buf, "loom_chat_input")
      assert_eq(has_virt_text(marks_restored, "Ask Loom", "LoomChatPlaceholder"), true)
    end)

    it("applies panel polish window options and role/tool/divider extmark highlights", function()
      -- Highlight groups registered
      assert_truthy(next(vim.api.nvim_get_hl(0, { name = "LoomChatNormal" })) ~= nil)
      assert_truthy(next(vim.api.nvim_get_hl(0, { name = "LoomChatWinbar" })) ~= nil)
      assert_truthy(next(vim.api.nvim_get_hl(0, { name = "LoomChatUser" })) ~= nil)
      assert_truthy(next(vim.api.nvim_get_hl(0, { name = "LoomChatAssistant" })) ~= nil)
      assert_truthy(next(vim.api.nvim_get_hl(0, { name = "LoomChatToolOk" })) ~= nil)
      assert_truthy(next(vim.api.nvim_get_hl(0, { name = "LoomChatDivider" })) ~= nil)

      local opened = ui.open()
      for _, win in ipairs({ opened.chat_win, opened.input_win }) do
        assert_eq(vim.wo[win].fillchars, "eob: ")
        assert_eq(vim.wo[win].statuscolumn, " ")
        assert_match(vim.wo[win].winhighlight, "Normal:LoomChatNormal")
      end

      local turn = 0
      http._transport = {
        stream_request = function(opts)
          turn = turn + 1
          if turn == 1 then
            opts.on_sse({
              data = vim.json.encode({
                choices = {
                  {
                    delta = {
                      tool_calls = {
                        {
                          index = 0,
                          id = "polish_tc_1",
                          ["function"] = { name = "get_diagnostics", arguments = "{}" },
                        },
                      },
                    },
                    finish_reason = "tool_calls",
                  },
                },
              }),
            })
          else
            opts.on_sse({ data = '{"choices":[{"delta":{"content":"Styled reply."},"finish_reason":"stop"}]}' })
          end
          opts.on_sse({ data = "[DONE]" })
          opts.on_done({ status = 200 })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      assert_eq(ui.send("First turn"), true)
      assert_eq(wait_until(function()
        return loop.status() == "idle" and turn == 2
      end, 2000, 10), true)

      -- Second turn adds a horizontal divider above the new user header
      assert_eq(ui.send("Second turn"), true)
      assert_eq(wait_until(function()
        return loop.status() == "idle" and turn == 3
      end, 2000, 10), true)

      local marks = get_extmarks(opened.chat_buf, "loom_chat_ui")
      assert_eq(has_line_hl(marks, "LoomChatUser"), true)
      assert_eq(has_line_hl(marks, "LoomChatAssistant"), true)
      assert_eq(has_line_hl(marks, "LoomChatTool"), true)
      assert_eq(has_virt_text(marks, "✓", "LoomChatToolOk"), true)
      assert_eq(has_virt_line_text(marks, "────"), true)
    end)

    it("cleans up thinking spinner timer on completion, stop(), reset(), and close()", function()
      local active_opts = nil
      http._transport = {
        stream_request = function(opts)
          active_opts = opts
          return {
            cancel = function() end,
            is_cancelled = function()
              return false
            end,
          }
        end,
      }

      -- 1. Completion (on_done)
      assert_eq(ui.send("Check completion"), true)
      assert_eq(ui.get_state().spinner_active, true)
      local st = ui.get_state()
      assert_eq(has_virt_line_text(get_extmarks(st.chat_buf, "loom_chat_ui"), "Loom is thinking..."), true)

      active_opts.on_sse({ data = '{"choices":[{"delta":{"content":"Done"},"finish_reason":"stop"}]}' })
      active_opts.on_sse({ data = "[DONE]" })
      active_opts.on_done({ status = 200 })
      assert_eq(wait_until(function()
        return loop.status() == "idle"
      end, 2000, 10), true)
      assert_eq(ui.get_state().spinner_active, false)
      assert_eq(has_virt_line_text(get_extmarks(st.chat_buf, "loom_chat_ui"), "Loom is thinking..."), false)

      -- 2. stop()
      assert_eq(ui.send("Check stop"), true)
      assert_eq(ui.get_state().spinner_active, true)
      ui.stop()
      assert_eq(ui.get_state().spinner_active, false)

      -- 3. reset()
      assert_eq(ui.send("Check reset"), true)
      assert_eq(ui.get_state().spinner_active, true)
      ui.reset()
      assert_eq(ui.get_state().spinner_active, false)

      -- 4. close()
      assert_eq(ui.send("Check close"), true)
      assert_eq(ui.get_state().spinner_active, true)
      ui.close()
      assert_eq(ui.get_state().spinner_active, false)
      ui.stop()
    end)

    it("focuses input_win cleanly without E21 when pressing i in chat_buf or calling focus_input", function()
      local opened = ui.open()

      -- Switch focus to the read-only chat_win
      vim.api.nvim_set_current_win(opened.chat_win)
      assert_eq(vim.api.nvim_get_current_win(), opened.chat_win)
      assert_eq(vim.bo[opened.chat_buf].modifiable, false)

      -- Verify keymaps on chat_buf (insert-entry keys jump to input; A still toggles auto-approve)
      for _, key in ipairs({ "i", "a", "I", "o", "O", "<CR>", "A" }) do
        local map = vim.fn.maparg(key, "n", false, true)
        assert_truthy(type(map) == "table" and map.lhs ~= nil and map.buffer == 1)
      end

      -- Pressing 'i' in chat_win switches to input_win without E21
      vim.v.errmsg = ""
      local keys = vim.api.nvim_replace_termcodes("i", true, false, true)
      vim.api.nvim_feedkeys(keys, "x", false)

      assert_eq(vim.v.errmsg, "")
      assert_eq(vim.api.nvim_get_current_win(), opened.input_win)
      pcall(vim.cmd, "stopinsert")

      -- Direct focus_input(false) from chat_win switches to input_win without insert mode
      vim.api.nvim_set_current_win(opened.chat_win)
      assert_eq(ui.focus_input(false), true)
      assert_eq(vim.api.nvim_get_current_win(), opened.input_win)

      -- focus_input(false) when closed opens the sidebar and focuses input_win
      ui.close()
      assert_eq(ui.is_open(), false)
      assert_eq(ui.focus_input(false), true)
      assert_eq(ui.is_open(), true)
      assert_eq(vim.api.nvim_get_current_win(), ui.get_state().input_win)
    end)
  end)
end)
