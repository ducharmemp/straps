local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local dir = vim.fn.tempname()
vim.env.XDG_CONFIG_HOME, vim.env.OPENAI_API_KEY = dir, nil
local system, curl, respond = vim.system, vim.fn.exepath("curl"), nil
vim.system = function(argv, options, done)
  if argv[1] ~= curl then return system(argv, options, done) end
  return respond(argv, options, done)
end
local entry = { id = "login-fixture", context = 100000, max_output = 4096 }
require("straps").setup({ provider = "openai", openai_model = entry.id, gzip = false, openai_models = { entry }, session_dir = dir })
local state, loop, registry = require("straps.state"), require("straps.loop"), require("straps.registry")
local oauth, delegation = require("straps.oauth"), require("straps.delegation")
local child, tokens, sent, store

local function define(name, source) registry.define({ name = name, kind = "fn", source = source }) end

local function access(account, sub)
  tokens = tokens + 1
  local claims = vim.json.encode({ n = tokens, sub = sub, [oauth.JWT_AUTH_CLAIM] = { chatgpt_account_id = account } })
  return "h." .. vim.base64.encode(claims):gsub("=", ""):gsub("+", "-"):gsub("/", "_") .. ".s"
end

local logins = {
  ["ChatGPT login without a subject"] = { store = "fn.openai_oauth_credential", refresh = "fn.openai_oauth_refresh",
    fields = { client_id = "client", scopes = { oauth.DIRECT_TOKEN_SCOPE } } },
  ["ChatGPT login with a subject"] = { store = "fn.openai_oauth_credential", refresh = "fn.openai_oauth_refresh", sub = "person",
    fields = { client_id = "client", scopes = { oauth.DIRECT_TOKEN_SCOPE } } },
  ["Codex login"] = { store = "fn.openai_codex_credential", refresh = "fn.openai_codex_refresh", fields = { account_id = "account" } },
}

local function save(login, account, expires)
  registry.call(login.store, vim.tbl_extend("force", login.fields, { access = access(account, login.sub and account),
    refresh = "refresh", expires = expires, account_id = login.fields.account_id and account }))
end

local function refresh(login)
  local finished, cred, err
  registry.call(login.refresh, { rejected_access = registry.call(login.store).access }, function(c, e) finished, cred, err = true, c, e end)
  assert(vim.wait(5000, function() return finished end, 5), "refresh hung")
  assert(cred, err)
end

local function authorization(argv)
  for i, value in ipairs(argv) do
    if value == "--header" and argv[i + 1]:sub(1, 1) == "@" then
      return table.concat(vim.fn.readfile(argv[i + 1]:sub(2)), "\n"):match("[Aa]uthorization: Bearer ([^\n]+)")
    end
  end
end

