local M = {}

local JSON_DECODE_OPTS = { luanil = { object = true, array = true } }

local function trim_trailing_slash(url)
  return (url:gsub("/+$", ""))
end

local function normalize_model_name(model)
  if type(model) ~= "string" then
    return ""
  end
  return (model:gsub("^models/", ""))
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

local function decode_tool_args(tc)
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

local function normalize_schema(schema)
  if type(schema) ~= "table" then
    return nil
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
    local decl = {
      name = fn.name,
      description = fn.description,
    }
    local params = normalize_schema(fn.parameters or fn.input_schema)
    if params then
      decl.parameters = params
    end
    return decl
  end
  local decl = {
    name = tool.name,
    description = tool.description,
  }
  local params = normalize_schema(tool.parameters or tool.input_schema)
  if params then
    decl.parameters = params
  end
  return decl
end

local function format_messages(messages)
  local system_parts = {}
  local contents = {}
  local tool_id_to_name = {}

  for _, msg in ipairs(messages or {}) do
    local role = msg.role
    if role == "system" then
      if type(msg.content) == "string" and msg.content ~= "" then
        table.insert(system_parts, msg.content)
      end
    elseif role == "assistant" then
      local parts = {}
      if type(msg.content) == "string" and msg.content ~= "" then
        table.insert(parts, { text = msg.content })
      end
      if type(msg.tool_calls) == "table" and #msg.tool_calls > 0 then
        for _, tc in ipairs(msg.tool_calls) do
          local name = tc.name or (type(tc["function"]) == "table" and tc["function"].name) or ""
          if tc.id and name ~= "" then
            tool_id_to_name[tc.id] = name
          end
          table.insert(parts, {
            functionCall = {
              name = name,
              args = decode_tool_args(tc),
            },
          })
        end
      end
      if #parts == 0 then
        table.insert(parts, { text = "" })
      end
      table.insert(contents, { role = "model", parts = parts })
    elseif role == "tool" then
      local fn_name = msg.name
        or (msg.tool_call_id and tool_id_to_name[msg.tool_call_id])
        or msg.tool_call_id
        or "tool"
      local response
      if type(msg.content) == "table" then
        response = next(msg.content) == nil and vim.empty_dict() or msg.content
      else
        response = { result = msg.content ~= nil and tostring(msg.content) or "" }
      end
      local part = {
        functionResponse = {
          name = fn_name,
          response = response,
        },
      }
      local prev = contents[#contents]
      if prev and prev.role == "user" and prev._is_tool_response then
        table.insert(prev.parts, part)
      else
        table.insert(contents, { role = "user", parts = { part }, _is_tool_response = true })
      end
    else
      table.insert(contents, {
        role = "user",
        parts = { { text = msg.content ~= nil and tostring(msg.content) or "" } },
      })
    end
  end

  -- Strip internal helper flag before returning pure request payload
  for _, entry in ipairs(contents) do
    entry._is_tool_response = nil
  end

  local system_instruction = nil
  if #system_parts > 0 then
    system_instruction = {
      parts = { { text = table.concat(system_parts, "\n\n") } },
    }
  end

  return contents, system_instruction
end

--- Build an HTTP request specification for the Gemini streamGenerateContent SSE API.
--- Pure and side-effect-free.
---@param cfg table Provider config
---@param req table Normalized request
---@return table { url, method, headers, body }
function M.build_request(cfg, req)
  cfg = cfg or {}
  req = req or {}

  local base_url = trim_trailing_slash(cfg.base_url or "https://generativelanguage.googleapis.com/v1beta")
  local model = normalize_model_name(
    req.model
      or (req.role == "completion" and cfg.completion_model)
      or cfg.model
  )
  local url = base_url .. "/models/" .. model .. ":streamGenerateContent?alt=sse"

  local headers = {
    ["Content-Type"] = "application/json",
  }
  if type(cfg.api_key) == "string" and cfg.api_key ~= "" then
    headers["x-goog-api-key"] = cfg.api_key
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

  local contents, system_instruction = format_messages(req.messages)

  local body = {
    contents = contents,
  }

  if system_instruction then
    body.systemInstruction = system_instruction
  end

  if type(req.tools) == "table" and #req.tools > 0 then
    local declarations = {}
    for _, tool in ipairs(req.tools) do
      table.insert(declarations, format_tool(tool))
    end
    body.tools = { { functionDeclarations = declarations } }
  end

  local gen_config = {}
  local has_gen_config = false
  if req.temperature ~= nil then
    gen_config.temperature = req.temperature
    has_gen_config = true
  end
  if req.max_tokens ~= nil then
    gen_config.maxOutputTokens = req.max_tokens
    has_gen_config = true
  end
  if req.stop ~= nil then
    if type(req.stop) == "string" then
      gen_config.stopSequences = { req.stop }
      has_gen_config = true
    elseif type(req.stop) == "table" then
      gen_config.stopSequences = req.stop
      has_gen_config = true
    end
  end
  if has_gen_config then
    body.generationConfig = gen_config
  end

  return {
    url = url,
    method = "POST",
    headers = headers,
    body = body,
  }
end

--- Create a stateful SSE stream handler for Gemini SSE streams.
--- Pure and side-effect-free (invokes only the supplied callbacks).
---@param callbacks table { on_token?, on_reasoning?, on_tool_call?, on_done?, on_error? }
---@return table { on_sse(ev), on_finish() }
function M.create_stream_handler(callbacks)
  callbacks = callbacks or {}

  local content_parts = {}
  local reasoning_parts = {}
  local tool_calls = {}
  local tool_call_seq = 0
  local finish_reason = nil
  local usage = nil
  local finished = false
  local errored = false

  local function finalize()
    if finished or errored then
      return
    end
    finished = true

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
      local e = type(chunk.error) == "table" and chunk.error or { message = tostring(chunk.error) }
      if callbacks.on_error then
        callbacks.on_error({
          message = e.message or trimmed,
          code = e.code,
          status = e.status,
        })
      end
      return
    end

    if type(chunk.usageMetadata) == "table" then
      usage = {
        input_tokens = chunk.usageMetadata.promptTokenCount,
        output_tokens = chunk.usageMetadata.candidatesTokenCount,
        total_tokens = chunk.usageMetadata.totalTokenCount,
        thoughts_tokens = chunk.usageMetadata.thoughtsTokenCount,
      }
    end

    local cand = type(chunk.candidates) == "table" and chunk.candidates[1] or nil
    if type(cand) ~= "table" then
      return
    end

    if type(cand.finishReason) == "string" and cand.finishReason ~= "" then
      finish_reason = cand.finishReason
    end

    local parts = type(cand.content) == "table" and cand.content.parts or nil
    if type(parts) ~= "table" then
      return
    end

    for _, part in ipairs(parts) do
      if type(part) == "table" then
        if part.thought == true and type(part.text) == "string" and part.text ~= "" then
          table.insert(reasoning_parts, part.text)
          if callbacks.on_reasoning then
            callbacks.on_reasoning(part.text)
          end
        elseif type(part.thought) == "string" and part.thought ~= "" then
          table.insert(reasoning_parts, part.thought)
          if callbacks.on_reasoning then
            callbacks.on_reasoning(part.thought)
          end
        elseif type(part.text) == "string" and part.text ~= "" then
          table.insert(content_parts, part.text)
          if callbacks.on_token then
            callbacks.on_token(part.text)
          end
        end

        if type(part.functionCall) == "table" then
          tool_call_seq = tool_call_seq + 1
          local fc = part.functionCall
          local args = type(fc.args) == "table" and fc.args or {}
          local raw = "{}"
          if next(args) ~= nil then
            local ok_enc, encoded = pcall(vim.json.encode, args)
            if ok_enc then
              raw = encoded
            end
          end
          local tc = {
            id = fc.id or ("gemini_call_" .. tool_call_seq),
            name = fc.name or "",
            arguments = args,
            raw_arguments = raw,
          }
          table.insert(tool_calls, tc)
          if callbacks.on_tool_call then
            callbacks.on_tool_call(tc)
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
