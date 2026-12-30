local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
vim.fn.mkdir(vim.env.XDG_CONFIG_HOME, "p")
vim.env.ANTHROPIC_API_KEY, vim.env.OPENAI_API_KEY = "testing-a", "testing-b"
local straps = require("straps").setup({})
local reg, provider = require("straps.registry"), require("straps.provider")
local png = vim.base64.decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/l1sAAAAASUVORK5CYII=")
local meta = { bytes = #png, width = 1, height = 1 }
local function check(ok) assert.is_true(ok) end

describe("one-shot native PNG transport", function()
  local buf, ctx, req, calls, claims, send, mode, original, seen, log, previous
  local header, header_mode, header_data, cancelled, cancel, kills, exit, timer_start, timer_close, new_timer
  local emitted, before_http, resolved, before_late_exit, header_after_kill, timer_arms
  local account, access = "private-account-fixture", "private-access-fixture"
  local function codex()
    reg.call("fn.openai_codex_credential", { account_id = account, refresh = "private-refresh-fixture", access = access,
      expires = require("straps.oauth").now_ms() + 1000000 })
  end
  before_each(function()
    buf = vim.api.nvim_create_buf(false, true)
    previous = reg.set_active_scope(buf)
    calls, claims, mode, log = 0, 0, "success", {}
    cancelled, kills, header, exit, timer_start, timer_close, cancel = false, 0, nil, nil, nil, nil, nil
    emitted, before_http, resolved, before_late_exit, header_after_kill, timer_arms = {}, nil, 0, nil, nil, 0
    new_timer = vim.uv.new_timer
    vim.uv.new_timer = function() return { start = function(_, _, _, cb) timer_start = cb; timer_arms = timer_arms + 1 end,
      stop = function() end, close = function() timer_close = true end } end
    ctx = { bufnr = buf, cancelled = function() return cancelled end,
      emit = function(delta) emitted[#emitted + 1] = delta end, on_cancel = function(cb) cancel = cb end,
      await = function(start)
        local res
        start(function(v) resolved = resolved + 1; if res == nil then res = v end end)
        if mode == "cancel" then cancelled = true; cancel() end
        if mode == "timeout" then timer_start() end
        if exit then
          before_late_exit, header_after_kill = resolved, vim.uv.fs_stat(header)
          exit()
        end
        return res
      end }
    req = { messages = { { role = "user", content = { { type = "text", text = "inspect" } } } } }
    straps.config.provider, straps.config.model, straps.config.openai_model = "anthropic", "claude-sonnet-4-6", "gpt-5"
    straps.config.context_management = { enabled = true }
    straps.config.gzip = true
    reg.define({ name = "fn.log", kind = "fn", source = "return function(event) _G.png_log(event) end" })
    _G.png_log = function(event) log[#log+1] = event end
    original = vim.system
    vim.system = function(argv, opts, done)
      calls = calls + 1
      seen = { argv = argv, opts = opts, body = vim.json.decode(opts.stdin) }
      for i, arg in ipairs(argv) do if arg == "--header" then header = argv[i + 1]:sub(2) end end
      if header then
        header_mode = vim.fn.getfperm(header)
        header_data = table.concat(vim.fn.readfile(header), "\n")
      end
      if mode == "spawn" then error("PRIVATE_REFLECTION") end
      local function push(event) opts.stdout(nil, "data: " .. vim.json.encode(event) .. "\n\n") end
      local text = mode == "success" and "visible reply" or "PRIVATE_REFLECTION"
      if mode == "400" then
        opts.stdout(nil, '{"error":{"code":"context_length_exceeded","message":"PRIVATE_REFLECTION"}}')
      else
        if straps.config.provider == "openai" then
          push({ type = "response.output_text.delta", delta = text })
        else
          push({ type = "content_block_start", index = 0, content_block = { type = "text" } })
          push({ type = "content_block_delta", index = 0, delta = { type = "text_delta", text = text } })
          if mode == "invalid-json" then opts.stdout(nil, "data: {\n\n") end
          if mode == "missing-type" then push({}) end
          if mode == "bad-index" then push({ type = "content_block_delta", index = 9 }) end
          if mode ~= "open-block" then push({ type = "content_block_stop", index = 0 }) end
          push({ type = "message_delta", delta = { stop_reason = "end_turn" } })
        end
        if mode == "sse" then
          push({ type = "error", error = { code = "server_error", message = "PRIVATE_REFLECTION" } })
        elseif mode == "long-line" then
          opts.stdout(nil, string.rep("x", 32768))
        elseif mode ~= "unterminated" then
          push({ type = straps.config.provider == "openai" and "response.completed" or "message_stop",
            response = { status = "completed" } })
        end
      end
      before_http = { #emitted, resolved }
      local function finish(status, code)
        opts.stderr(nil, "PRIVATE_REFLECTION\nSTRAPS_HTTP_STATUS:200\n")
        opts.stderr(nil, string.rep("x", 256) .. "\nSTRAPS_HTTP_STA")
        if status then opts.stderr(nil, "TUS:" .. status .. "\n") end
        done({ code = code })
      end
      local proc = { kill = function() kills = kills + 1 end }
      if mode == "timeout" or mode == "cancel" then
        exit = function() push({ type = "response.output_text.delta", delta = "late output" }); finish("200", 0) end
        return proc
      end
      if mode == "oversize" then opts.stdout(nil, string.rep("x", 4 * 1024 * 1024)) end
      if mode == "read-error" then opts.stdout("PRIVATE_REFLECTION") end
      if mode == "stderr-error" then opts.stderr("PRIVATE_REFLECTION") end
      local status = tonumber(mode) and mode or "200"
      if mode == "no-status" then status = nil end
      local code = ((tonumber(mode) or 0) >= 400 or mode == "curl-error") and 22 or 0
      finish(status, code)
      return proc
    end
    send = function(dest)
      return provider.send_image(req, ctx, dest or assert(provider.image_destination(buf)), function() claims = claims + 1; return png end, meta)
    end
  end)
  after_each(function()
    vim.uv.new_timer = new_timer
    reg.set_active_scope(previous)
    vim.api.nvim_buf_delete(buf, { force = true })
    vim.system, _G.png_log = original, nil
    straps.config.base_url = nil
    vim.env.OPENAI_API_KEY = "testing-b"
    reg.call("fn.openai_oauth_credential", false)
    reg.call("fn.openai_codex_credential", false)
  end)

  for _, route in ipairs({ "anthropic", "openai", "codex" }) do
    it("posts once to " .. route .. " without exposing the image to logging or preflight", function()
      straps.config.provider = route == "codex" and "openai" or route
      if route == "codex" then codex() end
      reg.define({ name = "fn.context_budget", kind = "fn", source = 'return function() error("unexpected budget hook") end' })
      local result = send()
      assert.are.same({ 0, 0 }, before_http)
      assert.equals(1, resolved)
      assert.equals(1, timer_arms)
      assert.are.same({ { type = "text_delta", text = "visible reply", output_index = 0, content_index = 0 } }, emitted)
      assert.are.same({ { type = "text", text = "visible reply", output_index = 0 } }, result.content)
      assert.is_true(result.complete)
      local item = route == "anthropic" and seen.body.messages[1].content[2] or seen.body.input[1].content[2]
      assert.is_nil(item.detail)
      check((item.image_url or item.source.data) == (route == "anthropic" and "" or "data:image/png;base64,") .. vim.base64.encode(png))
      check(calls == 1 and claims == 1 and result.model == seen.body.model)
      check(#log == 0 and not vim.inspect(req):find("image", 1, true))
      check(seen.argv[2] == "-q" and seen.opts.clear_env and not seen.opts.env.HTTPS_PROXY)
      local args = table.concat(seen.argv, " ")
      check(args:find("--noproxy * --proxy  --proto =https --max-redirs 0 --retry 0 --fail", 1, true) ~= nil)
      local url = ({ anthropic = "https://api.anthropic.com/v1/messages", openai = "https://api.openai.com/v1/responses",
        codex = "https://chatgpt.com/backend-api/codex/responses" })[route]
      check(vim.list_contains(seen.argv, url))
      assert.are.same({}, seen.opts.env)
      for _, secret in ipairs({ "testing-a", "testing-b", access, account, "private-refresh-fixture", png, vim.base64.encode(png) }) do
        check(not args:find(secret, 1, true))
      end
      assert.equals("rw-------", header_mode)
      local auth = ({ anthropic = "x-api-key: testing-a", openai = "Authorization: Bearer testing-b",
        codex = "Authorization: Bearer " .. access .. "\nchatgpt-account-id: " .. account })[route]
      assert.equals(auth:lower(), header_data:lower())
      check(vim.uv.fs_stat(header) == nil)
      for _, arg in ipairs(seen.argv) do check(arg ~= "--location" and arg ~= "--location-trusted" and arg ~= "-L") end
    end)
  end
  for _, provider_name in ipairs({ "anthropic", "openai", "codex" }) do
    local outcomes = { "401", "429", "500", "400", "302", "no-status", "curl-error", "sse", "unterminated",
      "oversize", "read-error", "stderr-error", "spawn", "timeout", "cancel" }
    if provider_name == "anthropic" then
      vim.list_extend(outcomes, { "invalid-json", "missing-type", "bad-index", "open-block", "long-line" })
    end
    for _, outcome in ipairs(outcomes) do
      it("suppresses " .. outcome .. " body and retries for " .. provider_name, function()
        mode, straps.config.provider = outcome, provider_name == "codex" and "openai" or provider_name
        if provider_name == "codex" then codex() end
        local ok, result = pcall(send)
        if outcome == "cancel" then check(ok and result.stop_reason == "cancelled")
        else check(not ok and result == "PNG request failed; check the provider, credentials and input allowance") end
        local kill = ({ timeout = true, cancel = true, oversize = true, ["read-error"] = true, ["stderr-error"] = true })[outcome]
        assert.equals(kill and 1 or 0, kills)
        if outcome ~= "spawn" then assert.are.same({ 0, 0 }, before_http) end
        if outcome == "timeout" or outcome == "cancel" then
          assert.equals(1, before_late_exit)
          assert.is_nil(header_after_kill)
        end
        assert.equals(1, resolved)
        assert.are.same({}, emitted)
        check(timer_close == true)
        check(header ~= nil and vim.uv.fs_stat(header) == nil)
        check(calls == 1 and claims == 1 and #log == 0)
      end)
    end
  end
  local function image(receipt, call_id)
    return { receipt = receipt, call_id = call_id, media_type = call_id and "image/jpeg" or "image/png",
      width = 1, height = 1, bytes = 3, encoded = call_id and "QUJD" or "REVG" }
  end
  for _, name in ipairs({ "openai", "anthropic" }) do
    it("places images at user and tool receipts for " .. name, function()
      straps.config.provider = name
      req.messages = {
        { role = "user", content = { { type = "text", text = "start[A]" }, { type = "text", text = "mid[B]end" } } },
        { role = "assistant", content = { { type = "tool_use", id = "id", name = "view" } } },
        { role = "user", content = { { type = "tool_result", tool_use_id = "id", content = "before[C]after" } } },
      }
      local images = { image("[A]"), image("[B]"), image("[C]", "id") }
      ctx.persistent_images = vim.deepcopy(images)
      for _, item in ipairs(ctx.persistent_images) do item.encoded = nil end
      provider.send_attachments(req, ctx, provider.image_destination(buf, true), function() return images end)
      local anthropic = name == "anthropic"
      local user = (seen.body.messages or seen.body.input)[1].content
      local tool = anthropic and seen.body.messages[3].content[1].content or seen.body.input[3].output
      local function contents(parts)
        local result = {}
        for _, part in ipairs(parts) do
          result[#result + 1] = part.text or part.image_url or "data:" .. part.source.media_type .. ";base64," .. part.source.data
        end
        return result
      end
      assert.same({ "start[A]", "data:image/png;base64,REVG", "mid[B]", "data:image/png;base64,REVG", "end" }, contents(user))
      assert.same({ "before[C]", "data:image/jpeg;base64,QUJD", "after" }, contents(tool))
      if not anthropic then assert.same({ "high", "high", "high" }, { user[2].detail, user[4].detail, tool[2].detail }) end
    end)
    it("rejects duplicate receipts for " .. name, function()
      straps.config.provider = name
      req.messages[1].content = "[A][A]"
      local dest = provider.image_destination(buf, true)
      check(not pcall(provider.send_attachments, req, ctx, dest, function() return { image("[A]") } end))
    end)
  end
  it("pins the OAuth login across access token changes", function()
    straps.config.provider = "openai"
    local function login(token, id)
      reg.call("fn.openai_oauth_credential", { access = token, refresh = "test", expires = require("straps.oauth").now_ms() + 5000, login = id })
      return provider.image_destination(buf, true)
    end
    local dest = login("one", "first")
    local rotated = login("two", "first")
    local changed = login("two", "second")
    assert.is_not_nil(dest)
    assert.same(dest, rotated)
    assert.is_not_nil(changed)
    assert.are_not.same(dest, changed)
  end)
  it("honours a later configured denial", function()
    local list = straps.config.models
    list[#list + 1] = { id = straps.config.model, capabilities = { image_input = false } }
    local dest = provider.image_destination(buf, true)
    table.remove(list)
    check(dest == nil)
  end)
  it("keeps duplicate discovery denials on their own route", function()
    straps.config.provider, straps.config.openai_model = "openai", "future"
    local catalog = { data = { { id = "future", capabilities = { image_input = false } }, { id = "future" } } }
    vim.system = function() return { wait = function() return { code = 0, stdout = vim.json.encode(catalog) } end } end
    reg.call("fn.list_models", "openai")
    local denied = provider.image_destination(buf)
    assert.is_nil(denied)
    vim.env.OPENAI_API_KEY = "second-key"
    assert.is_not_nil(provider.image_destination(buf))
    vim.env.OPENAI_API_KEY = "testing-b"
    assert.is_nil(provider.image_destination(buf))
    codex()
    assert.is_not_nil(provider.image_destination(buf))
  end)
  it("refuses changed credentials, model, route, isolated context, small budget and shadowed backend before claim", function()
    straps.config.provider = "openai"
    local dest = assert(provider.image_destination(buf))
    vim.env.OPENAI_API_KEY = "rotated"
    check(not pcall(send, dest))
    vim.env.OPENAI_API_KEY = "testing-b"
    straps.config.openai_model = "gpt-5-mini"
    check(not pcall(send, dest))
    straps.config.provider, straps.config.base_url = "anthropic", "https://example.invalid"
    check(provider.image_destination(buf) == nil)
    straps.config.base_url = nil
    ctx.context_prepare = true
    check(not pcall(send))
    ctx.context_prepare, ctx.context_isolated = nil, true
    check(not pcall(send))
    ctx.context_isolated = nil
    straps.config.context_management = { enabled = false, input_limit = 8 }
    check(not pcall(send))
    reg.define({ name = "fn.anthropic_messages", kind = "fn", source = "return function() end" })
    check(provider.image_destination(buf) == nil)
    check(calls == 0 and claims == 0)
  end)
  it("fits text, output and pixel extent against stricter limits before claim", function()
    straps.config.provider = "openai"
    straps.config.context_management = { enabled = false, context_limit = 40000, reserve_tokens = 4096 }
    local dest = assert(provider.image_destination(buf))
    local function attempt() claims = claims + 1; return png end
    local large = { width = 4096, height = 4096, bytes = #png }
    check(not pcall(provider.send_image, req, ctx, dest, attempt, large))
    straps.config.context_management.context_limit = 20000
    req.system = string.rep("x", 10000)
    check(not pcall(provider.send_image, req, ctx, dest, attempt, meta))
    check(calls == 0 and claims == 0)
  end)
  it("accepts the exact Anthropic input-only limit and reserves output only for combined limits", function()
    local entry = assert(provider.model_entry("anthropic", straps.config.model, straps.config))
    local original_context = entry.context
    local wire = require("straps.image_wire")
    local dest = assert(provider.image_destination(buf))
    local payload = vim.json.encode({ model = dest.model, messages = req.messages })
    local threshold = #payload + 4096 + 8 + 4096
    local budget_ctx = { bufnr = buf, model_entry = { context = threshold } }
    local function attempt() return wire.attach({}, payload, dest, 100, budget_ctx, meta, function() claims = claims + 1; return png end) end
    check(pcall(attempt))
    budget_ctx.model_entry.context = threshold - 1
    check(not pcall(attempt))
    budget_ctx.model_entry.context, budget_ctx.model_entry.context_limit = original_context, threshold + 100
    check(pcall(attempt))
    budget_ctx.model_entry.context_limit = threshold + 99
    check(not pcall(attempt))
    check(claims == 2)
  end)
  it("accepts an image in a request over 200000 bytes for each model with a 1M window", function()
    local function attach(model)
      local dest = { provider = "anthropic", route = "api-key", model = model }
      local payload = vim.json.encode({ model = model, system = string.rep("x", 300000), messages = req.messages })
      local budget_ctx = { bufnr = buf, model_entry = provider.model_entry("anthropic", model, straps.config) }
      return pcall(require("straps.image_wire").attach, {}, payload, dest, 100, budget_ctx, meta, function() return png end)
    end
    for _, model in ipairs({ "claude-opus-4-8", "claude-sonnet-5", "claude-sonnet-4-6" }) do check(attach(model)) end
    check(not attach("claude-haiku-4-5-20251001"))
  end)
  it("allows unknown image support for one-shot Codex but refuses persistent Codex", function()
    straps.config.provider, straps.config.openai_model = "openai", "gpt-5-mini"
    check(provider.image_destination(buf) ~= nil)
    codex()
    check(provider.image_destination(buf) ~= nil)
    check(provider.image_destination(buf, true) == nil)
    check(calls == 0 and claims == 0)
  end)
  it("rejects multiline Codex session headers before claiming the PNG", function()
    straps.config.provider = "openai"
    codex()
    vim.b[buf].straps_codex_session_id = "session\nextra: unsafe"
    check(not pcall(send))
    check(claims == 0 and calls == 0)
  end)
  it("refuses OAuth without an expiry", function()
    straps.config.provider = "openai"
    reg.call("fn.openai_oauth_credential", { access = "other", refresh = "other" })
    check(provider.image_destination(buf) == nil)
  end)
end)
