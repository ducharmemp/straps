local count = 0
local function check(value)
  count = count + 1
  if tonumber(os.getenv("GOAL_CF")) == count then value = not value end
  assert.is_true(value, "goal assertion " .. count)
end

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
local tmp = vim.fn.tempname()
local straps = require("straps").setup({ provider = "openai", session_dir = tmp, render = false })
local model_request = require("straps.model_request")
local provider = require("straps.provider")
local registry = require("straps.registry")
local transport = require("straps.provider_transport")
local state = require("straps.state")
local attention = require("straps.attention")
local call, system, id, confirm, prompt = registry.call, transport.system, state.codex_session_id, vim.fn.confirm, attention.prompt
local buf = state.new_session()
registry.ensure_scope(buf)
local prev = registry.set_active_scope(buf)
local ctx, fixture
local function event(kind, fields)
  fields.type = "response." .. kind
  return "data: " .. vim.json.encode(fields) .. "\n\n"
end
local message = { type = "message", role = "assistant", status = "completed", content = { { type = "output_text", text = "answer" } } }
local complete = event("completed", { response = { status = "completed", output = { message } } })
local reply = { type = "message", role = "assistant", stop_reason = "end_turn", content = { { type = "text", text = "answer" } } }
local function prepare()
  return model_request.prepare(ctx, function() return fixture.options end)
end
local function request(validate, data)
  return prepare().request("review", data or "{}", validate or function() return true end)
end

before_each(function()
  fixture = { source = "env", key = "secret", expires = 1e15, ids = 0, sent = 0, stream = complete, status = "200", kills = 0 }
  local f = fixture
  f.options = { provider = "openai", model = "gpt-6.1-sol", effort = "low" }
  f.proxy = vim.env.http_proxy
  ctx = {
    bufnr = buf, cancelled = function() return f.cancelled end, on_cancel = function(cb) f.cancel = cb end,
    await = function(start)
      local result
      start(function(value) result = value end)
      if f.running then f.cancelled = true; f.cancel() end
      return result
    end,
  }
  registry.call = function(name, opts, ...)
    if name == "fn.openai_api_key" then
      f.refresh = opts.refresh
      return f.key, f.source, f.source == "codex" and "account-secret" or nil
    elseif name == "fn.anthropic_api_key" or name == "fn.llamacpp_api_key" then
      f.lookup = name
      return f.key, f.source
    elseif name == "fn.openai_codex_credential" then
      return { access = f.key, account_id = "account-secret", expires = f.expires }
    end
    return call(name, opts, ...)
  end
  state.codex_session_id = function(b)
    f.buf, f.ids = b, f.ids + 1
    return "fresh-id"
  end
  attention.prompt = function(context, kind, fn)
    f.attention = context == ctx and kind == "permission"
    return fn()
  end
  vim.fn.confirm = function(preview, _, default)
    f.preview, f.default = preview, default
    if f.change then f.change() end
    return f.choice or 2
  end
  transport.system = function(argv, opts, exit)
    f.argv, f.body, f.sent = argv, opts.stdin, f.sent + 1
    if f.running then return { kill = function() f.kills = f.kills + 1 end } end
    if f.stop then f.cancelled = true; f.cancel() end
    opts.stdout(nil, f.stream:sub(1, 10))
    opts.stdout(nil, f.stream:sub(11))
    opts.stderr(nil, "\nSTRAPS_HTTP_STATUS:" .. f.status .. "\n")
    exit({ code = f.code or 0 })
    return { kill = function() f.kills = f.kills + 1 end }
  end
end)

after_each(function()
  registry.call, transport.system, state.codex_session_id, vim.fn.confirm, attention.prompt = call, system, id, confirm, prompt
  straps.config.openai_base_url, straps.config.base_url, straps.config.llamacpp_base_url, straps.config.llamacpp_model = nil, nil, nil, nil
  vim.env.http_proxy = fixture.proxy
  vim.b[buf].straps_parent = nil
end)