local function run(login, statuses, before_reply)
  _G.child_login_post = function(done)
    done({ access_token = access("account", login.sub and "account"), refresh_token = "next", expires_in = 3600, scope = oauth.DIRECT_TOKEN_SCOPE })
  end
  respond = function(argv, options, done)
    sent[#sent + 1] = authorization(argv)
    local status = statuses[#sent] or 200
    vim.schedule(function()
      if before_reply then before_reply(#sent) end
      if status == 200 then
        for _, event in ipairs({ { type = "response.output_text.delta", output_index = 0, delta = "CHILD ANSWER" },
          { type = "response.completed", response = { status = "completed", usage = { input_tokens = 5, output_tokens = 5 } } } }) do
          options.stdout(nil, "data: " .. vim.json.encode(event) .. "\n\n")
        end
      else
        options.stdout(nil, '{"error":{"message":"rejected"}}')
      end
      done({ code = 0, stderr = "STRAPS_HTTP_STATUS:" .. status .. "\n" })
    end)
    return { kill = function() end }
  end
  state.append(child, "user", nil, "child task")
  loop.start(child)
  assert(vim.wait(8000, function() return not loop.running(child) end, 5), "child run hung")
  return table.concat(state.transcript_lines(child), "\n")
end

local function bind(login, expires)
  store = login.store
  save(login, "account", expires or oauth.now_ms() + 3600000)
  delegation.bind(child, { child = delegation.resolve_route(child) })
end

before_each(function()
  define("fn.system_prompt", "return function() return 'system' end")
  define("fn.build_tools", "return function() return {} end")
  define("fn.openai_oauth_post", "return function(_, done) return _G.child_login_post(done) end")
  child, tokens, sent = state.new_session(), 0, {}
end)
after_each(function()
  registry.call(store, false)
  delegation.clear(child)
  vim.api.nvim_buf_delete(child, { force = true })
end)
teardown(function()
  vim.system, _G.child_login_post = system, nil
  vim.fn.delete(dir, "rf")
end)

for name, login in pairs(logins) do
  it("answers a subagent whose " .. name .. " expired and was refreshed for its request", function()
    bind(login, 0)
    local old = registry.call(login.store).access
    assert.matches("CHILD ANSWER", run(login, {}), 1, true)
    assert.are.same({ registry.call(login.store).access }, sent)
    assert.are_not.equal(old, sent[1])
  end)

  it("answers a subagent whose " .. name .. " token was rejected and refreshed", function()
    bind(login)
    assert.matches("CHILD ANSWER", run(login, { 401 }), 1, true)
    assert.are.equal(2, #sent)
    assert.are.equal(registry.call(login.store).access, sent[2])
  end)

  it("answers a subagent whose " .. name .. " was refreshed by another session before a retry", function()
    bind(login)
    assert.matches("CHILD ANSWER", run(login, { 500 }, function(count) if count == 1 then refresh(login) end end), 1, true)
    assert.are.equal(2, #sent)
  end)

  it("keeps the approved route of a " .. name .. " across two refreshes and changes it for another account", function()
    _G.child_login_post = function(done)
      done({ access_token = access("account", login.sub and "account"), refresh_token = "next", expires_in = 3600, scope = oauth.DIRECT_TOKEN_SCOPE })
    end
    bind(login)
    local approved = delegation.resolve_route(child)
    refresh(login)
    refresh(login)
    assert.are.same(approved, (delegation.resolve_route(child)))
    save(login, "other", oauth.now_ms() + 3600000)
    assert.are_not.same(approved, (delegation.resolve_route(child)))
  end)

  it("refuses a subagent whose " .. name .. " was replaced by another account", function()
    bind(login)
    save(login, "other", oauth.now_ms() + 3600000)
    assert.matches("child provider route changed", run(login, {}), 1, true)
    assert.are.same({}, sent)
  end)

  it("refuses the retry of a subagent whose " .. name .. " was replaced by another account", function()
    bind(login)
    local text = run(login, { 500 }, function() save(login, "other", oauth.now_ms() + 3600000) end)
    assert.matches("child provider route changed", text, 1, true)
    assert.are.equal(1, #sent)
  end)

  it("refuses a token that was never the " .. name .. " of the subagent", function()
    bind(login)
    local ctx, route = { bufnr = child }, delegation.resolve_route(child)
    local function argv(token)
      local value = { "curl", "-X", "POST", route.endpoint, "-H", "Authorization: Bearer " .. token }
      if login.fields.account_id then vim.list_extend(value, { "-H", "chatgpt-account-id: account" }) end
      return value
    end
    assert.is_true(delegation.check_provider(ctx, argv(registry.call(login.store).access)))
    assert.is_false(delegation.check_provider(ctx, argv(access("account", login.sub and "account"))))

    local approved = registry.call(login.store)
    save(login, "other", oauth.now_ms() + 3600000)
    local other = registry.call(login.store).access
    assert.is_false(delegation.check_provider(ctx))
    registry.call(login.store, approved)
    assert.is_true(delegation.check_provider(ctx, argv(approved.access)))
    assert.is_false(delegation.check_provider(ctx, argv(other)))
  end)
end
