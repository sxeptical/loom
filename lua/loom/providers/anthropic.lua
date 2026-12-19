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

local function decode_tool_input(tc)
  if type(tc.arguments) == "table" then
    return next(tc.arguments) == nil and vim.empty_dict() or tc.arguments
  end
  local raw = tc.raw_arguments
    or (type(tc.arguments) == "string" and tc.arguments)
    or (type(tc["function"]) == "table" and tc["function"].arguments)
    or ""
  local decoded = safe_decode_args(raw)
  return next(decoded) == nil and vim.empty_dict() or decoded
end

local function format_tool(tool)
  if tool.type == "function" and type(tool["function"]) == "table" then
    local fn = tool["function"]
    return {
      name = fn.name,
      description = fn.description,
      input_schema = normalize_schema(fn.parameters or fn.input_schema),
    }
  end
  return {
    name = tool.name,
    description = tool.description,
    input_schema = normalize_schema(tool.input_schema or tool.parameters),
  }
end

local function format_messages(messages)
  local system_parts = {}
  local out = {}

  for _, msg in ipairs(messages or {}) do
    local role = msg.role
    if role == "system" then
      if type(msg.content) == "string" and msg.content ~= "" then
        table.insert(system_parts, msg.content)
      end
    elseif role == "assistant" then
      if type(msg.tool_calls) == "table" and #msg.tool_calls > 0 then
        local blocks = {}
        if type(msg.content) == "string" and msg.content ~= "" then
          table.insert(blocks, { type = "text", text = msg.content })
        end
        for _, tc in ipairs(msg.tool_calls) do
          local name = tc.name or (type(tc["function"]) == "table" and tc["function"].name) or ""
          table.insert(blocks, {
            type = "tool_use",
            id = tc.id,
            name = name,
            input = decode_tool_input(tc),
          })
        end
        table.insert(out, { role = "assistant", content = blocks })
      else
        table.insert(out, {
          role = "assistant",
          content = msg.content ~= nil and msg.content or "",
        })
      end
    elseif role == "tool" then
      local content = msg.content
      if type(content) ~= "string" then
        local ok, encoded = pcall(vim.json.encode, content == nil and "" or content)
        content = ok and encoded or tostring(content or "")
      end
      local block = {
        type = "tool_result",
        tool_use_id = msg.tool_call_id,
        content = content,
      }
      -- Merge consecutive tool_result blocks into a single user turn
      local prev = out[#out]
      if prev and prev.role == "user" and type(prev.content) == "table" then
        table.insert(prev.content, block)
      else
        table.insert(out, { role = "user", content = { block } })
      end
    else
      local prev = out[#out]
      if role == "user" and prev and prev.role == "user" and type(prev.content) == "table" then
        if type(msg.content) == "string" and msg.content ~= "" then
          table.insert(prev.content, { type = "text", text = msg.content })
        end
      else
        table.insert(out, {
          role = role or "user",
          content = msg.content ~= nil and msg.content or "",
        })
      end
    end
  end

  local system_text = #system_parts > 0 and table.concat(system_parts, "\n\n") or nil
  return out, system_text
end

--- Build an HTTP request specification for the Anthropic Messages API.
--- Pure and side-effect-free.
---@param cfg table Provider config
---@param req table Normalized request
---@return table { url, method, headers, body }
function M.build_request(cfg, req)
  cfg = cfg or {}
  req = req or {}

  local base_url = trim_trailing_slash(cfg.base_url or "https://api.anthropic.com/v1")
  local url = base_url .. "/messages"

  local headers = {
    ["anthropic-version"] = cfg.anthropic_version or "2023-06-01",
    ["Content-Type"] = "application/json",
  }
  if type(cfg.api_key) == "string" and cfg.api_key ~= "" then
    headers["x-api-key"] = cfg.api_key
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

  local messages, system_text = format_messages(req.messages)

  local body = {
    model = model,
    max_tokens = req.max_tokens or cfg.max_tokens or 4096,
    messages = messages,
    stream = true,
  }

  if system_text then
    body.system = system_text
  end
  if req.temperature ~= nil then
    body.temperature = req.temperature
  end
  if req.stop ~= nil then
    if type(req.stop) == "string" then
      body.stop_sequences = { req.stop }
    elseif type(req.stop) == "table" then
      body.stop_sequences = req.stop
    end
  end
  if type(req.tools) == "table" and #req.tools > 0 then
    local tools = {}
    for _, tool in ipairs(req.tools) do
      table.insert(tools, format_tool(tool))
    end
    body.tools = tools
  end
  if req.thinking ~= nil then
    body.thinking = req.thinking
  end

  return {
    url = url,
    method = "POST",
    headers = headers,
    body = body,
  }
end

--- Create a stateful SSE stream handler for Anthropic Messages streams.
--- Pure and side-effect-free (invokes only the supplied callbacks).
---@param callbacks table { on_token?, on_reasoning?, on_tool_call?, on_done?, on_error? }
---@return table { on_sse(ev), on_finish() }
function M.create_stream_handler(callbacks)
  callbacks = callbacks or {}

  local content_parts = {}
  local reasoning_parts = {}
  local blocks = {}
  local block_indices = {}
  local emitted_tools = {}
  local tool_calls = {}
  local finish_reason = nil
  local usage = nil
  local finished = false
  local errored = false

  local function emit_tool_block(idx)
    if emitted_tools[idx] then
      return
    end
    local block = blocks[idx]
    if not block or block.type ~= "tool_use" then
      return
    end
    emitted_tools[idx] = true

    local raw = table.concat(block.raw_parts)
    local args
    if raw ~= "" then
      args = safe_decode_args(raw)
    elseif type(block.input) == "table" and next(block.input) ~= nil then
      args = block.input
      local ok_enc, encoded = pcall(vim.json.encode, block.input)
      raw = ok_enc and encoded or "{}"
    else
      args = {}
    end

    local tc = {
      id = block.id or "",
      name = block.name or "",
      arguments = args,
      raw_arguments = raw,
    }
    table.insert(tool_calls, tc)
    if callbacks.on_tool_call then
      callbacks.on_tool_call(tc)
    end
  end

  local function finalize()
    if finished or errored then
      return
    end
    finished = true

    table.sort(block_indices)
    for _, idx in ipairs(block_indices) do
      if blocks[idx] and blocks[idx].type == "tool_use" and not emitted_tools[idx] then
        emit_tool_block(idx)
      end
    end

    if usage and usage.input_tokens ~= nil and usage.output_tokens ~= nil and usage.total_tokens == nil then
      usage.total_tokens = usage.input_tokens + usage.output_tokens
    end

    if callbacks.on_done then
      callbacks.on_done({
        content = table.concat(content_parts),
        reasoning = table.concat(reasoning_parts),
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
    if type(data) ~= "string" or data:match("^%s*$") then
      return
    end

    local ok, payload = pcall(vim.json.decode, data, JSON_DECODE_OPTS)
    if not ok or type(payload) ~= "table" then
      return
    end

    local ev_type = payload.type or ev.event

    if ev_type == "ping" then
      return
    elseif ev_type == "error" then
      errored = true
      local e = type(payload.error) == "table" and payload.error or payload
      if callbacks.on_error then
        callbacks.on_error({
          message = e.message or data,
          type = e.type,
          code = e.code,
        })
      end
      return
    elseif ev_type == "message_start" then
      local msg = type(payload.message) == "table" and payload.message or nil
      if msg and type(msg.usage) == "table" then
        usage = usage or {}
        if msg.usage.input_tokens ~= nil then
          usage.input_tokens = msg.usage.input_tokens
        end
        if msg.usage.output_tokens ~= nil then
          usage.output_tokens = msg.usage.output_tokens
        end
        if msg.usage.cache_creation_input_tokens ~= nil then
          usage.cache_creation_input_tokens = msg.usage.cache_creation_input_tokens
        end
        if msg.usage.cache_read_input_tokens ~= nil then
          usage.cache_read_input_tokens = msg.usage.cache_read_input_tokens
        end
      end
    elseif ev_type == "content_block_start" then
      local idx = tonumber(payload.index) or 0
      local cb = payload.content_block
      if type(cb) == "table" then
        if not blocks[idx] then
          table.insert(block_indices, idx)
        end
        blocks[idx] = {
          type = cb.type,
          id = cb.id,
          name = cb.name,
          input = cb.input,
          raw_parts = {},
        }
        if cb.type == "text" and type(cb.text) == "string" and cb.text ~= "" then
          table.insert(content_parts, cb.text)
          if callbacks.on_token then
            callbacks.on_token(cb.text)
          end
        elseif cb.type == "thinking" and type(cb.thinking) == "string" and cb.thinking ~= "" then
          table.insert(reasoning_parts, cb.thinking)
          if callbacks.on_reasoning then
            callbacks.on_reasoning(cb.thinking)
          end
        end
      end
    elseif ev_type == "content_block_delta" then
      local idx = tonumber(payload.index) or 0
      local delta = payload.delta
      if type(delta) == "table" then
        if delta.type == "text_delta" then
          if type(delta.text) == "string" and delta.text ~= "" then
            table.insert(content_parts, delta.text)
            if callbacks.on_token then
              callbacks.on_token(delta.text)
            end
          end
        elseif delta.type == "thinking_delta" then
          if type(delta.thinking) == "string" and delta.thinking ~= "" then
            table.insert(reasoning_parts, delta.thinking)
            if callbacks.on_reasoning then
              callbacks.on_reasoning(delta.thinking)
            end
          end
        elseif delta.type == "input_json_delta" then
          if type(delta.partial_json) == "string" and delta.partial_json ~= "" then
            if not blocks[idx] then
              blocks[idx] = { type = "tool_use", id = "", name = "", raw_parts = {} }
              table.insert(block_indices, idx)
            end
            table.insert(blocks[idx].raw_parts, delta.partial_json)
          end
        end
      end
    elseif ev_type == "content_block_stop" then
      local idx = tonumber(payload.index) or 0
      if blocks[idx] and blocks[idx].type == "tool_use" then
        emit_tool_block(idx)
      end
    elseif ev_type == "message_delta" then
      if type(payload.delta) == "table" and type(payload.delta.stop_reason) == "string" then
        finish_reason = payload.delta.stop_reason
      end
      if type(payload.usage) == "table" then
        usage = usage or {}
        if payload.usage.output_tokens ~= nil then
          usage.output_tokens = payload.usage.output_tokens
        end
        if payload.usage.input_tokens ~= nil then
          usage.input_tokens = payload.usage.input_tokens
        end
      end
    elseif ev_type == "message_stop" then
      finalize()
    end
  end

  return {
    on_sse = on_sse,
    on_finish = finalize,
  }
end

return M