it("names the preparation check without disclosing its input or exception", function()
  local function fails(label)
    local ok, err = pcall(prepare)
    check(not ok and err == "Model request unavailable: failed check: " .. label)
  end
  vim.b[buf].straps_parent = 1
  fails("parentless session")
  vim.b[buf].straps_parent = nil
  straps.config.openai_base_url = "https://secret.invalid"
  fails("provider endpoint")
  straps.config.openai_base_url = nil
  fixture.source, fixture.expires = "codex", 0
  fails("Codex credential expiry")
  registry.call = function() error("secret") end
  fails("OpenAI credential lookup")
end)

for _, source in ipairs({ "env", "codex" }) do
  it("sends one approved frozen request via " .. source, function()
    local f = fixture
    f.source = source
    local prepared = prepare()
    check(prepared.current() and f.ids == 0)
    local answer = prepared.request("review", "{}", function() return true end)
    check(answer == "answer" and f.sent == 1)
    check(f.attention and f.default == 1 and not f.preview:find("secret", 1, true))
    local url = source == "env" and "https://api.openai.com/v1/responses" or "https://chatgpt.com/backend-api/codex/responses"
    check(f.preview:sub(-#f.body) == f.body and f.preview:find("POST " .. url, 1, true) ~= nil)
    check(f.ids == 1 and f.buf == nil and f.refresh == false)
    local body = vim.json.decode(f.body)
    check(body.model == "gpt-6.1-sol" and body.reasoning.effort == "low" and body.prompt_cache_key == "fresh-id")
    check(body.instructions == "review" and vim.deep_equal(body.input, { { role = "user", content = "{}" } }))
    check(not body.tools and not body.tool_choice and not body.previous_response_id and body.store == false)
    if source == "codex" then
      check(body.max_output_tokens == nil and vim.tbl_contains(f.argv, "session-id: fresh-id"))
      check(vim.tbl_contains(f.argv, "https://chatgpt.com/backend-api/codex/responses"))
    else
      check(body.max_output_tokens == 9216 and vim.tbl_contains(f.argv, "https://api.openai.com/v1/responses"))
    end
    check(not pcall(prepared.request, "review", "{}", function() return true end) and f.sent == 1)
  end)
end

it("rejects denial, credential changes, expiry and custom origins", function()
  local f = fixture
  f.choice = 1
  check(not pcall(request) and f.sent == 0)
  f.choice, f.change = 2, function() f.key = "changed" end
  check(not pcall(request) and f.sent == 0)
  f.source, f.change = "codex", function() f.expires = 0 end
  check(not pcall(request) and f.sent == 0)
  check(not pcall(prepare))
  f.source = "oauth"
  check(not pcall(prepare))
  f.source = "stored"
  local prepared = prepare()
  straps.config.openai_base_url = "https://example.org"
  check(prepared.current() == false and not pcall(prepare))
end)

local function shadow(name)
  local other = state.new_session()
  registry.ensure_scope(other)
  registry.set_active_scope(other)
  ctx.bufnr = other
  local before = prepare().current()
  registry.define({ name = name, kind = "fn", source = "return function() end" }, { scope = other })
  fixture.refresh, fixture.lookup = nil, nil
  local ok = pcall(prepare)
  registry.set_active_scope(buf)
  ctx.bufnr = buf
  vim.api.nvim_buf_delete(other, { force = true })
  check(before and not ok and fixture.refresh == nil and fixture.lookup == nil)
end

it("rejects session overrides before credential resolution", function()
  shadow("fn.provider")
  for _, name in ipairs({ "anthropic", "llamacpp" }) do
    fixture.options = { provider = name, model = "custom" }
    shadow("fn.anthropic_messages")
    shadow("fn." .. name .. "_api_key")
    local slot = provider.provider_slot(name)
    local saved = slot.key_env
    slot.key_env, fixture.lookup = { "OTHER_KEY" }, nil
    local ok = pcall(prepare)
    slot.key_env = saved
    check(not ok and fixture.lookup == nil)
  end
end)

it("rejects child sessions without the plugin guard", function()
  local prepared = prepare()
  vim.b[buf].straps_parent = 1
  check(not prepared.current() and not pcall(prepare))
  check(fixture.sent == 0)
end)

it("checks current options against the frozen selection", function()
  local f = fixture
  f.options = { provider = "openai", model = "custom" }
  check(request() == "answer")
  local body = vim.json.decode(f.body)
  check(body.model == "custom" and body.reasoning == nil)
  local prepared = prepare()
  f.options.effort = "low"
  check(not prepared.current())
  f.options.effort, f.options.model = nil, "other"
  check(not prepared.current())
  f.options.model, f.options.provider = "custom", "anthropic"
  check(not prepared.current())
  f.options = nil
  check(prepared.current() == false and not pcall(prepare))
end)

for _, name in ipairs({ "anthropic", "llamacpp" }) do
  it("sends one approved Messages request via " .. name, function()
    local f = fixture
    f.options, f.source, f.stream = { provider = name, model = "custom" }, "stored", vim.json.encode(reply)
    local origin = name == "anthropic" and "https://api.anthropic.com" or "https://models.example.org:8443"
    if name == "llamacpp" then straps.config.llamacpp_base_url = origin end
    check(request() == "answer" and f.sent == 1 and f.lookup == "fn." .. name .. "_api_key")
    local endpoint = origin .. "/v1/messages"
    local body = vim.json.decode(f.body)
    check(f.preview:sub(-#f.body) == f.body and f.preview:find("POST " .. endpoint, 1, true) ~= nil and not f.preview:find("secret"))
    check(table.concat(f.argv, " "):find("-X POST " .. endpoint, 1, true) ~= nil)
    check(vim.tbl_contains(f.argv, name == "anthropic" and "x-api-key: secret" or "Authorization: Bearer secret"))
    if name == "anthropic" then check(vim.tbl_contains(f.argv, "anthropic-version: 2023-06-01")) end
    check(body.model == "custom" and body.system == "review" and body.max_tokens == 9216 and body.output_config == nil and not body.stream and not body.tools)
    check(vim.deep_equal(body.messages, { { role = "user", content = "{}" } }))
    local prepared = prepare()
    f.key = "changed"
    check(not prepared.current())
    f.key = "secret"
    straps.config[name == "anthropic" and "base_url" or "llamacpp_base_url"] = "https://other.example.org"
    check(not prepared.current())
    if name == "anthropic" then check(not pcall(prepare)) end
  end)

  it("asks for low effort and names the output limit that cuts off a reply from " .. name, function()
    local f, key = fixture, name == "anthropic" and "models" or "llamacpp_models"
    local saved = straps.config[key]
    straps.config[key] = { { id = "custom", thinking = "adaptive", max_output = 5000 } }
    f.options, f.stream = { provider = name, model = "custom" }, vim.json.encode(vim.tbl_extend("force", reply, { stop_reason = "max_tokens" }))
    local ok, err = pcall(request)
    straps.config[key] = saved
    local body = vim.json.decode(f.body)
    check(body.output_config.effort == "low" and body.max_tokens == 5000)
    check(not ok and err == "Model request failed: the model reached its output limit of 5000 tokens before it finished")
  end)

  it("accepts one answer after thinking blocks from " .. name, function()
    local f = fixture
    f.options = { provider = name, model = "custom" }
    local thinking = { { type = "thinking", thinking = "", signature = "s" }, { type = "redacted_thinking", data = "d" } }
    f.stream = vim.json.encode(vim.tbl_extend("force", reply, { content = { thinking[1], thinking[2], reply.content[1] } }))
    check(request() == "answer" and f.sent == 1)
    f.stream = vim.json.encode(vim.tbl_extend("force", reply, { content = thinking }))
    check(not pcall(request) and f.sent == 2)
  end)

  it("rejects incomplete or extra Messages output from " .. name, function()
    local f = fixture
    f.options = { provider = name, model = "custom" }
    for i, invalid in ipairs({ { stop_reason = "max_tokens" }, { stop_reason = "refusal" }, { role = "user" },
      { content = { { type = "tool_use", text = "answer" } } }, { content = { reply.content[1], reply.content[1] } },
      { content = { { type = "text", text = "  " } } } }) do
      f.stream = vim.json.encode(vim.tbl_extend("force", reply, invalid))
      check(not pcall(request) and f.sent == i)
    end
    f.stream = vim.json.encode(reply) .. string.rep(" ", 256 * 1024)
    check(not pcall(request) and f.kills == 1)
  end)
end

it("names the output limit that cuts off an OpenAI reply", function()
  fixture.stream = event("incomplete", { response = { status = "incomplete", incomplete_details = { reason = "max_output_tokens" } } })
  local ok, err = pcall(request)
  check(not ok and err == "Model request failed: the model reached its output limit of 9216 tokens before it finished")
  fixture.stream = event("incomplete", { response = { status = "incomplete", incomplete_details = { reason = "content_filter" } } })
  ok, err = pcall(request)
  check(not ok and err == "Model request failed or returned no complete answer")
end)

it("names the time limit when no complete answer arrives", function()
  local late = "Model request failed: no complete answer within 60 seconds"
  fixture.code = 28
  local ok, err = pcall(request)
  check(not ok and err == late)
  fixture.code = 7
  ok, err = pcall(request)
  check(not ok and err == "Model request failed or returned no complete answer")
  local new_timer, killed = vim.uv.new_timer, 0
  local expire
  vim.uv.new_timer = function() return { start = function(_, ms, _, cb) check(ms == 60000); expire = cb end, stop = function() end, close = function() end } end
  transport.system = function() return { kill = function() killed = killed + 1 end } end
  local await = ctx.await
  ctx.await = function(start)
    local result
    start(function(value) result = value end)
    expire()
    return result
  end
  ok, err = pcall(request)
  vim.uv.new_timer, ctx.await = new_timer, await
  check(not ok and err == late and killed == 1)
end)

it("asks an OpenAI reasoning model for low effort unless the plugin sets one", function()
  local saved = straps.config.openai_models
  straps.config.openai_models = { { id = "gpt-6.1-sol", reasoning = true } }
  local sent = {}
  for _, effort in ipairs({ "none", "off", "high" }) do
    fixture.options = { provider = "openai", model = "gpt-6.1-sol", effort = effort ~= "none" and effort or nil }
    check(request() == "answer")
    sent[effort] = (vim.json.decode(fixture.body).reasoning or {}).effort or "omitted"
  end
  straps.config.openai_models = saved
  check(vim.deep_equal(sent, { none = "low", off = "omitted", high = "high" }))
end)

it("uses the configured local model, bypasses proxies and detects key changes", function()
  local f = fixture
  f.options, f.key, f.source, f.stream = { provider = "llamacpp" }, nil, nil, vim.json.encode(reply)
  check(not pcall(prepare))
  straps.config.llamacpp_model = "local-model"
  vim.env.http_proxy = "http://proxy.example.org:3128"
  local prepared = prepare()
  check(request() == "answer" and vim.json.decode(f.body).model == "local-model")
  local argv = table.concat(f.argv, " ")
  check(argv:find("--noproxy *", 1, true) ~= nil and vim.tbl_contains(f.argv, "--globoff"))
  check(vim.tbl_contains(f.argv, "http://127.0.0.1:8080/v1/messages") and not argv:find("Authorization", 1, true))
  check(f.preview:lower():find("unauthenticated", 1, true) ~= nil)
  f.key, f.source = "secret", "env"
  check(not prepared.current())
  local keyed = prepare()
  f.key, f.source = nil, nil
  check(not keyed.current())
  straps.config.llamacpp_model = "changed"
  check(not prepared.current())
end)

it("rejects unsafe llama.cpp destinations before disclosure", function()
  fixture.options = { provider = "llamacpp", model = "custom" }
  for _, url in ipairs({ "http://example.org", "http://127.0.0.1.example.org", "http://127.0.0.1@other.example.org",
    "https://name:pass@example.org", "https://example.org/{a,b}", "https://example.org/[1-2]", "https://example.org/?query" }) do
    straps.config.llamacpp_base_url = url
    check(not pcall(prepare) and not fixture.preview and fixture.sent == 0)
  end
end)

it("validates before preview, after approval, at dispatch and on acceptance", function()
  for stage = 1, 4 do
    local n = 0
    local ok, err = pcall(request, function() n = n + 1; return n ~= stage, "changed" end)
    check(not ok and err == "changed" and (fixture.preview ~= nil) == (stage > 1) and fixture.sent == (stage == 4 and 1 or 0))
  end
end)

it("kills the running transport once at the deadline", function()
  local f, new_timer = fixture, vim.uv.new_timer
  local delay, expire, resolutions = nil, nil, 0
  f.running = true
  vim.uv.new_timer = function()
    return { start = function(_, ms, _, cb) delay, expire = ms, cb end, stop = function() end, close = function() end }
  end
  ctx.await = function(start)
    start(function() resolutions = resolutions + 1 end)
    local pending = resolutions == 0 and f.kills == 0
    expire()
    f.expired = pending and resolutions == 1 and f.kills == 1
    f.cancel()
  end
  local ok, err = pcall(request)
  vim.uv.new_timer = new_timer
  check(not ok and err == "Model request failed or returned no complete answer")
  check(delay == 60000 and table.concat(f.argv, " "):find("--max-time 60 ", 1, true) ~= nil)
  check(f.expired)
  check(resolutions == 1 and f.kills == 1 and f.sent == 1)
end)
it("caps body and stream and kills on cancellation", function()
  local f = fixture
  check(not pcall(request, nil, string.rep("a", 32768)) and not f.preview and f.sent == 0)
  f.stream = complete .. string.rep("\n", 256 * 1024 - #complete)
  check(request() == "answer" and f.kills == 0)
  f.stream = f.stream .. "\n"
  check(not pcall(request) and f.kills == 1)
  f.stop, f.stream = true, complete
  check(not pcall(request) and f.kills == 2)
  f.cancelled, f.stop, f.running = false, false, true
  check(not pcall(request) and f.kills == 3)
end)

it("rejects refusals, tool calls, incomplete streams and HTTP errors without retries", function()
  local f = fixture
  for i, stream in ipairs({ event("refusal.delta", {}) .. complete, event("output_item.added", { item = { type = "function_call" } }) .. complete,
    event("incomplete", {}), event("output_text.delta", { delta = "answer" }), complete:gsub("output_text", "refusal"),
    complete:gsub('"completed"', '"incomplete"'), complete .. complete, "data: broken\n\n", complete .. "event: response.failed\n",
    "event: response.failed\n" .. complete, complete:sub(1, -3), complete:sub(1, -2), event("cancelled", {}) .. complete,
    event("created", { response = { status = "cancelled" } }) .. complete }) do
    f.stream = stream
    check(not pcall(request) and f.sent == i)
  end
  f.stream, f.status = complete, "429"
  check(not pcall(request) and f.sent == 15)
  f.stream, f.status = "event: response.completed\n" .. complete .. "data: [DONE]\n\n", "200"
  check(request() == "answer" and f.sent == 16)
end)

teardown(function()
  registry.set_active_scope(prev)
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.fn.delete(tmp, "rf")
  print("GOAL_ASSERTIONS=" .. count)
end)
