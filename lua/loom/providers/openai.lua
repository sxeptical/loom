local M = {}

local JSON_DECODE_OPTS = { luanil = { object = true, array = true } }

local function trim_trailing_slash(url)
  return (url:gsub("/+$", ""))
end

local function safe_decode_args(raw)
  if type(raw) ~= "string" or raw:match("^%s*$") then
    return {}
  end
  local ok, decoded = pcall(vim.json.decode, raw, JSON_DECODE_OPTS)
  if ok and type(decoded) == "table" then
    return decoded
  end
  return {}
end

local function encode_args(tc)
  if type(tc.raw_arguments) == "string" and tc.raw_arguments ~= "" then
    return tc.raw_arguments
  end
  if type(tc.arguments) == "string" then
    return tc.arguments ~= "" and tc.arguments or "{}"
  end
  if type(tc.arguments) == "table" then
    if next(tc.arguments) == nil then
      return "{}"
    end
    local ok, encoded = pcall(vim.json.encode, tc.arguments)
    return ok and encoded or "{}"
  end
  if type(tc["function"]) == "table" and type(tc["function"].arguments) == "string" then
    return tc["function"].arguments
  end
  return "{}"
end

local function normalize_schema(schema)
  if type(schema) ~= "table" then
    return { type = "object", properties = vim.empty_dict() }
  end
  if type(schema.properties) == "table" and next(schema.properties) == nil then
    local copy = vim.deepcopy(schema)
    copy.properties = vim.empty_dict()
    return copy
  end
  return schema
end

local function format_tool(tool)
  if tool.type == "function" and type(tool["function"]) == "table" then
    local fn = tool["function"]
    return {
      type = "function",
      ["function"] = {
        name = fn.name,
        description = fn.description,
        parameters = normalize_schema(fn.parameters),
      },
    }
  end
  return {
    type = "function",
    ["function"] = {
      name = tool.name,
      description = tool.description,
      parameters = normalize_schema(tool.parameters or tool.input_schema),
    },
  }
end

---@param messages table[]|nil
---@param reasoning_origin string|nil send back the `reasoning_content` that came from this provider
local function format_messages(messages, reasoning_origin)
  local out = {}
  for _, msg in ipairs(messages or {}) do
    local role = msg.role
    local reasoning = nil
    if role == "assistant" and reasoning_origin and msg.origin == reasoning_origin then
      reasoning = msg.reasoning_content
    end
    if role == "assistant" and type(msg.tool_calls) == "table" and #msg.tool_calls > 0 then
      local formatted_calls = {}
      for _, tc in ipairs(msg.tool_calls) do
        local fn_name = tc.name or (type(tc["function"]) == "table" and tc["function"].name) or ""
        table.insert(formatted_calls, {
          id = tc.id,
          type = "function",
          ["function"] = {
            name = fn_name,
            arguments = encode_args(tc),
          },
        })
      end
      local entry = {
        role = "assistant",
        tool_calls = formatted_calls,
      }
      if type(msg.content) == "string" and msg.content ~= "" then
        entry.content = msg.content
      end
      entry.reasoning_content = reasoning
      table.insert(out, entry)
    elseif role == "tool" then
      local content = msg.content
      if type(content) ~= "string" then
        local ok, encoded = pcall(vim.json.encode, content == nil and "" or content)
        content = ok and encoded or tostring(content or "")
      end
      local entry = {
        role = "tool",
        tool_call_id = msg.tool_call_id,
        content = content,
      }
      if type(msg.name) == "string" and msg.name ~= "" then
        entry.name = msg.name
      end
      table.insert(out, entry)
    else
      table.insert(out, {
        role = role,
        content = msg.content ~= nil and msg.content or "",
        reasoning_content = reasoning,
      })
    end
  end
  return out
end

--- Build an HTTP request specification for OpenAI / OpenAI-compatible APIs (including OpenCode Go).
--- Pure and side-effect-free.
---@param cfg table Provider config
---@param req table Normalized request
---@return table { url, method, headers, body }
function M.build_request(cfg, req)
  cfg = cfg or {}
  req = req or {}

  local base_url = trim_trailing_slash(cfg.base_url or "https://api.openai.com/v1")
  local url = base_url .. "/chat/completions"

  local headers = {
    ["Content-Type"] = "application/json",
  }
  if type(cfg.api_key) == "string" and cfg.api_key ~= "" then
    headers["Authorization"] = "Bearer " .. cfg.api_key
  end
  if type(cfg.headers) == "table" then
    for k, v in pairs(cfg.headers) do
      local lk = tostring(k):lower()
      for existing_k in pairs(headers) do
        if tostring(existing_k):lower() == lk and existing_k ~= k then
          headers[existing_k] = nil
        end
      end
      headers[k] = v
    end
  end

  local model = req.model
    or (req.role == "completion" and cfg.completion_model)
    or cfg.model

  -- DeepSeek rejects tool conversations whose earlier `reasoning_content` is missing.
  local has_tools = type(req.tools) == "table" and #req.tools > 0
  local reasoning_origin = nil
  if has_tools and cfg.send_reasoning ~= false then
    reasoning_origin = req.origin
  end
  local body = {
    model = model,
    messages = format_messages(req.messages, reasoning_origin),
    stream = true,
  }

  if cfg.stream_options ~= false and req.stream_options ~= false then
    body.stream_options = req.stream_options or { include_usage = true }
  end

  if req.temperature ~= nil then
    body.temperature = req.temperature
  end
  if req.max_tokens ~= nil then
    body.max_tokens = req.max_tokens
  end
  if req.stop ~= nil then
    body.stop = req.stop
  end
  if has_tools then
    local tools = {}
    for _, tool in ipairs(req.tools) do
      table.insert(tools, format_tool(tool))
    end
    body.tools = tools
  end
  if req.tool_choice ~= nil then
    body.tool_choice = req.tool_choice
  end

  return {
    url = url,
    method = "POST",
    headers = headers,
    body = body,
  }
