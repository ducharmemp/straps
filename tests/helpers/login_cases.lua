local M = {}

local function capture(fn)
  local msgs = {}
  local orig = vim.notify
  vim.notify = function(m, lvl) msgs[#msgs + 1] = { msg = tostring(m), level = lvl } end
  local ok, err = pcall(fn, msgs)
  vim.notify = orig
  assert(ok, tostring(err))
  return msgs
end

local function find(msgs, s)
  for _, m in ipairs(msgs) do if m.msg:find(s, 1, true) then return m end end
end

function M.define(v)
  local registry, oauth, http, stub = v.registry, v.oauth, v.http, v.stub
  local function it(...) return v.env.it(...) end
  local function finally(...) return v.env.finally(...) end
  local function start(opts)
    return http.start_real_login(v.real_server, registry, oauth, v.fn, opts)
  end
  local function redirect(state) return "/auth/callback?" .. v.code_query .. "&state=" .. state end
  local function callback(state) return v.redirect_uri .. "?" .. v.code_query .. "&state=" .. state end
  local function assert_freed(srv, what)
    for _, host in ipairs(srv.hosts) do
      assert(http.refused(host, srv.port), what .. " should free " .. host .. ":" .. srv.port)
    end
  end

  it(v.label .. " login completes from the browser redirect through the real callback server", function()
    v.reset()
    v.arrange_ok()
    local done, err = false, nil
    local srv, q = start({ on_done = function(e) done, err = true, e end })
    finally(function() srv.close() end)
    local before = v.token_count()
    local r
    local msgs = capture(function()
      r = http.get(srv.hosts[#srv.hosts], srv.port, redirect(q.state))
      assert(vim.wait(20000, function() return done end, 10), "login never finished")
    end)
    assert(r.status == 200 and r.data:find("Sign-in received; return to Neovim.", 1, true), r.data)
    assert(err == nil, tostring(err))
    assert(#msgs == 0, "opts.on_done replaces the notify: " .. vim.inspect(msgs))
    assert(v.token_count() == before + 1, "one token exchange")
    assert(v.credential() ~= nil, "the login should be stored")
    assert(oauth[v.field] == nil and oauth.listener == nil, vim.inspect(oauth.listener))
    v.reset()
  end)

  it(v.label .. " login: a denied authorization shows the error page, notifies once and frees the port", function()
    v.reset()
    local srv, q = start()
    finally(function() srv.close() end)
    local r
    local msgs = capture(function(seen)
      r = http.get("127.0.0.1", srv.port, "/auth/callback?error=access_denied&state=" .. q.state)
      vim.wait(2000, function() return #seen > 0 end, 10)
      vim.wait(200, function() return false end, 10)
    end)
    local want = v.label .. " authorization failed: access_denied"
    assert(oauth.listener == nil, "a rejected redirect must not leave oauth.listener set")
    assert(r.status == 400 and r.data:find(want, 1, true), r.data)
    assert(#msgs == 1 and msgs[1].level == vim.log.levels.ERROR and msgs[1].msg == "straps: " .. want, vim.inspect(msgs))
    assert_freed(srv, "a denied authorization")
    v.reset()
  end)

  it(v.label .. " login: a refused redirect goes to opts.on_done, prints nothing and frees the port", function()
    v.reset()
    local got, calls = nil, 0
    local srv, q = start({ on_done = function(e) got, calls = e, calls + 1 end })
    finally(function() srv.close() end)
    local r
    local msgs = capture(function()
      r = http.get("127.0.0.1", srv.port, "/auth/callback?error=access_denied&state=" .. q.state)
      vim.wait(2000, function() return got ~= nil end, 10)
      vim.wait(200, function() return false end, 10)
    end)
    assert(r.status == 400, r.data)
    assert(calls == 1 and got == v.label .. " authorization failed: access_denied", calls .. " " .. tostring(got))
    assert(#msgs == 0, vim.inspect(msgs))
    assert_freed(srv, "a refused redirect")
    v.reset()
  end)

  it(v.label .. " login: a redirect without opts.on_done notifies the exchange and the sign-in", function()
    v.reset()
    v.arrange_ok()
    local srv, q = start()
    finally(function() srv.close() end)
    local msgs = capture(function(seen)
      http.get("127.0.0.1", srv.port, redirect(q.state))
      assert(vim.wait(20000, function() return find(seen, v.signed_in) ~= nil end, 10), "login never finished")
    end)
    local ex = find(msgs, oauth.exchanging_notice(v.label))
    assert(ex and ex.level == vim.log.levels.INFO, vim.inspect(msgs))
    v.reset()
  end)

  it(v.label .. " login: a redirect handled after the login was cancelled reaches neither notify nor on_done", function()
    v.reset()
    local done = 0
    local srv, q = start({ on_done = function() done = done + 1 end })
    finally(function() srv.close() end)
    local queued = {}
    local orig = vim.schedule
    finally(function() vim.schedule = orig end)
    vim.schedule = function(f) queued[#queued + 1] = f end
    local r = http.get("127.0.0.1", srv.port, redirect(q.state))
    vim.schedule = orig
    assert(r.status == 200, "the reply must not wait for vim.schedule: " .. r.data)
    assert(#queued >= 1, "the redirect should schedule its callback")
    registry.call(v.fn, { cancel = true })
    local msgs = capture(function()
      for _, f in ipairs(queued) do f() end
      vim.wait(200, function() return false end, 10)
    end)
    assert(#msgs == 0 and done == 0, vim.inspect(msgs))
    v.reset()
  end)

  it(v.label .. " login: a redirect handled after a paste started the exchange or a new login replaced it stays silent", function()
    v.reset()
    v.arrange_ok()
    local function answered_then(after)
      local extra = 0
      local srv, q = start({ on_done = function() extra = extra + 1 end })
      finally(function() srv.close() end)
      local queued = {}
      local orig = vim.schedule
      vim.schedule = function(f) queued[#queued + 1] = f end
      local ok, r = pcall(http.get, "127.0.0.1", srv.port, redirect(q.state))
      vim.schedule = orig
      assert(ok and r.status == 200, tostring(ok and r.data or r))
      after(q)
      local msgs = capture(function()
        for _, f in ipairs(queued) do f() end
        vim.wait(200, function() return false end, 10)
      end)
      return msgs, extra
    end

    local paste_done = false
    local msgs, extra = answered_then(function(q)
      registry.call(v.fn, { callback_url = callback(q.state), on_done = function() paste_done = true end })
    end)
    assert(#msgs == 0 and extra == 0, "exchanging: " .. vim.inspect(msgs))
    assert(vim.wait(20000, function() return paste_done end, 10), "the pasted login never finished")
    v.reset()

    msgs, extra = answered_then(function() registry.call(v.fn, { open = function() end }) end)
    assert(#msgs == 0 and extra == 0, "replaced: " .. vim.inspect(msgs))
    registry.call(v.fn, { cancel = true })
    v.reset()

    msgs, extra = answered_then(function() oauth[v.field] = { state = "other", expires_at = math.huge } end)
    assert(#msgs == 0 and extra == 0, "replaced without cancel: " .. vim.inspect(msgs))
    v.reset()
  end)

  it("each way a pending " .. v.label .. " login ends closes its callback server", function()
    v.reset()
    v.arrange_ok()
    local function begin()
      registry.call(v.fn, { open = function() end })
      return stub.last(), oauth[v.field]
    end

    local s = begin()
    registry.call(v.fn, { cancel = true })
    assert(s.closed >= 1 and oauth.listener == nil, "cancel")

    s = begin()
    local s2 = begin()
    assert(s.closed >= 1 and s2.closed == 0, "a second " .. v.label .. " login")
    registry.call(v.other_fn, { open = function() end })
    assert(s2.closed >= 1, "starting the other login")
    registry.call(v.other_fn, { cancel = true })

    local s3, rec3 = begin()
    rec3.expires_at = 0
    local ok = pcall(registry.call, v.fn, { callback_url = callback(rec3.state) })
    assert(not ok and s3.closed >= 1 and oauth.listener == nil, "an expired login")

    local s4, rec4 = begin()
    local bad = pcall(registry.call, v.fn, { callback_url = callback("other") })
    assert(not bad and s4.closed == 0, "a rejected paste leaves the server listening")
    local done = false
    registry.call(v.fn, { callback_url = callback(rec4.state), on_done = function() done = true end })
    local closed_at_start = s4.closed
    assert(vim.wait(20000, function() return done end, 10), "login never finished")
    assert(closed_at_start >= 1 and oauth.listener == nil, "a pasted URL closes the server when the exchange starts")
    v.reset()
  end)

  local function with_leaky_cancel(body)
    v.reset()
    registry.call(v.fn, { open = function() end })
    local s = stub.last()
    local real = registry.get(v.fn)
    registry.define({ name = real.name, kind = "fn", doc = "test", source = ([[return function(opts)
      local oauth = require("straps.oauth")
      local had = oauth.%s ~= nil
      oauth.%s = nil
      return had
    end]]):format(v.field, v.field) })
    local ok, err = pcall(body, s)
    registry.define({ name = real.name, kind = real.kind, doc = real.doc, source = real.source })
    v.reset()
    assert(ok, tostring(err))
  end

  it(v.label .. " logout frees the port even when the login fn's cancel leaves the server open", function()
    with_leaky_cancel(function(s)
      local done = false
      registry.call(v.logout_fn, function() done = true end)
      assert(vim.wait(2000, function() return done end, 10), "logout never finished")
      assert(s.closed >= 1, "logout should close the listener itself")
    end)
  end)

  it("starting the other login frees the " .. v.label .. " port even when its cancel leaves the server open", function()
    with_leaky_cancel(function(s)
      registry.call(v.other_fn, { open = function() end })
      assert(s.closed >= 1, "the other login's start should close the listener itself")
      registry.call(v.other_fn, { cancel = true })
    end)
  end)

  local function orphaned()
    v.reset()
    registry.call(v.fn, { open = function() end })
    local s = stub.last()
    oauth[v.field] = { state = "replaced", expires_at = math.huge }
    return s
  end

  it("a " .. v.label .. " server orphaned by a replaced record is closed by logout, cancel_login and the next start", function()
    local s = orphaned()
    local done = false
    registry.call(v.logout_fn, function() done = true end)
    assert(vim.wait(2000, function() return done end, 10), "logout never finished")
    assert(s.closed >= 1 and oauth.listener == nil, "logout")

    s = orphaned()
    oauth.cancel_login(v.field)
    assert(s.closed >= 1 and oauth.listener == nil, "cancel_login")

    s = orphaned()
    registry.call(v.other_fn, { open = function() end })
    assert(s.closed >= 1, "the other login's start")
    registry.call(v.other_fn, { cancel = true })

    s = orphaned()
    registry.call(v.fn, { open = function() end })
    assert(s.closed >= 1, "a new " .. v.label .. " login")
    registry.call(v.fn, { cancel = true })
    v.reset()
  end)

  it("a failed " .. v.label .. " paste or a " .. v.label .. " logout leaves the other login's listener open", function()
    v.reset()
    registry.call(v.other_fn, { open = function() end })
    local other = stub.last()
    local ok = pcall(registry.call, v.fn, { callback_url = callback("nothing-pending") })
    assert(not ok and other.closed == 0 and oauth.listener and oauth.listener.server == other, "the paste must not close it")
    local done = false
    registry.call(v.logout_fn, function() done = true end)
    assert(vim.wait(2000, function() return done end, 10), "logout never finished")
    assert(other.closed == 0 and oauth.listener and oauth.listener.server == other, "the logout must not close it")
    registry.call(v.other_fn, { cancel = true })
    v.reset()
  end)

  it(":StrapsLogin for a " .. v.label .. " login fn that starts no listener says straps could not listen", function()
    local real = registry.get(v.fn)
    finally(function()
      registry.define({ name = real.name, kind = real.kind, doc = real.doc, source = real.source })
      pcall(registry.call, v.other_fn, { cancel = true })
      v.reset()
    end)
    local function check(setup, what)
      v.reset()
      setup()
      registry.define({ name = real.name, kind = "fn", doc = "test", source = string.format(
        'return function() require("straps.oauth")[%q] = { state = "s", expires_at = math.huge }'
          .. ' return "https://auth.example/authorize?state=s", true end', v.field) })
      local ok, msgs = pcall(capture, function() require("straps.ui").login(v.ui_args) end)
      registry.define({ name = real.name, kind = real.kind, doc = real.doc, source = real.source })
      assert(ok, tostring(msgs))
      local m = find(msgs, "https://auth.example/authorize")
      assert(m and m.msg:find("could not listen on port 1455 (" .. v.fn .. " started no listener)", 1, true)
        and not m.msg:find("Straps listens", 1, true), what .. ": " .. vim.inspect(msgs))
    end
    check(function() registry.call(v.other_fn, { open = function() end }) end, "the other login listening")
    registry.call(v.other_fn, { cancel = true })
    check(function() registry.call(v.fn, { open = function() end }) end, "an earlier " .. v.label .. " listener")
  end)

  it("a " .. v.label .. " start that raises after cancelling the pending login leaves no listener for it", function()
    v.reset()
    registry.call(v.fn, { open = function() end })
    local s = stub.last()
    local pkce = oauth.pkce
    finally(function() oauth.pkce = pkce v.reset() end)
    oauth.pkce = function() error("pkce failed") end
    local ok = pcall(registry.call, v.fn, { open = function() end })
    oauth.pkce = pkce
    assert(not ok and s.closed >= 1 and oauth.listener == nil, "closed=" .. s.closed)
  end)

  it(":StrapsLogout openai frees the " .. v.label .. " port when a redefined " .. v.logout_fn .. " raises", function()
    v.reset()
    registry.call(v.fn, { open = function() end })
    local s = stub.last()
    local real = registry.get(v.logout_fn)
    finally(function()
      registry.define({ name = real.name, kind = real.kind, doc = real.doc, source = real.source })
      pcall(registry.call, v.fn, { cancel = true })
      v.reset()
    end)
    registry.define({ name = real.name, kind = "fn", doc = "test", source = 'return function() error("logout failed") end' })
    local msgs = capture(function(seen)
      require("straps.ui").logout({ "openai" })
      vim.wait(2000, function() return #seen > 0 end, 10)
    end)
    assert(s.closed >= 1 and oauth.listener == nil, "closed=" .. s.closed)
    assert(find(msgs, "logout failed"), vim.inspect(msgs))
  end)

  it("an opts.serve that calls on_callback before it returns leaves no listener for the " .. v.label .. " exchange", function()
    v.reset()
    v.arrange_ok()
    local done, closed = false, 0
    finally(function() v.reset() end)
    registry.call(v.fn, { open = function() end, on_done = function() done = true end, serve = function(spec)
      spec.on_callback(callback(spec.state))
      return { close = function() closed = closed + 1 end }
    end })
    assert(closed == 1 and oauth.listener == nil, "closed=" .. closed)
    assert(vim.wait(20000, function() return done end, 10), "login never finished")
  end)

  it(v.label .. " logout frees the port when a redefined login fn raises on cancel", function()
    v.reset()
    registry.call(v.fn, { open = function() end })
    local s = stub.last()
    local real = registry.get(v.fn)
    finally(function()
      registry.define({ name = real.name, kind = real.kind, doc = real.doc, source = real.source })
      v.reset()
    end)
    registry.define({ name = real.name, kind = "fn", doc = "test", source = 'return function() error("cancel failed") end' })
    local ok = pcall(registry.call, v.logout_fn, function() end)
    assert(not ok and s.closed >= 1 and oauth.listener == nil, "closed=" .. s.closed)
  end)

  it(":StrapsLogin " .. table.concat(v.ui_args, " ") .. " says the listener finishes the " .. v.label .. " login when it listens", function()
    v.reset()
    local ui = require("straps.ui")
    local orig_open = vim.ui.open
    finally(function()
      vim.ui.open, stub.err = orig_open, nil
      pcall(registry.call, v.fn, { cancel = true })
      v.reset()
    end)
    vim.ui.open = function() return true end
    local opened = capture(function() ui.login(v.ui_args) end)
    vim.ui.open = function() return nil, "no browser" end
    local failed = capture(function() ui.login(v.ui_args) end)
    vim.ui.open = function() return true end
    stub.err = "EACCES"
    local blocked = capture(function() ui.login(v.ui_args) end)
    stub.err = nil
    vim.ui.open = orig_open
    local a, b, c = find(opened, v.authorize_url), find(failed, v.authorize_url), find(blocked, v.authorize_url)
    assert(a and a.msg:find("sign in at the page that opened", 1, true)
      and a.msg:find("Straps listens on port 1455 for the redirect", 1, true)
      and a.msg:find("fails to load or belongs to another program", 1, true)
      and a.msg:find(":StrapsLogin openai <url>", 1, true)
      and not a.msg:find("Codex CLI", 1, true), vim.inspect(opened))
    assert(b and b.msg:find("open this URL and sign in", 1, true)
      and b.msg:find("Straps listens on port 1455", 1, true), vim.inspect(failed))
    assert(c and c.msg:find("sign in at the page that opened", 1, true)
      and c.msg:find("could not listen on port 1455 (EACCES)", 1, true)
      and c.msg:find(v.origin, 1, true) and c.msg:find(":StrapsLogin openai <url>", 1, true), vim.inspect(blocked))
  end)

  it("a " .. v.label .. " login starts on the paste path when the callback server fails", function()
    v.reset()
    local url, opened, lerr = registry.call(v.fn, { open = function() return true end, serve = function() error("boom") end })
    assert(url and opened and tostring(lerr):find("boom", 1, true), tostring(lerr))
    assert(oauth[v.field] and not oauth.listening(v.field))
    url, opened, lerr = registry.call(v.fn, { open = function() return true end, serve = function() return nil, "x" end })
    assert(url and lerr == "x", tostring(lerr))
    url, opened, lerr = registry.call(v.fn, { open = function() return true end, serve = function() return nil end })
    assert(url and lerr == "opts.serve returned no server and no error" and not oauth.listening(v.field), tostring(lerr))
    local _, _, none = registry.call(v.fn, { open = function() return true end })
    assert(none == nil and oauth.listening(v.field) and oauth.listener.server == stub.last())
    local spec = stub.last().spec
    url, opened, lerr = registry.call(v.fn, { open = function() return true end, serve = function() return true end })
    assert(lerr == "opts.serve returned a server without a close function" and not oauth.listening(v.field), tostring(lerr))
    url, opened, lerr = registry.call(v.fn, { open = function() return true end, serve = function() return {} end })
    assert(lerr == "opts.serve returned a server without a close function" and not oauth.listening(v.field), tostring(lerr))
    local cancelled, cerr = pcall(registry.call, v.fn, { cancel = true })
    assert(cancelled and oauth[v.field] == nil, "a serve result without close must not break cancel: " .. tostring(cerr))
    registry.call(v.fn, { open = function() return true end })
    spec = stub.last().spec
    assert(vim.deep_equal(spec.hosts, v.hosts) and spec.port == 1455 and spec.path == "/auth/callback"
      and spec.origin == v.origin and spec.label == v.label and spec.state == oauth[v.field].state
      and spec.expires_at == oauth[v.field].expires_at and spec.require_client_id == v.require_client_id, vim.inspect(spec))
    registry.call(v.fn, { cancel = true })
    v.reset()
  end)
end

return M
