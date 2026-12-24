local config = require("loom.config")
local http = require("loom.http")
local providers = require("loom.providers")
local openai = require("loom.providers.openai")
local anthropic = require("loom.providers.anthropic")
local gemini = require("loom.providers.gemini")

describe("loom.providers", function()
  local saved_env = {}
  local isolated_auth_file
  local isolated_opencode_file
  local env_keys = {
    "OPENCODE_API_KEY",
    "OPENAI_API_KEY",
    "ANTHROPIC_API_KEY",
    "GEMINI_API_KEY",
  }

  before_each(function()
    saved_env = {}
    for _, k in ipairs(env_keys) do
      saved_env[k] = vim.env[k]
      vim.env[k] = nil
    end
    http._transport = nil
    isolated_auth_file = vim.fn.tempname() .. "_providers_spec_auth.json"
    isolated_opencode_file = vim.fn.tempname() .. "_providers_spec_oc.json"
    config.setup({
      auth_file = isolated_auth_file,
      opencode_auth_file = isolated_opencode_file,
      state_file = false,
    })
  end)

  after_each(function()
    for _, k in ipairs(env_keys) do
      vim.env[k] = saved_env[k]
    end
    http._transport = nil
    config.setup({ state_file = false })
  end)

  describe("openai adapter (and OpenCode Go)", function()
    it("build_request formats URL, Bearer auth, stream_options, tools, and tool messages", function()
      local cfg = {
        adapter = "openai",
        base_url = "https://opencode.ai/inference/go/openai/v1/",
        api_key = "og-key",
        model = "kimi-k3",
        completion_model = "glm-5.3-flash",
      }
      local built = openai.build_request(cfg, {
        role = "chat",
        temperature = 0.2,
        max_tokens = 512,
        stop = { "END" },
        messages = {
          { role = "system", content = "Be helpful" },
          { role = "user", content = "Read foo.lua" },
          {
            role = "assistant",
            content = "Checking",
            tool_calls = {
              { id = "call_1", name = "read_file", arguments = { path = "foo.lua" } },
            },
          },
          { role = "tool", tool_call_id = "call_1", content = "return 1" },
        },
        tools = {
          {
            name = "ping",
            description = "No-arg tool",
            parameters = { type = "object", properties = {} },
          },
        },
      })

      assert_eq(built.url, "https://opencode.ai/inference/go/openai/v1/chat/completions")
      assert_eq(built.method, "POST")
      assert_eq(built.headers["Authorization"], "Bearer og-key")
      assert_eq(built.headers["Content-Type"], "application/json")
      assert_nil(built.headers["authorization"])
      assert_nil(built.headers["content-type"])
      assert_eq(built.body.model, "kimi-k3")
      assert_eq(built.body.stream, true)
      assert_eq(built.body.stream_options, { include_usage = true })
      assert_eq(built.body.temperature, 0.2)
      assert_eq(built.body.max_tokens, 512)
      assert_eq(built.body.stop, { "END" })

      -- Verify tool schema encodes empty properties as JSON object {} not []
      local encoded = vim.json.encode(built.body)
      assert_match(encoded, '"properties":{}')
      assert_eq(built.body.tools[1].type, "function")
      assert_eq(built.body.tools[1]["function"].name, "ping")

      -- Verify assistant tool_calls and tool message
      assert_eq(built.body.messages[3].role, "assistant")
      assert_eq(built.body.messages[3].tool_calls[1].id, "call_1")
      assert_eq(built.body.messages[3].tool_calls[1]["function"].name, "read_file")
      assert_eq(vim.json.decode(built.body.messages[3].tool_calls[1]["function"].arguments), { path = "foo.lua" })
      assert_eq(built.body.messages[4], {
        role = "tool",
        tool_call_id = "call_1",
        content = "return 1",
      })
    end)

    it("create_stream_handler handles content, reasoning_content, chunked tool_calls, usage, and [DONE]", function()
      local tokens = {}
      local reasonings = {}
      local tool_calls = {}
      local done_count = 0
      local done_result = nil

      local handler = openai.create_stream_handler({
        on_token = function(t)
          table.insert(tokens, t)
        end,
        on_reasoning = function(r)
          table.insert(reasonings, r)
        end,
        on_tool_call = function(tc)
          table.insert(tool_calls, tc)
        end,
        on_done = function(res)
          done_count = done_count + 1
          done_result = res
        end,
      })

      -- Stream reasoning_content, reasoning fallback, content, and 2 chunked tool calls out of order
      handler.on_sse({
        data = vim.json.encode({
          choices = { { delta = { reasoning_content = "step 1. " } } },
        }),
      })
      handler.on_sse({
        data = vim.json.encode({
          choices = { { delta = { reasoning = "step 2." } } },
        }),
      })
      handler.on_sse({
        data = vim.json.encode({
          choices = { { delta = { content = "Hello " } } },
        }),
      })
      handler.on_sse({
        data = vim.json.encode({
          choices = { { delta = { content = "world" } } },
        }),
      })
      handler.on_sse({
        data = vim.json.encode({
          choices = {
            {
              delta = {
                tool_calls = {
                  { index = 1, id = "tc_2", ["function"] = { name = "b_fn", arguments = '{"y":' } },
                  { index = 0, id = "tc_1", ["function"] = { name = "a_", arguments = '{"x":' } },
                },
              },
            },
          },
        }),
      })
      handler.on_sse({
        data = vim.json.encode({
          choices = {
            {
              delta = {
                tool_calls = {
                  { index = 0, ["function"] = { name = "fn", arguments = "1}" } },
                  { index = 1, ["function"] = { arguments = '"ok"}' } },
                },
              },
              finish_reason = "tool_calls",
            },
          },
        }),
      })
      handler.on_sse({
        data = vim.json.encode({
          choices = {},
          usage = { prompt_tokens = 12, completion_tokens = 8, total_tokens = 20 },
        }),
      })
      handler.on_sse({ data = "[DONE]" })
      -- Calling on_finish after [DONE] must be idempotent
      handler.on_finish()

      assert_eq(done_count, 1)
      assert_eq(tokens, { "Hello ", "world" })
      assert_eq(reasonings, { "step 1. ", "step 2." })
      assert_eq(#tool_calls, 2)
      assert_eq(tool_calls[1], {
        id = "tc_1",
        name = "a_fn",
        arguments = { x = 1 },
        raw_arguments = '{"x":1}',
      })
      assert_eq(tool_calls[2], {
        id = "tc_2",
        name = "b_fn",
        arguments = { y = "ok" },
        raw_arguments = '{"y":"ok"}',
      })
      assert_eq(done_result.content, "Hello world")
      assert_eq(done_result.reasoning, "step 1. step 2.")
      assert_eq(done_result.finish_reason, "tool_calls")
      assert_eq(done_result.usage, { input_tokens = 12, output_tokens = 8, total_tokens = 20 })
      assert_eq(done_result.tool_calls, tool_calls)
    end)

    it("handles inline SSE error objects and suppresses on_done", function()
      local err_seen = nil
      local done_called = false
      local handler = openai.create_stream_handler({
        on_error = function(e)
          err_seen = e
        end,
        on_done = function()
          done_called = true
        end,
      })

      handler.on_sse({
        data = vim.json.encode({ error = { message = "rate limited", type = "rate_limit_error", code = "429" } }),
      })
      handler.on_sse({ data = "[DONE]" })
      handler.on_finish()

      assert_eq(done_called, false)
      assert_eq(err_seen, { message = "rate limited", type = "rate_limit_error", code = "429" })
    end)

    it("falls back to empty table when streamed tool_call arguments are malformed JSON", function()
      local tool_calls = {}
      local handler = openai.create_stream_handler({
        on_tool_call = function(tc)
          table.insert(tool_calls, tc)
        end,
      })

      handler.on_sse({
        data = vim.json.encode({
          choices = {
            {
              delta = {
                tool_calls = {
                  { index = 0, id = "tc_bad", ["function"] = { name = "broken", arguments = "{not valid" } },
                },
              },
            },
          },
        }),
      })
      handler.on_finish()

      assert_eq(#tool_calls, 1)
      assert_eq(tool_calls[1].arguments, {})
      assert_eq(tool_calls[1].raw_arguments, "{not valid")
    end)
  end)

  describe("anthropic adapter", function()
    it("build_request extracts system, maps tools to input_schema, and merges consecutive tool results", function()
      local cfg = {
        adapter = "anthropic",
        base_url = "https://api.anthropic.com/v1",
        api_key = "ant-key",
        model = "claude-sonnet-4-20250514",
      }
      local built = anthropic.build_request(cfg, {
        messages = {
          { role = "system", content = "Rule 1" },
          { role = "system", content = "Rule 2" },
          { role = "user", content = "Run both tools" },
          {
            role = "assistant",
            content = "Running",
            tool_calls = {
              { id = "tu_1", name = "t1", arguments = { a = 1 } },
              { id = "tu_2", name = "t2", arguments = {} },
            },
          },
          { role = "tool", tool_call_id = "tu_1", content = "res1" },
          { role = "tool", tool_call_id = "tu_2", content = "res2" },
        },
        tools = {
          {
            name = "t1",
            description = "Tool 1",
            parameters = { type = "object", properties = { a = { type = "number" } } },
          },
        },
        stop = "STOP",
      })

      assert_eq(built.url, "https://api.anthropic.com/v1/messages")
      assert_eq(built.headers["x-api-key"], "ant-key")
      assert_eq(built.headers["anthropic-version"], "2023-06-01")
      assert_eq(built.headers["Content-Type"], "application/json")
      assert_nil(built.headers["content-type"])
      assert_eq(built.body.system, "Rule 1\n\nRule 2")
      assert_eq(built.body.stream, true)
      assert_eq(built.body.max_tokens, 4096)
      assert_eq(built.body.stop_sequences, { "STOP" })
      assert_eq(built.body.tools[1].name, "t1")
      assert_eq(built.body.tools[1].input_schema.type, "object")

      -- Assistant turn has text + 2 tool_use blocks; empty args encodes as {}
      local asst = built.body.messages[2]
      assert_eq(asst.role, "assistant")
      assert_eq(#asst.content, 3)
      assert_eq(asst.content[1], { type = "text", text = "Running" })
      assert_eq(asst.content[2].type, "tool_use")
      assert_eq(asst.content[2].id, "tu_1")
      assert_match(vim.json.encode(asst.content[3]), '"input":{}')

      -- Consecutive tool results merged into a single user turn
      assert_eq(#built.body.messages, 3)
      assert_eq(built.body.messages[3].role, "user")
      assert_eq(#built.body.messages[3].content, 2)
      assert_eq(built.body.messages[3].content[1], { type = "tool_result", tool_use_id = "tu_1", content = "res1" })
      assert_eq(built.body.messages[3].content[2], { type = "tool_result", tool_use_id = "tu_2", content = "res2" })
    end)

    it("create_stream_handler handles thinking, text, tool_use SSE lifecycle, and usage", function()
      local tokens, reasonings, tool_calls = {}, {}, {}
      local done_count = 0
      local done_res = nil

      local handler = anthropic.create_stream_handler({
        on_token = function(t)
          table.insert(tokens, t)
        end,
        on_reasoning = function(r)
          table.insert(reasonings, r)
        end,
        on_tool_call = function(tc)
          table.insert(tool_calls, tc)
        end,
        on_done = function(res)
          done_count = done_count + 1
          done_res = res
        end,
      })

      handler.on_sse({
        event = "message_start",
        data = vim.json.encode({
          type = "message_start",
          message = { usage = { input_tokens = 25, output_tokens = 1 } },
        }),
      })
      handler.on_sse({
        event = "ping",
        data = '{"type":"ping"}',
      })
      -- Thinking block
      handler.on_sse({
        event = "content_block_start",
        data = vim.json.encode({
          type = "content_block_start",
          index = 0,
          content_block = { type = "thinking", thinking = "" },
        }),
      })
      handler.on_sse({
        event = "content_block_delta",
        data = vim.json.encode({
          type = "content_block_delta",
          index = 0,
          delta = { type = "thinking_delta", thinking = "hmm..." },
        }),
      })
      handler.on_sse({
        event = "content_block_stop",
        data = vim.json.encode({ type = "content_block_stop", index = 0 }),
      })
      -- Text block
      handler.on_sse({
        event = "content_block_start",
        data = vim.json.encode({
          type = "content_block_start",
          index = 1,
          content_block = { type = "text", text = "" },
        }),
      })
      handler.on_sse({
        event = "content_block_delta",
        data = vim.json.encode({
          type = "content_block_delta",
          index = 1,
          delta = { type = "text_delta", text = "Answer" },
        }),
      })
      handler.on_sse({
        event = "content_block_stop",
        data = vim.json.encode({ type = "content_block_stop", index = 1 }),
      })
      -- Tool use block
      handler.on_sse({
        event = "content_block_start",
        data = vim.json.encode({
          type = "content_block_start",
          index = 2,
          content_block = { type = "tool_use", id = "toolu_01", name = "grep", input = {} },
        }),
      })
      handler.on_sse({
        event = "content_block_delta",
        data = vim.json.encode({
          type = "content_block_delta",
          index = 2,
          delta = { type = "input_json_delta", partial_json = '{"pattern":' },
        }),
      })
      handler.on_sse({
        event = "content_block_delta",
        data = vim.json.encode({
          type = "content_block_delta",
          index = 2,
          delta = { type = "input_json_delta", partial_json = '"loom"}' },
        }),
      })
      handler.on_sse({
        event = "content_block_stop",
        data = vim.json.encode({ type = "content_block_stop", index = 2 }),
      })
      -- Message delta & stop
      handler.on_sse({
        event = "message_delta",
        data = vim.json.encode({
          type = "message_delta",
          delta = { stop_reason = "tool_use" },
          usage = { output_tokens = 15 },
        }),
      })
      handler.on_sse({
        event = "message_stop",
        data = '{"type":"message_stop"}',
      })
      handler.on_finish()

      assert_eq(done_count, 1)
      assert_eq(reasonings, { "hmm..." })
      assert_eq(tokens, { "Answer" })
      assert_eq(tool_calls, {
        {
          id = "toolu_01",
          name = "grep",
          arguments = { pattern = "loom" },
          raw_arguments = '{"pattern":"loom"}',
        },
      })
      assert_eq(done_res.content, "Answer")
      assert_eq(done_res.reasoning, "hmm...")
      assert_eq(done_res.finish_reason, "tool_use")
      assert_eq(done_res.usage, { input_tokens = 25, output_tokens = 15, total_tokens = 40 })
    end)

    it("handles error SSE event and suppresses on_done", function()
      local err_seen = nil
      local done_called = false
      local handler = anthropic.create_stream_handler({
        on_error = function(e)
          err_seen = e
        end,
        on_done = function()
          done_called = true
        end,
      })

      handler.on_sse({
        event = "error",
        data = vim.json.encode({
          type = "error",
          error = { type = "overloaded_error", message = "Overloaded" },
        }),
      })
      handler.on_finish()

      assert_eq(done_called, false)
      assert_eq(err_seen.type, "overloaded_error")
      assert_eq(err_seen.message, "Overloaded")
    end)

    it("flushes unfinished tool_use blocks when on_finish() arrives without content_block_stop", function()
      local tool_calls = {}
      local done_res = nil
      local handler = anthropic.create_stream_handler({
        on_tool_call = function(tc)
          table.insert(tool_calls, tc)
        end,
        on_done = function(res)
          done_res = res
        end,
      })

      handler.on_sse({
        event = "content_block_start",
        data = vim.json.encode({
          type = "content_block_start",
          index = 0,
          content_block = { type = "tool_use", id = "tu_premature", name = "stat", input = {} },
        }),
      })
      handler.on_sse({
        event = "content_block_delta",
        data = vim.json.encode({
          type = "content_block_delta",
          index = 0,
          delta = { type = "input_json_delta", partial_json = '{"f":"x"}' },
        }),
      })
      handler.on_finish()

      assert_eq(#tool_calls, 1)
      assert_eq(tool_calls[1].id, "tu_premature")
      assert_eq(tool_calls[1].arguments, { f = "x" })
      assert_eq(done_res.tool_calls, tool_calls)
    end)
  end)

  describe("gemini adapter", function()
    it("build_request formats URL, systemInstruction, model role, functionResponse, and functionDeclarations", function()
      local cfg = {
        adapter = "gemini",
        base_url = "https://generativelanguage.googleapis.com/v1beta",
        api_key = "gem-key",
        model = "models/gemini-2.5-pro",
      }
      local built = gemini.build_request(cfg, {
        temperature = 0.5,
        max_tokens = 256,
        stop = "DONE",
        messages = {
          { role = "system", content = "Sys prompt" },
          { role = "user", content = "Hi" },
          {
            role = "assistant",
            content = "Calling",
            tool_calls = { { id = "gc_1", name = "list_files", arguments = { dir = "." } } },
          },
          { role = "tool", tool_call_id = "gc_1", content = "a.lua" },
        },
        tools = {
          {
            name = "list_files",
            description = "List directory",
            parameters = { type = "object", properties = { dir = { type = "string" } } },
          },
        },
      })

      assert_eq(
        built.url,
        "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse"
      )
      assert_eq(built.headers["x-goog-api-key"], "gem-key")
      assert_eq(built.headers["Content-Type"], "application/json")
      assert_nil(built.headers["content-type"])
      assert_eq(built.body.systemInstruction, { parts = { { text = "Sys prompt" } } })
      assert_eq(built.body.generationConfig, {
        temperature = 0.5,
        maxOutputTokens = 256,
        stopSequences = { "DONE" },
      })
      assert_eq(built.body.tools[1].functionDeclarations[1].name, "list_files")

      assert_eq(built.body.contents[1], { role = "user", parts = { { text = "Hi" } } })
      assert_eq(built.body.contents[2].role, "model")
      assert_eq(built.body.contents[2].parts[1], { text = "Calling" })
      assert_eq(built.body.contents[2].parts[2], {
        functionCall = { name = "list_files", args = { dir = "." } },
      })
      assert_eq(built.body.contents[3], {
        role = "user",
        parts = { { functionResponse = { name = "list_files", response = { result = "a.lua" } } } },
      })
    end)

    it("create_stream_handler parses text, thought, functionCall, finishReason, and usageMetadata", function()
      local tokens, reasonings, tool_calls = {}, {}, {}
      local done_res = nil
      local done_count = 0

      local handler = gemini.create_stream_handler({
        on_token = function(t)
          table.insert(tokens, t)
        end,
        on_reasoning = function(r)
          table.insert(reasonings, r)
        end,
        on_tool_call = function(tc)
          table.insert(tool_calls, tc)
        end,
        on_done = function(res)
          done_count = done_count + 1
          done_res = res
        end,
      })

      handler.on_sse({
        data = vim.json.encode({
          candidates = {
            {
              content = {
                parts = {
                  { thought = true, text = "thinking first" },
                  { text = "Hello " },
                },
              },
            },
          },
        }),
      })
      handler.on_sse({
        data = vim.json.encode({
          candidates = {
            {
              content = {
                parts = {
                  { text = "Gemini" },
                  { functionCall = { name = "open_buf", args = { path = "init.lua" } } },
                },
              },
              finishReason = "STOP",
            },
          },
          usageMetadata = {
            promptTokenCount = 10,
            candidatesTokenCount = 20,
            totalTokenCount = 30,
            thoughtsTokenCount = 5,
          },
        }),
      })
      handler.on_finish()
      handler.on_finish()

      assert_eq(done_count, 1)
      assert_eq(reasonings, { "thinking first" })
      assert_eq(tokens, { "Hello ", "Gemini" })
      assert_eq(#tool_calls, 1)
      assert_eq(tool_calls[1].id, "gemini_call_1")
      assert_eq(tool_calls[1].name, "open_buf")
      assert_eq(tool_calls[1].arguments, { path = "init.lua" })
      assert_eq(done_res.content, "Hello Gemini")
      assert_eq(done_res.reasoning, "thinking first")
      assert_eq(done_res.finish_reason, "STOP")
      assert_eq(done_res.usage, {
        input_tokens = 10,
        output_tokens = 20,
        total_tokens = 30,
        thoughts_tokens = 5,
      })
    end)
  end)

  describe("providers facade (stream & list_models)", function()
    it("get_adapter resolves known adapters and errors on unknown adapters", function()
      assert_eq(providers.get_adapter("openai"), openai)
      assert_eq(providers.get_adapter({ adapter = "anthropic" }), anthropic)
      assert_eq(providers.get_adapter({ adapter = "gemini" }), gemini)

      local a, err = providers.get_adapter({ adapter = "unknown_xyz" })
      assert_nil(a)
      assert_match(err, "unknown_xyz")
    end)

    it("stream checks API key on remote providers and allows omitting key on localhost", function()
      local err_seen = nil
      providers.stream({
        messages = { { role = "user", content = "hi" } },
      }, {
        on_error = function(e)
          err_seen = e
        end,
      })
      assert_truthy(err_seen)
      assert_match(err_seen.message, "OPENCODE_API_KEY")

      -- Local provider (e.g., Ollama on 127.0.0.1) works with no API key
      config.setup({
        provider = "local_ollama",
        state_file = false,
        providers = {
          local_ollama = {
            adapter = "openai",
            base_url = "http://127.0.0.1:11434/v1",
            model = "qwen2.5-coder",
          },
        },
      })

      local captured_opts = nil
      http._transport = {
        stream_request = function(opts)
          captured_opts = opts
          opts.on_sse({ data = '{"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}' })
          opts.on_sse({ data = "[DONE]" })
          opts.on_done({ status = 200 })
          return {
            cancel = function() end,
            is_cancelled = function()
              return false
            end,
          }
        end,
      }

      local done_res = nil
      providers.stream({
        messages = { { role = "user", content = "hi" } },
      }, {
        on_done = function(res)
          done_res = res
        end,
      })

      assert_eq(captured_opts.url, "http://127.0.0.1:11434/v1/chat/completions")
      assert_nil(captured_opts.headers["Authorization"])
      assert_nil(captured_opts.headers["authorization"])
      assert_eq(done_res.content, "ok")
    end)

    it("stops the request at the first result and reports nothing after it", function()
      config.setup({
        state_file = false,
        provider = "p",
        providers = { p = { adapter = "openai", base_url = "http://localhost:1/v1", model = "m" } },
      })
      local cancelled, events = 0, {}
      http._transport = {
        stream_request = function(opts)
          opts.on_sse({ data = "[DONE]" }) -- before the handle is returned
          opts.on_error({ status = 200, message = "transfer closed" })
          return {
            cancel = function()
              cancelled = cancelled + 1
            end,
          }
        end,
      }
      providers.stream({ messages = { { role = "user", content = "x" } } }, {
        on_done = function()
          events[#events + 1] = "done"
        end,
        on_error = function()
          events[#events + 1] = "error"
        end,
      })
      http._transport = nil
      assert_eq(events, { "done" })
      assert_eq(cancelled, 1)
    end)

    it("stream selects completion_model for completion role and integrates end-to-end with http._transport spawn", function()
      vim.env.OPENCODE_API_KEY = "test-opencode-key"
      local captured_stdin = nil

      http._transport = function(_cmd, sys_opts, on_exit)
        captured_stdin = sys_opts.stdin
        sys_opts.stdout(nil, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n")
        sys_opts.stdout(nil, 'data: {"choices":[{"delta":{"content":"return "}}]}\r\n\r\n')
        sys_opts.stdout(nil, 'data: {"choices":[{"delta":{"content":"42"},"finish_reason":"stop"}]}\r\n\r\n')
        sys_opts.stdout(nil, "data: [DONE]\r\n\r\n")
        on_exit({ code = 0 })
        return { kill = function() end }
      end

      local tokens = {}
      local done_res = nil
      local err_res = nil

      local handle = providers.stream({
        role = "completion",
        messages = { { role = "user", content = "complete" } },
      }, {
        on_token = function(t)
          table.insert(tokens, t)
        end,
        on_done = function(res)
          done_res = res
        end,
        on_error = function(e)
          err_res = e
        end,
      })

      assert_truthy(handle and type(handle.cancel) == "function")
      flush_scheduled()

      assert_nil(err_res)
      local req_body = vim.json.decode(parse_curl_stdin(captured_stdin).body)
      assert_eq(req_body.model, "deepseek-v4.1-flash-fast")
      assert_eq(tokens, { "return ", "42" })
      assert_eq(done_res.content, "return 42")
      assert_eq(done_res.finish_reason, "stop")
    end)

    it("list_models uses models_url for OpenCode Go and normalizes OpenAI & Gemini model responses", function()
      vim.env.OPENCODE_API_KEY = "og-secret"
      vim.env.GEMINI_API_KEY = "gem-secret"

      local captured_requests = {}
      http._transport = {
        request_json = function(opts)
          table.insert(captured_requests, opts)
          if opts.url:find("opencode.ai", 1, true) then
            opts.on_done({
              data = {
                { id = "kimi-k3" },
                { id = "glm-5.3-flash" },
                { id = "kimi-k3" }, -- duplicate should be deduplicated
              },
            }, 200)
          elseif opts.url:find("generativelanguage", 1, true) then
            opts.on_done({
              models = {
                { name = "models/gemini-2.5-pro" },
                { name = "models/gemini-2.5-flash" },
              },
            }, 200)
          end
          return {
            cancel = function() end,
            is_cancelled = function()
              return false
            end,
          }
        end,
      }

      local og_models = nil
      providers.list_models({}, {
        on_done = function(models)
          og_models = models
        end,
      })

      assert_eq(captured_requests[1].url, "https://opencode.ai/inference/go/v1/models")
      assert_eq(captured_requests[1].headers["Authorization"], "Bearer og-secret")
      assert_eq(captured_requests[1].headers["Accept"], "application/json")
      assert_nil(captured_requests[1].headers["authorization"])
      assert_nil(captured_requests[1].headers["accept"])
      assert_eq(og_models, { "glm-5.3-flash", "kimi-k3" })

      local gem_models = nil
      providers.list_models({ provider = "gemini" }, {
        on_done = function(models)
          gem_models = models
        end,
      })

      assert_eq(captured_requests[2].url, "https://generativelanguage.googleapis.com/v1beta/models")
      assert_eq(captured_requests[2].headers["x-goog-api-key"], "gem-secret")
      assert_eq(captured_requests[2].headers["Accept"], "application/json")
      assert_eq(gem_models, { "gemini-2.5-flash", "gemini-2.5-pro" })

      -- Single-arg callbacks form and Anthropic headers
      vim.env.ANTHROPIC_API_KEY = "ant-secret"
      config.setup({
        provider = "anthropic",
        auth_file = isolated_auth_file,
        opencode_auth_file = isolated_opencode_file,
        state_file = false,
      })
      http._transport = {
        request_json = function(opts)
          table.insert(captured_requests, opts)
          opts.on_done({ data = { { id = "claude-sonnet-4-20250514" } } }, 200)
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }
      local ant_models = nil
      providers.list_models({
        on_done = function(models)
          ant_models = models
        end,
      })
      assert_eq(captured_requests[3].url, "https://api.anthropic.com/v1/models")
      assert_eq(captured_requests[3].headers["x-api-key"], "ant-secret")
      assert_eq(captured_requests[3].headers["anthropic-version"], "2023-06-01")
      assert_eq(captured_requests[3].headers["Accept"], "application/json")
      assert_eq(ant_models, { "claude-sonnet-4-20250514" })
    end)

    it("merges cfg.headers case-insensitively without duplicate Authorization or Content-Type headers", function()
      local built_openai = openai.build_request({
        adapter = "openai",
        base_url = "https://api.openai.com/v1",
        api_key = "default-key",
        model = "gpt-4o",
        headers = {
          authorization = "Bearer custom-override",
          ["content-type"] = "application/json; charset=utf-8",
        },
      }, {
        messages = { { role = "user", content = "hi" } },
      })

      assert_nil(built_openai.headers["Authorization"])
      assert_eq(built_openai.headers["authorization"], "Bearer custom-override")
      assert_nil(built_openai.headers["Content-Type"])
      assert_eq(built_openai.headers["content-type"], "application/json; charset=utf-8")

      local captured_req = nil
      config.setup({
        auth_file = isolated_auth_file,
        opencode_auth_file = isolated_opencode_file,
        state_file = false,
        providers = {
          opencode_go = {
            api_key = "cfg-key",
            headers = {
              authorization = "Bearer list-override",
              accept = "application/vnd.custom+json",
            },
          },
        },
      })
      http._transport = {
        request_json = function(opts)
          captured_req = opts
          opts.on_done({ data = { { id = "kimi-k3" } } }, 200)
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }
      providers.list_models({}, { on_done = function() end })
      assert_nil(captured_req.headers["Authorization"])
      assert_eq(captured_req.headers["authorization"], "Bearer list-override")
      assert_nil(captured_req.headers["Accept"])
      assert_eq(captured_req.headers["accept"], "application/vnd.custom+json")
    end)

    it("enriches 401 and 403 errors with provider and api_key_source without leaking keys", function()
      local secret = "oc_sk_topsecret_do_not_leak_401_403"
      vim.env.OPENCODE_API_KEY = secret

      for _, status_code in ipairs({ 401, 403 }) do
        -- Test providers.stream
        http._transport = function(_cmd, sys_opts, on_exit)
          sys_opts.stdout(
            nil,
            string.format("HTTP/1.1 %d Unauthorized\r\n\r\n{\"error\":\"invalid api key\"}", status_code)
          )
          on_exit({ code = 0 })
          return { kill = function() end }
        end

        local stream_err = nil
        providers.stream({
          messages = { { role = "user", content = "hi" } },
        }, {
          on_error = function(err)
            stream_err = err
          end,
        })
        flush_scheduled()

        assert_truthy(stream_err)
        assert_eq(stream_err.status, status_code)
        assert_eq(stream_err.provider, "opencode_go")
        assert_eq(stream_err.api_key_source, "env")
        assert_match(stream_err.message, "provider=opencode_go")
        assert_match(stream_err.message, "key_source=env")
        assert_match(stream_err.message, ":LoomStatus")
        assert_match(stream_err.message, ":LoomAuth")
        assert_falsy(stream_err.message:find(secret, 1, true))

        -- Test providers.list_models
        local list_err = nil
        providers.list_models({}, {
          on_error = function(err)
            list_err = err
          end,
        })
        flush_scheduled()

        assert_truthy(list_err)
        assert_eq(list_err.status, status_code)
        assert_eq(list_err.provider, "opencode_go")
        assert_eq(list_err.api_key_source, "env")
        assert_match(list_err.message, "provider=opencode_go")
        assert_match(list_err.message, "key_source=env")
        assert_falsy(list_err.message:find(secret, 1, true))
      end

      -- Non-auth HTTP errors (e.g. 500) must not be altered with key_source
      http._transport = function(_cmd, sys_opts, on_exit)
        sys_opts.stdout(nil, "HTTP/1.1 500 Internal Server Error\r\n\r\nupstream error")
        on_exit({ code = 0 })
        return { kill = function() end }
      end
      local err_500 = nil
      providers.list_models({}, {
        on_error = function(err)
          err_500 = err
        end,
      })
      flush_scheduled()
      assert_eq(err_500.status, 500)
      assert_falsy(err_500.message:find("key_source=", 1, true))

      -- Test loom.select_model surfaces actionable 401 notice without leaking secret
      local loom = require("loom")
      local orig_notify = vim.notify
      local notices = {}
      vim.notify = function(msg, level)
        notices[#notices + 1] = { msg = tostring(msg), level = level }
      end
      http._transport = function(_cmd, sys_opts, on_exit)
        sys_opts.stdout(nil, "HTTP/1.1 401 Unauthorized\r\n\r\ninvalid token")
        on_exit({ code = 0 })
        return { kill = function() end }
      end
      loom.select_model("chat")
      flush_scheduled()
      vim.notify = orig_notify

      assert_truthy(#notices >= 1)
      local last = notices[#notices]
      assert_eq(last.level, vim.log.levels.ERROR)
      assert_match(last.msg, "provider=opencode_go")
      assert_match(last.msg, "key_source=env")
      assert_match(last.msg, ":LoomAuth")
      assert_falsy(last.msg:find(secret, 1, true))
    end)

    it("injects x-opencode-session, x-opencode-request, and x-opencode-client for opencode_go and opencode.ai URLs", function()
      vim.env.OPENCODE_API_KEY = "og-session-key"

      local id1 = providers.new_session_id()
      local id2 = providers.new_session_id("chat")
      assert_match(id1, "^loom_%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x$")
      assert_match(id2, "^chat_%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x$")
      assert_truthy(id1 ~= id2)

      local captured = {}
      http._transport = {
        stream_request = function(opts)
          table.insert(captured, opts)
          opts.on_sse({ data = '{"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}' })
          opts.on_sse({ data = "[DONE]" })
          opts.on_done({ status = 200 })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      -- 1. Explicit req.session_id on opencode_go
      providers.stream({
        session_id = "chat_explicit_123",
        messages = { { role = "user", content = "hello" } },
      }, {})

      -- 2. Auto-generated fallback session ID when req.session_id is omitted (stable across calls)
      providers.stream({
        messages = { { role = "user", content = "fallback 1" } },
      }, {})
      providers.stream({
        messages = { { role = "user", content = "fallback 2" } },
      }, {})

      assert_eq(#captured, 3)
      assert_eq(captured[1].headers["x-opencode-session"], "chat_explicit_123")
      assert_eq(captured[1].headers["x-opencode-client"], "loom")
      assert_match(captured[1].headers["x-opencode-request"], "^req_%x+$")

      assert_match(captured[2].headers["x-opencode-session"], "^loom_%x+$")
      assert_eq(captured[2].headers["x-opencode-session"], captured[3].headers["x-opencode-session"])
      assert_eq(captured[2].headers["x-opencode-client"], "loom")
      assert_match(captured[2].headers["x-opencode-request"], "^req_%x+$")
      assert_match(captured[3].headers["x-opencode-request"], "^req_%x+$")
      assert_truthy(captured[1].headers["x-opencode-request"] ~= captured[2].headers["x-opencode-request"])
      assert_truthy(captured[2].headers["x-opencode-request"] ~= captured[3].headers["x-opencode-request"])

      -- 3. Custom provider pointing to a *.opencode.ai URL also gets headers
      config.setup({
        provider = "custom_oc",
        auth_file = isolated_auth_file,
        opencode_auth_file = isolated_opencode_file,
        state_file = false,
        providers = {
          custom_oc = {
            adapter = "openai",
            base_url = "https://api.opencode.ai/v1",
            api_key = "custom-oc-key",
            model = "kimi-k3",
          },
        },
      })
      providers.stream({
        session_id = "sub_sess_1",
        messages = { { role = "user", content = "subdomain" } },
      }, {})
      assert_eq(captured[4].headers["x-opencode-session"], "sub_sess_1")
      assert_eq(captured[4].headers["x-opencode-client"], "loom")
      assert_match(captured[4].headers["x-opencode-request"], "^req_%x+$")

      -- 4. Respects user cfg.headers["x-opencode-session"] (and case-insensitive) override
      config.setup({
        provider = "opencode_go",
        auth_file = isolated_auth_file,
        opencode_auth_file = isolated_opencode_file,
        state_file = false,
        providers = {
          opencode_go = {
            api_key = "og-override-key",
            headers = {
              ["x-opencode-session"] = "user_pinned_session",
              ["X-OpenCode-Client"] = "custom-client",
            },
          },
        },
      })
      providers.stream({
        session_id = "should_not_override",
        messages = { { role = "user", content = "override" } },
      }, {})
      assert_eq(captured[5].headers["x-opencode-session"], "user_pinned_session")
      assert_eq(captured[5].headers["X-OpenCode-Client"], "custom-client")
      assert_nil(captured[5].headers["x-opencode-client"])
      assert_match(captured[5].headers["x-opencode-request"], "^req_%x+$")

      -- Upper-case header key in cfg.headers is also respected without adding a duplicate lowercase key
      config.setup({
        provider = "opencode_go",
        auth_file = isolated_auth_file,
        opencode_auth_file = isolated_opencode_file,
        state_file = false,
        providers = {
          opencode_go = {
            api_key = "og-override-key",
            headers = {
              ["X-OpenCode-Session"] = "upper_pinned_session",
            },
          },
        },
      })
      providers.stream({
        session_id = "ignored_sid",
        messages = { { role = "user", content = "upper override" } },
      }, {})
      assert_eq(captured[6].headers["X-OpenCode-Session"], "upper_pinned_session")
      assert_nil(captured[6].headers["x-opencode-session"])
    end)

    it("does NOT inject x-opencode-* headers for openai, anthropic, gemini, localhost, or lookalike hosts", function()
      vim.env.OPENAI_API_KEY = "oa-key"
      vim.env.ANTHROPIC_API_KEY = "ant-key"
      vim.env.GEMINI_API_KEY = "gem-key"

      config.setup({
        auth_file = isolated_auth_file,
        opencode_auth_file = isolated_opencode_file,
        state_file = false,
        providers = {
          local_ollama = {
            adapter = "openai",
            base_url = "http://localhost:11434/v1",
            model = "qwen2.5-coder",
          },
          lookalike = {
            adapter = "openai",
            base_url = "https://evilopencode.ai/v1",
            api_key = "fake-key",
            model = "test-model",
          },
        },
      })

      local captured = {}
      http._transport = {
        stream_request = function(opts)
          table.insert(captured, opts)
          opts.on_done({ status = 200 })
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      for _, prov in ipairs({ "openai", "anthropic", "gemini", "local_ollama", "lookalike" }) do
        providers.stream({
          provider = prov,
          session_id = "should_not_send_" .. prov,
          messages = { { role = "user", content = "hi" } },
        }, {})
      end

      assert_eq(#captured, 5)
      for i, req_opts in ipairs(captured) do
        for k in pairs(req_opts.headers or {}) do
          assert_falsy(tostring(k):lower():match("^x%-opencode%-"), "unexpected opencode header on request " .. i .. ": " .. tostring(k))
        end
      end
    end)

    it("reports errors through on_error and returns a safe handle when http.stream_request throws (e.g. bad timeout_ms)", function()
      config.setup({
        state_file = false,
        provider = "local_bad_timeout",
        timeout_ms = "60s",
        providers = {
          local_bad_timeout = {
            adapter = "openai",
            base_url = "http://127.0.0.1:11434/v1",
            model = "qwen2.5-coder",
          },
        },
      })

      local err_seen = nil
      local handle = providers.stream({
        messages = { { role = "user", content = "hi" } },
      }, {
        on_error = function(err)
          err_seen = err
        end,
      })

      assert_truthy(err_seen)
      assert_truthy(type(err_seen.message) == "string" and err_seen.message ~= "")
      assert_truthy(type(handle) == "table" and type(handle.cancel) == "function")
      assert_eq(handle.is_cancelled(), false)
      handle.cancel()
    end)

    it("reports errors through on_error and returns a safe handle when adapter.build_request throws", function()
      config.setup({
        state_file = false,
        provider = "local_boom",
        providers = {
          local_boom = {
            adapter = "openai",
            base_url = "http://127.0.0.1:11434/v1",
            model = "qwen2.5-coder",
          },
        },
      })

      local orig_build = openai.build_request
      openai.build_request = function()
        error("malformed adapter request")
      end

      local err_seen = nil
      local ok, handle = pcall(providers.stream, {
        messages = { { role = "user", content = "hi" } },
      }, {
        on_error = function(err)
          err_seen = err
        end,
      })
      openai.build_request = orig_build

      assert_eq(ok, true)
      assert_truthy(err_seen)
      assert_match(err_seen.message, "malformed adapter request")
      assert_truthy(type(handle) == "table" and type(handle.cancel) == "function")
      assert_eq(handle.is_cancelled(), false)
      handle.cancel()
    end)
  end)
end)
