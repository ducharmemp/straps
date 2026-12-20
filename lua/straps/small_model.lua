local M = {}
local registry = require("straps.registry")
local provider = require("straps.provider")
local api = "https://api.openai.com"
local unavailable = "Small model unavailable: check session, stock provider, model, endpoint and credentials"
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

local function openai_route()
  for _, name in ipairs({ "openai_oauth_credential", "openai_codex_credential", "openai_codex_request",
    "openai_oauth_refresh", "openai_codex_refresh" }) do
    assert(registry.is_default("fn." .. name))
  end
  local key, source, account = registry.call("fn.openai_api_key", { refresh = false, base_url = api })
  local headers = provider.auth_headers("openai", key)
  assert(#headers == 2)
  local endpoint, expires = api .. "/v1/responses"
  if source == "codex" then
    local cred = registry.call("fn.openai_codex_credential")
    expires = tonumber(cred.expires)
    assert(expires > require("straps.oauth").now_ms() and cred.access == key and cred.account_id == account)
    assert(type(account) == "string" and account:match("^[%w_%-]+$"))
    endpoint = "https://chatgpt.com/backend-api/codex/responses"
  else
    assert(source == "stored" or source == "env")
  end
  return { endpoint = endpoint, headers = headers, account = account, source = source, expires = expires }
end

local function route(ctx, buf, cancel, resolve_options)
  assert(buf > 0 and ctx.bufnr == buf and vim.api.nvim_buf_is_loaded(buf) and registry.active_scope() == buf)
  assert(ctx.cancelled == cancel and not cancel() and not registry.authorization_active())
  assert(not registry.scope_parent(buf) and vim.b[buf].straps_parent == nil and not registry.granted(buf)["spawn:gated"])
  for _, name in ipairs({ "provider", "provider_pref", "model_pref", "api_key_store" }) do assert(registry.is_default("fn." .. name)) end
  local opts = resolve_options()
  local name, model, effort = opts.provider, opts.model, opts.effort
  local cfg = require("straps").config
  assert(environments[name] and registry.is_default("fn.provider_" .. name))
  local slot = provider.provider_slot(name)
  assert(slot.key_fn == "fn." .. name .. "_api_key" and registry.is_default(slot.key_fn))
  assert(slot.key_required == (name ~= "llamacpp") and vim.deep_equal(slot.key_env, environments[name]))
  assert(slot.auth_header == (name == "anthropic" and "x-api-key" or "bearer"))
  assert(slot.base_url_key == (name == "anthropic" and "base_url" or name .. "_base_url"))
  if name == "llamacpp" then
    assert(slot.default_base_url == "http://127.0.0.1:8080" and slot.model_key == "llamacpp_model")
    assert(slot.buf_model_var == "straps_llamacpp_model" and slot.default_model == nil)
    if model == nil then model = provider.resolve_model(name, buf, cfg) end
  end
  assert(type(model) == "string" and model ~= "" and not model:find("[%s%c]"))
  assert(effort == nil or (name == "openai" and vim.tbl_contains({ "off", "low", "medium", "high" }, effort)))
  local base = provider.base_url(name, cfg)
  local dest
  if name == "openai" then
    assert(base == api)
    dest = openai_route()
  else
    assert(registry.is_default("fn.anthropic_messages"))
    local loopback = false
    if name == "llamacpp" then loopback = llama_loopback(base) else assert(base == "https://api.anthropic.com") end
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
  return dest
end

local function freeze(dest, instructions, data)
  assert(type(instructions) == "string" and instructions ~= "" and type(data) == "string" and data ~= "")
  local input = { { role = "user", content = data } }
  local body = { model = dest.model, instructions = instructions, input = input, store = false, stream = true, max_output_tokens = 1024 }
  if dest.effort and dest.effort ~= "off" then body.reasoning = { effort = dest.effort } end
  local argv = { "curl", "-q", "-sS", "-N", "--max-time", "60", "-X", "POST", dest.endpoint,
    "-H", "Content-Type: application/json", "--data-binary", "@-", "-w", "%{stderr}\nSTRAPS_HTTP_STATUS:%{http_code}\n" }
  vim.list_extend(argv, dest.headers)
  argv[#argv + 1] = "--globoff"
  if dest.loopback then vim.list_extend(argv, { "--noproxy", "*" }) end
  if dest.provider ~= "openai" then
    body = { model = dest.model, system = instructions, messages = input, max_tokens = 1024, stream = false }
    vim.list_extend(argv, { "-H", "anthropic-version: 2023-06-01" })
  elseif dest.source == "codex" then
    local url, headers = registry.call("fn.openai_codex_request", body, {}, dest.account)
    assert(url == dest.endpoint)
    body.tool_choice, body.parallel_tool_calls = nil, nil
    vim.list_extend(argv, headers)
  else
    body.prompt_cache_key = require("straps.state").codex_session_id()
  end
  return argv, vim.json.encode(body)
end

local function check_item(item)
  if item.type == "reasoning" then return end
  assert(item.type == "message" and item.role == "assistant")
  for _, part in ipairs(item.content) do assert(part.type == "output_text") end
end

local function parse(stream, name)
  if name ~= "openai" then
    local msg = vim.json.decode(stream, { luanil = { object = true } })
    assert(msg.type == "message" and msg.role == "assistant" and msg.stop_reason == "end_turn" and not msg.error)
    assert(vim.islist(msg.content) and #msg.content == 1 and msg.content[1].type == "text")
    local text = msg.content[1].text
    assert(type(text) == "string" and text:find("%S"))
    return text
  end
  stream = stream:gsub("\r\n", "\n"):gsub("\r", "\n")
  assert(stream:sub(-2) == "\n\n")
  local text, done, pending, seen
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
        assert(not pending or pending == kind)
        pending = nil
        assert(kind:match("^response%.") and not kind:find("refusal") and not kind:find("call") and not kind:find("tool"))
        assert(kind ~= "response.failed" and kind ~= "response.incomplete" and not kind:find("cancel") and not event.error)
        if event.item then check_item(event.item) end
        if event.part then assert(event.part.type ~= "refusal") end
        local response = event.response
        if response then
          assert(not response.error and not response.incomplete_details)
          assert(response.status == "queued" or response.status == "in_progress" or response.status == "completed")
          for _, item in ipairs(response.output or {}) do check_item(item) end
        end
        if kind == "response.completed" or kind == "response.done" then
          assert(response.status == "completed" and vim.islist(response.output))
          for _, item in ipairs(response.output) do
            if item.type == "message" then
              assert(not text and item.status == "completed" and (not item.phase or item.phase == "final_answer"))
              assert(vim.islist(item.content) and #item.content == 1)
              text = item.content[1].text
              assert(type(text) == "string" and text:find("%S"))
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
  return assert(text)
end

local function send(ctx, argv, body, resolve)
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
  local function stdout(err, chunk)
    if settled then return end
    if err or (chunk and #chunk > 256 * 1024 - size) then return abort() end
    if chunk and #chunk > 0 then
      chunks[#chunks + 1], size = chunk, size + #chunk
      if ctx.activity then ctx.activity() end
    end
  end
  local function stderr(err, chunk)
    if err then return abort() end
    if chunk then tail = (tail .. chunk:sub(-128)):sub(-128) end
  end
  local function exit(result)
    if settled then return end
    if result.code == 0 and (result.signal or 0) == 0 and tail:match("\nSTRAPS_HTTP_STATUS:2%d%d\n$") then
      finish(table.concat(chunks))
    else
      finish(nil)
    end
  end
  ctx.on_cancel(abort)
  if settled then return end
  timer:start(60000, 0, abort)
  local ok, process = pcall(require("straps.provider_transport").system, argv, { stdin = body, stdout = stdout, stderr = stderr }, exit)
  if not ok then return finish(nil) end
  proc = process
  if kill_pending then pcall(proc.kill, proc, 9) end
end

function M.prepare(ctx, resolve_options)
  local buf, cancel = ctx.bufnr, ctx.cancelled
  local ok, dest = pcall(route, ctx, buf, cancel, resolve_options)
  if not ok then error(unavailable, 0) end
  local function current()
    local valid, value = pcall(route, ctx, buf, cancel, resolve_options)
    return valid and vim.deep_equal(value, dest)
  end
  local used = false
  local function request(instructions, data_json, validate)
    if used then error("Small model already requested", 0) end
    used = true
    local function check()
      local valid, reason = validate()
      if valid ~= true then error(reason or "Small model inputs changed", 0) end
      if not current() then error(unavailable, 0) end
    end
    if not current() then error(unavailable, 0) end
    local built, argv, body = pcall(freeze, dest, instructions, data_json)
    if not built then error("Cannot prepare small model request", 0) end
    if #body > 32 * 1024 then error("Small model request exceeds 32 KiB", 0) end
    local preview = "Send one request to " .. dest.provider .. "?\nPOST " .. dest.endpoint .. " (" .. dest.source .. ")\n" .. body
    local approved = require("straps.attention").prompt(ctx, "permission", function()
      check()
      return vim.fn.confirm(preview, "&Cancel\n&Send once", 1)
    end)
    if approved ~= 2 then error("Small model request denied", 0) end
    check()
    local stream = ctx.await(function(resolve)
      if not require("straps.delegation").check_provider(ctx, argv) then error(unavailable, 0) end
      check()
      send(ctx, argv, body, resolve)
    end)
    local parsed, text = pcall(parse, stream, dest.provider)
    if not parsed then error("Small model request failed or returned no complete answer", 0) end
    check()
    return text
  end
  return { current = current, request = request }
end

return M
