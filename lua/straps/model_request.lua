local M = {}
local registry = require("straps.registry")
local provider = require("straps.provider")
local short = require("straps.short_request")
local ANSWER_TOKENS, TIMEOUT_SECONDS = 1024, 60
local api = "https://api.openai.com"
local unavailable = "Model request unavailable: check session, stock provider, model, endpoint and credentials"
local environments = {
  openai = { "OPENAI_API_KEY" }, anthropic = { "ANTHROPIC_API_KEY" }, llamacpp = { "LLAMACPP_API_KEY", "LLAMA_API_KEY" },
}

local function llama_loopback(url)
  local scheme, authority, path = url:match("^(https?)://([^/]+)(.*)$")
  assert(path:match("^[%w%._~/%-]*$") and not (path .. "/"):find("/%.%.?/"))
  local host, port = authority:match("^(.+):(%d+)$")
  if port then assert(tonumber(port) > 0 and tonumber(port) <= 65535) else host = authority end
  local local_host = host == "localhost" or host == "127.0.0.1" or host == "[::1]"
  assert(local_host or (scheme == "https" and host:match("^[%w][%w%.%-]*$") and not host:find("..", 1, true)))
  return local_host
end

local function openai_route(stage, infer)
  stage.check = "stock OpenAI functions"
  for _, name in ipairs({ "openai_oauth_credential", "openai_codex_credential", "openai_codex_request",
    "openai_oauth_refresh", "openai_codex_refresh" }) do
    assert(registry.is_default("fn." .. name))
  end
  stage.check = "OpenAI credential lookup"
  local key, source, account, login = registry.call("fn.openai_api_key", { refresh = false, base_url = api })
  stage.check = "OpenAI authorization header"
  local headers = provider.auth_headers("openai", key)
  assert(#headers == 2)
  local endpoint, expires = api .. "/v1/responses"
  if source == "codex" then
    stage.check = "Codex credential lookup"
    local cred = registry.call("fn.openai_codex_credential")
    expires = tonumber(cred.expires)
    stage.check = "Codex credential expiry"
    assert(expires > require("straps.oauth").now_ms())
    stage.check = "Codex account and token match"
    assert(cred.access == key and cred.account_id == account)
    assert(type(account) == "string" and account:match("^[%w_%-]+$"))
    endpoint = "https://chatgpt.com/backend-api/codex/responses"
  elseif infer and source == "oauth" then
    stage.check = "ChatGPT login and token match"
    local oauth = require("straps.oauth")
    local cred = registry.call("fn.openai_oauth_credential")
    expires = tonumber(cred.expires)
    assert(type(login) == "string" and login ~= "" and login == oauth.login_identity(cred))
    assert(cred.access == key and expires > oauth.now_ms())
  else
    stage.check = "OpenAI credential source"
    assert(source == "stored" or source == "env")
  end
  return { endpoint = endpoint, headers = headers, account = account, source = source, expires = expires,
    login = infer and login or nil }
end

local function route(ctx, buf, cancel, resolve_options, stage, infer)
  stage = stage or {}
  stage.check = "active session buffer"
  assert(buf > 0 and ctx.bufnr == buf and vim.api.nvim_buf_is_loaded(buf) and registry.active_scope() == buf)
  stage.check = "session cancellation"
  assert(ctx.cancelled == cancel and not cancel())
  stage.check = "parentless session"
  assert(not registry.scope_parent(buf) and vim.b[buf].straps_parent == nil and not registry.granted(buf)["spawn:gated"])
  stage.check = "stock provider functions"
  for _, name in ipairs({ "provider", "provider_pref", "model_pref", "api_key_store" }) do assert(registry.is_default("fn." .. name)) end
  stage.check = "reviewer options"
  local opts = resolve_options()
  local name, model, effort = opts.provider, opts.model, opts.effort
  local cfg = require("straps").config
  if name == "claudecode" or (name == nil and provider.resolve_provider(buf, cfg) == "claudecode") then
    stage.check = "claudecode does not support auxiliary requests"
    error(stage.check, 0)
  end
  stage.check = "stock provider definition"
  assert(environments[name] and registry.is_default("fn.provider_" .. name))
  local slot = provider.provider_slot(name)
  stage.check = "provider credential settings"
  assert(slot.key_fn == "fn." .. name .. "_api_key" and registry.is_default(slot.key_fn))
  assert(slot.key_required == (name ~= "llamacpp") and vim.deep_equal(slot.key_env, environments[name]))
  assert(slot.auth_header == (name == "anthropic" and "x-api-key" or "bearer"))
  stage.check = "provider endpoint settings"
  assert(slot.base_url_key == (name == "anthropic" and "base_url" or name .. "_base_url"))
  if name == "llamacpp" then
    assert(slot.default_base_url == "http://127.0.0.1:8080" and slot.model_key == "llamacpp_model")
    assert(slot.buf_model_var == "straps_llamacpp_model" and slot.default_model == nil)
    if model == nil then model = provider.resolve_model(name, buf, cfg) end
  end
  stage.check = "model name"
  assert(type(model) == "string" and model ~= "" and not model:find("[%s%c]"))
  stage.check = "reasoning effort"
  local level, thinking
  if infer then
    local entry = provider.model_entry(name, model, cfg)
    if effort == nil then
      level = short.effort(name, entry)
    elseif effort ~= "off" then
      local applies, setting = provider.effort_applies(name, entry, effort, cfg.efforts)
      assert(applies)
      if name ~= "openai" and entry.thinking == "budget" then
        thinking = { type = "enabled", budget_tokens = tonumber(setting.budget_tokens) }
      else
        level = setting.level
        if name ~= "openai" then thinking = { type = "adaptive" } end
      end
    end
  else
    assert(effort == nil or (name == "openai" and vim.tbl_contains({ "off", "low", "medium", "high" }, effort)))
  end
  stage.check = "provider endpoint"
  local base = provider.base_url(name, cfg)
  local dest
  if name == "openai" then
    assert(base == api)
    dest = openai_route(stage, infer)
  else
    stage.check = "stock messages function"
    assert(registry.is_default("fn.anthropic_messages"))
    stage.check = "provider endpoint"
    local loopback = false
    if name == "llamacpp" then loopback = llama_loopback(base) else assert(base == "https://api.anthropic.com") end
    stage.check = "provider credentials"
    local key, source = registry.call(slot.key_fn)
    if key == nil then
      assert(name == "llamacpp" and source == nil)
      source = "unauthenticated"
    else
      assert((source == "stored" or source == "env") and provider.clean_key(key))
    end
    dest = { endpoint = base .. "/v1/messages", headers = provider.auth_headers(name, key), source = source, loopback = loopback }
  end
  dest.provider, dest.model, dest.effort = name, model, effort
  dest.level, dest.thinking = level, thinking
  return dest
end

function M.infer_route(ctx, opts)
  local stage = {}
  local ok, dest = pcall(route, ctx, ctx.bufnr, ctx.cancelled, function() return opts end, stage, true)
  if not ok then error("Model request unavailable: failed check: " .. stage.check, 0) end
  return dest
end

local function freeze(dest, instructions, data, limit)
  assert(type(instructions) == "string" and instructions ~= "" and type(data) == "string" and data ~= "")
  local input = { { role = "user", content = data } }
  local infer = limit ~= nil
  local effort, write_out = dest.level, "\n%{http_code}\n%header{retry-after}"
  if not infer then
    local entry = provider.model_entry(dest.provider, dest.model, require("straps").config)
    limit = short.output_tokens(entry, ANSWER_TOKENS)
    effort = dest.effort or short.effort(dest.provider, entry)
    write_out = "%{stderr}\nSTRAPS_HTTP_STATUS:%{http_code}\n"
  end
  local body = { model = dest.model, instructions = instructions, input = input, store = false, stream = true, max_output_tokens = limit }
  if effort and effort ~= "off" then body.reasoning = { effort = effort } end
  local argv = { "curl", "-q", "-sS", "-N", "--max-time", tostring(TIMEOUT_SECONDS), "-X", "POST", dest.endpoint,
    "-H", "Content-Type: application/json", "--data-binary", "@-", "-w", write_out }
  vim.list_extend(argv, dest.headers)
  argv[#argv + 1] = "--globoff"
  if dest.loopback then vim.list_extend(argv, { "--noproxy", "*" }) end
  if dest.provider ~= "openai" then
    body = { model = dest.model, system = instructions, messages = input, stream = false, max_tokens = limit }
    if effort then body.output_config = { effort = effort } end
    if dest.thinking then
      assert(not dest.thinking.budget_tokens or dest.thinking.budget_tokens < limit, "Thinking budget must be below max_output_tokens")
      body.thinking = vim.deepcopy(dest.thinking)
    end
    vim.list_extend(argv, { "-H", "anthropic-version: 2023-06-01" })
  elseif dest.source == "codex" then
    local url, headers = registry.call("fn.openai_codex_request", body, {}, dest.account)
    assert(url == dest.endpoint)
    body.tool_choice, body.parallel_tool_calls = nil, nil
    vim.list_extend(argv, headers)
  else
    body.prompt_cache_key = require("straps.state").codex_session_id()
  end
  if infer then return argv, body end
  return argv, vim.json.encode(body), body.max_tokens or body.max_output_tokens
end

function M.infer_freeze(dest, instructions, data, limit, batch)
  limit = limit or ANSWER_TOKENS
  if batch then
    local entry = provider.model_entry(dest.provider, dest.model, require("straps").config)
    limit = short.output_tokens(entry, limit)
  end
  local argv, body = freeze(dest, instructions, data, limit)
  return argv, body, limit
end

local function check_item(item)
  if item.type == "reasoning" then return end
  assert(item.type == "message" and item.role == "assistant")
  for _, part in ipairs(item.content) do assert(part.type == "output_text") end
end

local function usage(value, observe_usage, messages)
  if value == nil then return end
  local input, output = value.input_tokens, value.output_tokens
  if input == nil or output == nil then return end
  assert(type(input) == "number" and input >= 0 and input % 1 == 0)
  assert(type(output) == "number" and output >= 0 and output % 1 == 0)
  if messages then
    for _, field in ipairs({ "cache_read_input_tokens", "cache_creation_input_tokens" }) do
      local count = value[field] == nil and 0 or value[field]
      assert(type(count) == "number" and count >= 0 and count % 1 == 0)
      input = input + count
    end
  end
  local tokens = { input = input, output = output }
  if observe_usage then observe_usage(tokens) end
  return tokens
end

local function parse(stream, name, infer, observe_usage)
  if name ~= "openai" then
    local msg = vim.json.decode(stream, { luanil = { object = true } })
    local tokens = infer and usage(msg.usage, observe_usage, true) or nil
    assert(msg.type == "message" and msg.role == "assistant" and not msg.error)
    if infer and msg.stop_reason == "refusal" then return nil, false, tokens end
    if msg.stop_reason == "max_tokens" then return nil, true, tokens end
    assert(msg.stop_reason == "end_turn")
    assert(vim.islist(msg.content))
    local answers = vim.tbl_filter(function(block) return block.type ~= "thinking" and block.type ~= "redacted_thinking" end, msg.content)
    assert(#answers == 1 and answers[1].type == "text")
    local text = answers[1].text
    assert(type(text) == "string" and (infer or text:find("%S")))
    return text, false, tokens
  end
  stream = stream:gsub("\r\n", "\n"):gsub("\r", "\n")
  assert(stream:sub(-2) == "\n\n")
  local text, done, pending, seen, tokens, refused
  local function inspect(item)
    if infer and item.type == "message" then
      for _, part in ipairs(item.content) do
        if part.type == "refusal" then refused = true; return end
      end
    end
    check_item(item)
  end
  for line in stream:gmatch("([^\n]*)\n") do
    if line == "" then
      assert(not pending)
      seen = false
    elseif line:match("^data:") then
      assert(not seen)
      seen = true
      local data = line:match("^data:%s*(.*)$")
      assert(not done)
      if data == "[DONE]" then
        assert(text and not pending)
        done = true
      else
        assert(not text)
        local event = vim.json.decode(data, { luanil = { object = true } })
        local kind = event.type
        local response = event.response
        local completed = kind == "response.completed" or kind == "response.done"
        if infer and response and (completed or kind == "response.incomplete" or kind == "response.failed") then
          tokens = usage(response.usage, observe_usage)
        end
        if kind == "response.incomplete" and event.response.incomplete_details.reason == "max_output_tokens" then
          if infer then assert((not pending or pending == kind) and not event.error and not event.response.error) end
          return nil, true, tokens
        end
        assert(not pending or pending == kind)
        pending = nil
        if infer and kind:find("refusal") then refused = true end
        assert(kind:match("^response%.") and (infer or not kind:find("refusal")) and not kind:find("call") and not kind:find("tool"))
        assert(kind ~= "response.failed" and kind ~= "response.incomplete" and not kind:find("cancel") and not event.error)
        if event.item then inspect(event.item) end
        if event.part and event.part.type == "refusal" then assert(infer); refused = true end
        if response then
          assert(not response.error and not response.incomplete_details)
          assert(response.status == "queued" or response.status == "in_progress" or response.status == "completed")
          for _, item in ipairs(response.output or {}) do inspect(item) end
        end
        if completed then
          assert(response.status == "completed" and vim.islist(response.output))
          if refused then return nil, false, tokens end
          for _, item in ipairs(response.output) do
            if item.type == "message" then
              assert(not text and item.status == "completed" and (not item.phase or item.phase == "final_answer"))
              assert(vim.islist(item.content) and #item.content == 1)
              text = item.content[1].text
              assert(type(text) == "string" and (infer or text:find("%S")))
            end
          end
          assert(text)
        end
      end
    elseif line:match("^event:") then
      assert(not text and not pending and not seen)
      pending = assert(line:match("^event:%s*(%S+)$"))
    else
      assert(line:match("^:"))
    end
  end
  return assert(text), false, tokens
end

function M.infer_parse(stream, name, observe_usage)
  return parse(stream, name, true, observe_usage)
end

local function send(ctx, argv, body, resolve, infer)
  local chunks, size, tail = {}, 0, ""
  local timer = assert(vim.uv.new_timer())
  local proc, settled, kill_pending
  local function finish(result, kill)
    if settled then return end
    settled = true
    timer:stop()
    timer:close()
    if kill then
      if proc then pcall(proc.kill, proc, 9) else kill_pending = true end
    end
    resolve(result)
  end
  local function abort() finish(nil, true) end
  local function fail(reason) finish(infer and { error = reason } or nil, true) end
  local function time_out() finish(infer and { error = "Model request timed out" } or { timed_out = true }, true) end
  local function stdout(err, chunk)
    if settled then return end
    if err then return fail("Cannot read model response") end
    if chunk and #chunk > 256 * 1024 - size then return fail("Model response exceeds 256 KiB") end
    if chunk and #chunk > 0 then
      chunks[#chunks + 1], size = chunk, size + #chunk
      if ctx.activity then ctx.activity() end
    end
  end
  local function stderr(err, chunk)
    if err then return fail("Cannot read curl diagnostics") end
    if chunk then tail = (tail .. chunk:sub(-128)):sub(-128) end
  end
  local function exit(result)
    if settled then return end
    if infer then
      if result.code == 28 then return time_out() end
      if result.code ~= 0 or (result.signal or 0) ~= 0 then return finish({ error = "Model request failed" }) end
      local stream = table.concat(chunks)
      local pos, status, retry = stream:match("()\n(%d%d%d)\n([^\r\n]*)$")
      if not pos or status == "000" then return finish({ error = "Missing HTTP status" }) end
      return finish({ stream = stream:sub(1, pos - 1), status = tonumber(status), retry_after = retry ~= "" and retry or nil })
    end
    if result.code == 0 and (result.signal or 0) == 0 and tail:match("\nSTRAPS_HTTP_STATUS:2%d%d\n$") then
      finish(table.concat(chunks))
    elseif result.code == 28 then
      time_out()
    else
      finish(nil)
    end
  end
  ctx.on_cancel(abort)
  if settled then return end
  timer:start(TIMEOUT_SECONDS * 1000, 0, time_out)
  local ok, process = pcall(require("straps.provider_transport").system, argv, { stdin = body, stdout = stdout, stderr = stderr }, exit)
  if not ok then return finish(infer and { error = "Cannot start model request" } or nil) end
  proc = process
  if kill_pending then pcall(proc.kill, proc, 9) end
end

function M.infer_send(ctx, argv, body, resolve)
  return send(ctx, argv, body, resolve, true)
end
function M.prepare(ctx, resolve_options)
  local buf, cancel = ctx.bufnr, ctx.cancelled
  local stage = {}
  local ok, dest = pcall(route, ctx, buf, cancel, resolve_options, stage)
  if not ok then error("Model request unavailable: failed check: " .. stage.check, 0) end
  local function current()
    local valid, value = pcall(route, ctx, buf, cancel, resolve_options)
    return valid and vim.deep_equal(value, dest)
  end
  local used = false
  local function request(instructions, data_json, validate)
    if used then error("Model request route already used", 0) end
    used = true
    local function check()
      local valid, reason = validate()
      if valid ~= true then error(reason or "Model request inputs changed", 0) end
      if not current() then error(unavailable, 0) end
    end
    if not current() then error(unavailable, 0) end
    local built, argv, body, limit = pcall(freeze, dest, instructions, data_json)
    if not built then error("Cannot prepare model request", 0) end
    if #body > 32 * 1024 then error("Model request exceeds 32 KiB", 0) end
    local preview = "Send one request to " .. dest.provider .. "?\nPOST " .. dest.endpoint .. " (" .. dest.source .. ")\n" .. body
    local function present()
      return require("straps.attention").prompt(ctx, "permission", function()
        check()
        return vim.fn.confirm(preview, "&Cancel\n&Send once", 1)
      end)
    end
    local approved = require("straps.relay").confirm(ctx, present, "model request", preview, "Cancel", "Send once", check)
    if approved ~= 2 then error("Model request denied", 0) end
    check()
    local stream = ctx.await(function(resolve)
      if not require("straps.delegation").check_provider(ctx, argv) then error(unavailable, 0) end
      check()
      send(ctx, argv, body, resolve)
    end)
    if type(stream) == "table" then error("Model request failed: no complete answer within " .. TIMEOUT_SECONDS .. " seconds", 0) end
    local parsed, text, cut_off = pcall(parse, stream, dest.provider)
    if parsed and cut_off then error("Model request failed: " .. short.cut_off(limit), 0) end
    if not parsed then error("Model request failed or returned no complete answer", 0) end
    check()
    return text
  end
  return { current = current, request = request }
end

return M