end

--- Create a stateful SSE stream handler for OpenAI / OpenAI-compatible streams.
--- Pure and side-effect-free (invokes only the supplied callbacks).
---@param callbacks table { on_token?, on_reasoning?, on_tool_call?, on_done?, on_error? }
---@return table { on_sse(ev), on_finish() }
function M.create_stream_handler(callbacks)
  callbacks = callbacks or {}

  local content_parts = {}
  local reasoning_parts = {}
  local has_reasoning_content = false
  local tool_calls_by_index = {}
  local tool_call_indices = {}
  local finish_reason = nil
  local usage = nil
  local finished = false
  local errored = false

  local function finalize()
    if finished or errored then
      return
    end
    finished = true

    table.sort(tool_call_indices)
    local tool_calls = {}
    for _, idx in ipairs(tool_call_indices) do
      local acc = tool_calls_by_index[idx]
      local raw = table.concat(acc.raw_parts)
      local tc = {
        id = acc.id,
        name = acc.name,
        arguments = safe_decode_args(raw),
        raw_arguments = raw,
      }
      table.insert(tool_calls, tc)
      if callbacks.on_tool_call then
        callbacks.on_tool_call(tc)
      end
    end

    if callbacks.on_done then
      callbacks.on_done({
        content = table.concat(content_parts),
        reasoning = table.concat(reasoning_parts),
        -- Set only when the server used this field name, so that it is safe to send back.
        reasoning_content = has_reasoning_content and table.concat(reasoning_parts) or nil,
        tool_calls = tool_calls,
        finish_reason = finish_reason,
        usage = usage,
      })
    end
  end

  local function on_sse(ev)
    if finished or errored or type(ev) ~= "table" then
      return
    end
    local data = ev.data
    if type(data) ~= "string" then
      return
    end
    local trimmed = data:match("^%s*(.-)%s*$")
    if trimmed == "" then
      return
    end
    if trimmed == "[DONE]" then
      finalize()
      return
    end

    local ok, chunk = pcall(vim.json.decode, trimmed, JSON_DECODE_OPTS)
    if not ok or type(chunk) ~= "table" then
      return
    end

    if chunk.error ~= nil then
      errored = true
      local err
      if type(chunk.error) == "table" then
        err = {
          message = chunk.error.message or trimmed,
          type = chunk.error.type,
          code = chunk.error.code,
        }
      else
        err = { message = tostring(chunk.error) }
      end
      if callbacks.on_error then
        callbacks.on_error(err)
      end
      return
    end

    if type(chunk.usage) == "table" then
      usage = {
        input_tokens = chunk.usage.prompt_tokens or chunk.usage.input_tokens,
        output_tokens = chunk.usage.completion_tokens or chunk.usage.output_tokens,
        total_tokens = chunk.usage.total_tokens,
      }
    end

    local choice = type(chunk.choices) == "table" and chunk.choices[1] or nil
    if type(choice) ~= "table" then
      return
    end

    if type(choice.finish_reason) == "string" and choice.finish_reason ~= "" then
      finish_reason = choice.finish_reason
    end

    local delta = choice.delta
    if type(delta) ~= "table" then
      return
    end

    local reasoning = delta.reasoning_content
    if type(reasoning) ~= "string" then
      reasoning = delta.reasoning
    elseif reasoning ~= "" then
      has_reasoning_content = true
    end
    if type(reasoning) == "string" and reasoning ~= "" then
      table.insert(reasoning_parts, reasoning)
      if callbacks.on_reasoning then
        callbacks.on_reasoning(reasoning)
      end
    end

    if type(delta.content) == "string" and delta.content ~= "" then
      table.insert(content_parts, delta.content)
      if callbacks.on_token then
        callbacks.on_token(delta.content)
      end
    end

    if type(delta.tool_calls) == "table" then
      for i, tc_delta in ipairs(delta.tool_calls) do
        if type(tc_delta) == "table" then
          local idx = tc_delta.index ~= nil and tonumber(tc_delta.index) or (i - 1)
          local acc = tool_calls_by_index[idx]
          if not acc then
            acc = { id = "", name = "", raw_parts = {} }
            tool_calls_by_index[idx] = acc
            table.insert(tool_call_indices, idx)
          end
          if type(tc_delta.id) == "string" and tc_delta.id ~= "" then
            acc.id = tc_delta.id
          end
          local fn = tc_delta["function"]
          if type(fn) == "table" then
            if type(fn.name) == "string" and fn.name ~= "" then
              acc.name = acc.name .. fn.name
            end
            if type(fn.arguments) == "string" and fn.arguments ~= "" then
              table.insert(acc.raw_parts, fn.arguments)
            end
          end
        end
      end
    end
  end

  return {
    on_sse = on_sse,
    on_finish = finalize,
  }
end

return M
