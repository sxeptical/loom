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
end)
