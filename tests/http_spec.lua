local http = require("loom.http")
local config = require("loom.config")

describe("loom.http", function()
  before_each(function()
    config.setup({ state_file = false })
  end)

  after_each(function()
    http._transport = nil
    config.setup({ state_file = false })
  end)

  describe("create_sse_parser", function()
    it("parses standard LF and CRLF events", function()
      local events = {}
      local parser = http.create_sse_parser(function(ev)
        table.insert(events, ev)
      end)

      parser.feed("data: hello\n\n")
      parser.feed("event: message\r\ndata: world\r\n\r\n")
      parser.finish()

      assert_eq(events, {
        { event = nil, data = "hello" },
        { event = "message", data = "world" },
      })
    end)

    it("handles chunks split across \\r\\n boundaries and single-byte feeds", function()
      local events = {}
      local parser = http.create_sse_parser(function(ev)
        table.insert(events, ev)
      end)

      -- Split right between \r and \n, and across \r\n\r\n
      parser.feed("event: delta\r")
      parser.feed("\ndata: part1\r")
      parser.feed("\n\r")
      parser.feed("\ndata: [DONE]\r\n\r\n")
      parser.finish()

      assert_eq(events, {
        { event = "delta", data = "part1" },
        { event = nil, data = "[DONE]" },
      })

      -- Feed byte-by-byte
      local byte_events = {}
      local p2 = http.create_sse_parser(function(ev)
        table.insert(byte_events, ev)
      end)
      local payload = "event: ping\r\ndata: line1\r\ndata: line2\r\n\r\ndata: [DONE]\n\n"
      for i = 1, #payload do
        p2.feed(payload:sub(i, i))
      end
      p2.finish()

      assert_eq(byte_events, {
        { event = "ping", data = "line1\nline2" },
        { event = nil, data = "[DONE]" },
      })
    end)

    it("reassembles multi-byte UTF-8 sequences and partial lines split across chunks", function()
      local events = {}
      local parser = http.create_sse_parser(function(ev)
        table.insert(events, ev)
      end)

      local full = "data: 日本語🚀test\n\n"
      -- Split inside the UTF-8 byte sequence of '日' (3 bytes) and '🚀' (4 bytes)
      parser.feed(full:sub(1, 8))
      parser.feed(full:sub(9, 14))
      parser.feed(full:sub(15, 17))
      parser.feed(full:sub(18))
      parser.finish()

      assert_eq(events, {
        { event = nil, data = "日本語🚀test" },
      })
    end)

    it("strips UTF-8 BOM even when split across chunks", function()
      local events = {}
      local parser = http.create_sse_parser(function(ev)
        table.insert(events, ev)
      end)

      parser.feed("\239")
      parser.feed("\187")
      parser.feed("\191data: after-bom\n\n")
      parser.finish()

      assert_eq(events, {
        { event = nil, data = "after-bom" },
      })
    end)

    it("joins multi-line data fields, preserves extra spaces, and ignores comments", function()
      local events = {}
      local parser = http.create_sse_parser(function(ev)
        table.insert(events, ev)
      end)

      parser.feed(": keep-alive comment\n")
      parser.feed("data: first\n")
      parser.feed(": mid-event comment\n")
      parser.feed("data:  indented\n")
      parser.feed("data:\n")
      parser.feed("data:no-space\n")
      parser.feed("\n")
      -- Event line with no data must not dispatch and must not leak to next event
      parser.feed("event: orphan\n\n")
      parser.feed("data: clean\n\n")
      parser.finish()

      assert_eq(events, {
        { event = nil, data = "first\n indented\n\nno-space" },
        { event = nil, data = "clean" },
      })
    end)

    it("flushes trailing event without terminating blank line on finish()", function()
      local events = {}
      local parser = http.create_sse_parser(function(ev)
        table.insert(events, ev)
      end)

      parser.feed("event: final\ndata: trailing-without-newline")
      assert_eq(#events, 0)
      parser.finish()

      assert_eq(events, {
        { event = "final", data = "trailing-without-newline" },
      })
    end)
  end)

  describe("stream_request", function()
    it("passes curl flags, headers, and stdin JSON body, and streams SSE chunks", function()
      local captured_cmd, captured_opts
      http._transport = function(cmd, sys_opts, on_exit)
        captured_cmd = cmd
        captured_opts = sys_opts
        sys_opts.stdout(nil, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\ndata: {\"a\":1}\r")
        sys_opts.stdout(nil, "\n\r\ndata: [DONE]\n\n")
        sys_opts.stdout(nil, nil)
        on_exit({ code = 0 })
        return { kill = function() end }
      end

      local sse_events = {}
      local done_res = nil
      local err_res = nil

      local handle = http.stream_request({
        url = "https://example.test/v1/chat/completions",
        headers = { Authorization = "Bearer secret" },
        body = { model = "kimi-k3", stream = true },
        timeout_ms = 12300,
        on_sse = function(ev)
          table.insert(sse_events, ev)
        end,
        on_done = function(res)
          done_res = res
        end,
        on_error = function(err)
          err_res = err
        end,
      })

      assert_truthy(handle and type(handle.cancel) == "function")
      assert_eq(handle.is_cancelled(), false)
      flush_scheduled()

      assert_nil(err_res)
      assert_eq(sse_events, {
        { event = nil, data = '{"a":1}' },
        { event = nil, data = "[DONE]" },
      })
      assert_eq(done_res.status, 200)
      assert_eq(done_res.headers["content-type"], "text/event-stream")

      -- Verify curl command and stdin JSON payload
      local cmd_str = table.concat(captured_cmd, " ")
      assert_match(cmd_str, "^curl %-sS %-N %-%-no%-buffer ")
      -- A healthy stream must not have a total time limit, not even one from .curlrc
      assert_match(cmd_str, " %-D %- %-%-connect%-timeout 13 %-%-max%-time 0 ")
      assert_match(cmd_str, "%-K %-")
      assert_match(cmd_str, "https://example%.test/v1/chat/completions$")
      assert_eq(captured_opts.text, false)
      local decoded_stdin = vim.json.decode(parse_curl_stdin(captured_opts.stdin).body)
      assert_eq(decoded_stdin, { model = "kimi-k3", stream = true })
    end)

    it("passes --suppress-connect-headers for both stream_request and request_json", function()
      local cmds = {}
      http._transport = function(cmd, sys_opts, on_exit)
        cmds[#cmds + 1] = cmd
        sys_opts.stdout(nil, "HTTP/1.1 200 OK\r\n\r\n{}")
        on_exit({ code = 0 })
        return { kill = function() end }
      end

      http.stream_request({ url = "https://example.test/stream", on_done = function() end })
      http.request_json({ url = "https://example.test/models", on_done = function() end })
      flush_scheduled()

      assert_eq(#cmds, 2)
      assert_truthy(vim.tbl_contains(cmds[1], "--suppress-connect-headers"))
      assert_truthy(vim.tbl_contains(cmds[2], "--suppress-connect-headers"))
    end)

    it("skips 100 Continue and proxy 200 Connection established header blocks even when split across chunks", function()
      http._transport = function(_cmd, sys_opts, on_exit)
        sys_opts.stdout(nil, "HTTP/1.1 200 Connection established\r\n\r")
        sys_opts.stdout(nil, "\nHTTP/1.1 100 Continue\r\n\r\nHTTP/2 200\r\n")
        sys_opts.stdout(nil, "content-type: text/event-stream\r\n\r\ndata: hello\n\n")
        on_exit({ code = 0 })
        return { kill = function() end }
      end

      local sse_events = {}
      local done_res = nil
      local err_res = nil

      http.stream_request({
        url = "https://example.test/stream",
        body = { ok = true },
        on_sse = function(ev)
          table.insert(sse_events, ev)
        end,
        on_done = function(res)
          done_res = res
        end,
        on_error = function(err)
          err_res = err
        end,
      })

      flush_scheduled()
      assert_nil(err_res)
      assert_eq(done_res.status, 200)
      assert_eq(sse_events, { { event = nil, data = "hello" } })
    end)

    it("collects full error body on 4xx and 5xx responses and invokes on_error", function()
      for _, status_code in ipairs({ 401, 429, 500, 503 }) do
        http._transport = function(_cmd, sys_opts, on_exit)
          sys_opts.stdout(
            nil,
            string.format("HTTP/1.1 %d Error\r\nX-Req-Id: abc\r\n\r\n{\"error\":", status_code)
          )
          sys_opts.stdout(nil, "\"boom\"}")
          on_exit({ code = 0 })
          return { kill = function() end }
        end

        local sse_called = false
        local done_called = false
        local err_res = nil

        http.stream_request({
          url = "https://example.test/stream",
          on_sse = function()
            sse_called = true
          end,
          on_done = function()
            done_called = true
          end,
          on_error = function(err)
            err_res = err
          end,
        })

        flush_scheduled()
        assert_eq(sse_called, false)
        assert_eq(done_called, false)
        assert_truthy(err_res)
        assert_eq(err_res.status, status_code)
        assert_eq(err_res.message, '{"error":"boom"}')
        assert_eq(err_res.headers["x-req-id"], "abc")
      end
    end)

    it("reports curl transport errors when exit code is non-zero or headers are missing", function()
      http._transport = function(_cmd, sys_opts, on_exit)
        sys_opts.stderr(nil, "curl: (7) Failed to connect\n")
        on_exit({ code = 7 })
        return { kill = function() end }
      end

      local err_res = nil
      http.stream_request({
        url = "https://example.test/stream",
        on_error = function(err)
          err_res = err
        end,
      })
      flush_scheduled()
      assert_truthy(err_res)
      assert_eq(err_res.status, 0)
      assert_eq(err_res.code, 7)
      assert_match(err_res.message, "Failed to connect")
    end)

    it("suppresses queued and late callbacks once cancel() is called and kills process", function()
      local killed_signal = nil
      local saved_stdout, saved_on_exit

      http._transport = function(_cmd, sys_opts, on_exit)
        saved_stdout = sys_opts.stdout
        saved_on_exit = on_exit
        -- Queue an event immediately before cancel() runs
        sys_opts.stdout(nil, "HTTP/1.1 200 OK\r\n\r\ndata: queued-before-cancel\n\n")
        return {
          kill = function(_, sig)
            killed_signal = sig
          end,
        }
      end

      local sse_count = 0
      local done_called = false
      local err_called = false

      local handle = http.stream_request({
        url = "https://example.test/stream",
        on_sse = function()
          sse_count = sse_count + 1
        end,
        on_done = function()
          done_called = true
        end,
        on_error = function()
          err_called = true
        end,
      })

      handle.cancel()
      assert_eq(handle.is_cancelled(), true)
      assert_eq(killed_signal, 15)

      -- Late stdout & on_exit after cancel must be ignored
      saved_stdout(nil, "data: late-after-cancel\n\n")
      saved_on_exit({ code = 0 })

      flush_scheduled()
      assert_eq(sse_count, 0)
      assert_eq(done_called, false)
      assert_eq(err_called, false)
    end)

    it("suppresses remaining queued events if cancel() is called from inside on_sse", function()
      http._transport = function(_cmd, sys_opts, on_exit)
        sys_opts.stdout(nil, "HTTP/1.1 200 OK\r\n\r\ndata: first\n\ndata: second\n\n")
        on_exit({ code = 0 })
        return { kill = function() end }
      end

      local seen = {}
      local done_called = false
      local handle
      handle = http.stream_request({
        url = "https://example.test/stream",
        on_sse = function(ev)
          table.insert(seen, ev.data)
          handle.cancel()
        end,
        on_done = function()
          done_called = true
        end,
      })

      flush_scheduled()
      assert_eq(seen, { "first" })
      assert_eq(done_called, false)
    end)

    it("deduplicates request headers case-insensitively with canonical casing winning", function()
      local captured_stdin = nil
      http._transport = function(_cmd, sys_opts, on_exit)
        captured_stdin = sys_opts.stdin
        sys_opts.stdout(nil, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\ndata: ok\n\n")
        on_exit({ code = 0 })
        return { kill = function() end }
      end

      http.stream_request({
        url = "https://example.test/v1/chat/completions",
        headers = {
          authorization = "Bearer lower-key",
          Authorization = "Bearer canonical-key",
          ["content-type"] = "text/plain",
          ["Content-Type"] = "application/json",
          ["X-Custom"] = "one",
        },
        body = { ping = true },
        on_done = function() end,
      })

      flush_scheduled()
      assert_truthy(captured_stdin)

      local header_args = {}
      local auth_headers = {}
      local ct_headers = {}
      for _, h in ipairs(parse_curl_stdin(captured_stdin).headers) do
        table.insert(header_args, h)
        if h:lower():match("^authorization:") then
          table.insert(auth_headers, h)
        elseif h:lower():match("^content%-type:") then
          table.insert(ct_headers, h)
        end
      end

      assert_eq(auth_headers, { "Authorization: Bearer canonical-key" })
      assert_eq(ct_headers, { "Content-Type: application/json" })
      assert_truthy(vim.tbl_contains(header_args, "X-Custom: one"))
    end)

    it("does not emit duplicate Content-Type when lowercase content-type is passed with a table body", function()
      local captured_stdin = nil
      http._transport = function(_cmd, sys_opts, on_exit)
        captured_stdin = sys_opts.stdin
        sys_opts.stdout(nil, "HTTP/1.1 200 OK\r\n\r\ndata: ok\n\n")
        on_exit({ code = 0 })
        return { kill = function() end }
      end

      http.stream_request({
        url = "https://example.test/v1/chat/completions",
        headers = {
          ["content-type"] = "application/vnd.custom+json",
        },
        body = { ok = true },
        on_done = function() end,
      })

      flush_scheduled()
      local ct_headers = {}
      for _, h in ipairs(parse_curl_stdin(captured_stdin).headers) do
        if h:lower():match("^content%-type:") then
          table.insert(ct_headers, h)
        end
      end
      assert_eq(ct_headers, { "content-type: application/vnd.custom+json" })
    end)
  end)

  describe("request_json", function()
    it("decodes JSON response after 100 Continue and passes status", function()
      http._transport = function(_cmd, sys_opts, on_exit)
        sys_opts.stdout(nil, "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n")
        sys_opts.stdout(nil, '{"data":[{"id":"m1"},{"id":"m2"}]}')
        on_exit({ code = 0 })
        return { kill = function() end }
      end

      local decoded_res, status_res, err_res
      http.request_json({
        url = "https://example.test/models",
        on_done = function(decoded, status)
          decoded_res = decoded
          status_res = status
        end,
        on_error = function(err)
          err_res = err
        end,
      })

      flush_scheduled()
      assert_nil(err_res)
      assert_eq(status_res, 200)
      assert_eq(decoded_res, { data = { { id = "m1" }, { id = "m2" } } })
    end)

    it("reports HTTP 4xx/5xx errors and JSON decode errors", function()
      http._transport = function(_cmd, sys_opts, on_exit)
        sys_opts.stdout(nil, "HTTP/1.1 403 Forbidden\r\n\r\ninvalid key")
        on_exit({ code = 0 })
        return { kill = function() end }
      end

      local err1
      http.request_json({
        url = "https://example.test/models",
        on_error = function(err)
          err1 = err
        end,
      })
      flush_scheduled()
      assert_eq(err1.status, 403)
      assert_eq(err1.message, "invalid key")

      http._transport = function(_cmd, sys_opts, on_exit)
        sys_opts.stdout(nil, "HTTP/1.1 200 OK\r\n\r\nnot-json{")
        on_exit({ code = 0 })
        return { kill = function() end }
      end

      local err2
      http.request_json({
        url = "https://example.test/models",
        on_error = function(err)
          err2 = err
        end,
      })
      flush_scheduled()
      assert_eq(err2.status, 200)
      assert_match(err2.message, "JSON%-decode")
    end)

    it("suppresses callbacks on cancel()", function()
      local saved_exit
      http._transport = function(_cmd, sys_opts, on_exit)
        sys_opts.stdout(nil, 'HTTP/1.1 200 OK\r\n\r\n{"ok":true}')
        saved_exit = on_exit
        return { kill = function() end }
      end

      local called = false
      local handle = http.request_json({
        url = "https://example.test/models",
        on_done = function()
          called = true
        end,
        on_error = function()
          called = true
        end,
      })
      handle.cancel()
      saved_exit({ code = 0 })
      flush_scheduled()
      assert_eq(called, false)
    end)

    it("deduplicates Authorization and Accept headers case-insensitively", function()
      local captured_stdin = nil
      http._transport = function(_cmd, sys_opts, on_exit)
        captured_stdin = sys_opts.stdin
        sys_opts.stdout(nil, 'HTTP/1.1 200 OK\r\n\r\n{"data":[]}')
        on_exit({ code = 0 })
        return { kill = function() end }
      end

      http.request_json({
        url = "https://example.test/models",
        headers = {
          authorization = "Bearer dup-lower",
          Authorization = "Bearer canonical",
          accept = "text/plain",
          Accept = "application/json",
        },
        on_done = function() end,
      })

      flush_scheduled()
      local auth_headers = {}
      local accept_headers = {}
      for _, h in ipairs(parse_curl_stdin(captured_stdin).headers) do
        if h:lower():match("^authorization:") then
          table.insert(auth_headers, h)
        elseif h:lower():match("^accept:") then
          table.insert(accept_headers, h)
        end
      end

      assert_eq(auth_headers, { "Authorization: Bearer canonical" })
      assert_eq(accept_headers, { "Accept: application/json" })
    end)
  end)

  describe("real curl against a loopback server", function()
    --- Serve one connection; `respond(client, raw_request)` runs once the full request arrived.
    local function with_server(respond, fn)
      local uv = vim.uv or vim.loop
      local server = uv.new_tcp()
      assert(server:bind("127.0.0.1", 0))
      local clients = {}
      server:listen(8, function()
        local client = uv.new_tcp()
        server:accept(client)
        clients[#clients + 1] = client
        local raw, responded = "", false
        client:read_start(function(_, chunk)
          raw = raw .. (chunk or "")
          local head_end = select(2, raw:find("\r\n\r\n", 1, true))
          local len = tonumber(raw:lower():match("content%-length: (%d+)")) or 0
          if not responded and head_end and #raw - head_end >= len then
            responded = true
            respond(client, raw)
          end
        end)
      end)
      local ok, err = pcall(fn, string.format("http://127.0.0.1:%d/", server:getsockname().port))
      for _, c in ipairs(clients) do
        if not c:is_closing() then
          c:close()
        end
      end
      server:close()
      if not ok then
        error(err, 0)
      end
    end

    it("keeps the API key and prompt out of argv yet delivers both byte-for-byte", function()
      local raw_request
      local body = { text = 'quote " slash \\ \\n tab\t nl\n cr\r vt\v @file \u{65e5}\u{1F680} end\\' }
      with_server(function(client, raw)
        raw_request = raw
        client:write("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\ndata: ok\n\n", function()
          client:close()
        end)
      end, function(url)
        local argv, done, failure
        http._transport = function(cmd, sys_opts, on_exit)
          argv = table.concat(cmd, " ")
          return vim.system(cmd, sys_opts, on_exit)
        end
        http.stream_request({
          url = url,
          headers = { Authorization = 'Bearer sk-secret"\\x' },
          body = body,
          on_done = function()
            done = true
          end,
          on_error = function(e)
            failure = e
          end,
        })
        vim.wait(5000, function()
          return done or failure
        end, 5)
        assert_nil(failure)
        assert_truthy(done)
        assert_nil(argv:find("sk-secret", 1, true), "API key leaked into argv")
        assert_nil(argv:find("slash", 1, true), "prompt leaked into argv")
      end)
      assert_truthy(raw_request:find('Authorization: Bearer sk-secret"\\x\r\n', 1, true))
      assert_eq(vim.json.decode(raw_request:match("\r\n\r\n(.*)$")), body)
    end)

    it("reports the HTTP status when the response stalls after its headers", function()
      local failure
      with_server(function(client)
        client:write("HTTP/1.1 401 Unauthorized\r\nContent-Length: 50\r\n\r\n")
      end, function(url)
        http.stream_request({
          url = url,
          timeout_ms = 1000,
          on_error = function(err)
            failure = err
          end,
        })
        vim.wait(5000, function()
          return failure
        end, 5)
      end)
      assert_eq(failure and failure.status, 401)
      assert_match(failure.message, "timed out waiting for data")
    end)

    it("cancels running requests and removes their files when Neovim exits", function()
      local path, killed
      http._transport = function(_, sys_opts)
        path = sys_opts.stdin:match('data%-binary = "@([^"]+)"')
        return {
          kill = function()
            killed = true
          end,
        }
      end
      http.stream_request({ url = "https://example.test/", body = ("x"):rep(200 * 1024) })
      assert_truthy((vim.uv or vim.loop).fs_stat(path))
      vim.api.nvim_exec_autocmds("VimLeavePre", { group = "LoomHttp" })
      assert_eq(killed, true)
      assert_nil((vim.uv or vim.loop).fs_stat(path))
    end)

    it("sends large and binary bodies through a private temp file and removes it", function()
      for _, body in ipairs({ ("x"):rep(200 * 1024), "a\0b" }) do
        local raw_request, path, mode, done
        with_server(function(client, raw)
          raw_request = raw
          client:write("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n{}", function()
            client:close()
          end)
        end, function(url)
          http._transport = function(cmd, sys_opts, on_exit)
            path = sys_opts.stdin:match('data%-binary = "@([^"]+)"')
            mode = (vim.uv or vim.loop).fs_stat(path).mode % 512
            assert_nil(sys_opts.stdin:find(body, 1, true))
            return vim.system(cmd, sys_opts, on_exit)
          end
          http.request_json({
            url = url,
            body = body,
            on_done = function()
              done = true
            end,
          })
          vim.wait(5000, function()
            return done
          end, 5)
        end)
        assert_truthy(done)
        assert_eq(raw_request:match("\r\n\r\n(.*)$") == body, true)
        assert_eq(mode, 384) -- 0600
        assert_nil((vim.uv or vim.loop).fs_stat(path))
      end
    end)

    it("lets an active stream outlive timeout_ms but fails a silent one", function()
      local uv = vim.uv or vim.loop
      local function stream(url)
        local events, done, failure = 0, nil, nil
        http.stream_request({
          url = url,
          body = {},
          timeout_ms = 1000,
          on_sse = function()
            events = events + 1
          end,
          on_done = function()
            done = true
          end,
          on_error = function(e)
            failure = e
          end,
        })
        vim.wait(8000, function()
          return done or failure
        end, 5)
        return events, done, failure
      end

      with_server(function(client)
        client:write("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n")
        local sent, timer = 0, uv.new_timer()
        timer:start(0, 250, function()
          sent = sent + 1
          client:write("data: tick\n\n")
          if sent == 10 then
            timer:close()
            client:shutdown(function()
              client:close()
            end)
          end
        end)
      end, function(url)
        local events, done, failure = stream(url)
        assert_nil(failure)
        assert_truthy(done)
        assert_eq(events, 10)
      end)

      -- Never answers at all: the limit must also cover the wait for the first byte.
      with_server(function() end, function(url)
        local _, done, failure = stream(url)
        assert_nil(done)
        assert_match(failure and failure.message, "timed out waiting for data")
      end)
    end)

    it("reports 401 behind a CONNECT proxy that answers 200 OK", function()
      local uv = vim.uv or vim.loop
      local proxy = uv.new_tcp()
      assert(proxy:bind("127.0.0.1", 0))
      local clients = {}
      proxy:listen(8, function()
        local client = uv.new_tcp()
        proxy:accept(client)
        clients[#clients + 1] = client
        local buf, tunnel_open, responded = "", false, false
        client:read_start(function(_, chunk)
          if not chunk then
            return
          end
          buf = buf .. chunk
          if not tunnel_open then
            local head_end = select(2, buf:find("\r\n\r\n", 1, true))
            if head_end then
              tunnel_open = true
              buf = buf:sub(head_end + 1)
              client:write("HTTP/1.1 200 OK\r\n\r\n")
            end
          end
          if tunnel_open and not responded then
            local head_end = select(2, buf:find("\r\n\r\n", 1, true))
            local len = tonumber(buf:lower():match("content%-length: (%d+)")) or 0
            if head_end and #buf - head_end >= len then
              responded = true
              client:write(
                'HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{"error":"bad key"}',
                function()
                  client:close()
                end
              )
            end
          end
        end)
      end)

      local proxy_url = string.format("http://127.0.0.1:%d", proxy:getsockname().port)
      local ok, err = pcall(function()
        http._transport = function(cmd, sys_opts, on_exit)
          local proxied = vim.list_extend({}, cmd)
          table.insert(proxied, #proxied, "-x")
          table.insert(proxied, #proxied, proxy_url)
          table.insert(proxied, #proxied, "--proxytunnel")
          -- A NO_PROXY variable covering 127.0.0.1 would bypass the proxy
          table.insert(proxied, #proxied, "--noproxy")
          table.insert(proxied, #proxied, "")
          return vim.system(proxied, sys_opts, on_exit)
        end

        local done, failure
        http.stream_request({
          url = "http://127.0.0.1:1/v1/chat/completions",
          body = { ping = true },
          on_done = function(res)
            done = res
          end,
          on_error = function(e)
            failure = e
          end,
        })
        vim.wait(5000, function()
          return done or failure
        end, 5)
        assert_nil(done)
        assert_truthy(failure)
        assert_eq(failure.status, 401)
        assert_eq(failure.message, '{"error":"bad key"}')
      end)

      for _, c in ipairs(clients) do
        if not c:is_closing() then
          c:close()
        end
      end
      proxy:close()
      if not ok then
        error(err, 0)
      end
    end)
  end)
end)
