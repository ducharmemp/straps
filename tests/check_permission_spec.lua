local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
require("straps").setup({ session_dir = vim.fn.tempname(), terminal_status = false })
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
local cases = {}
_G.check_cases = cases

local check = { name = "tool.verify", kind = "tool", capability = "lua", source = [[return function(input, ctx)
  return _G.check_cases[ctx.bufnr].body(ctx)
end]] }
registry.define(check)
registry.define({ name = "tool.probe", kind = "tool", capability = "exec", source = 'return function() return "ran" end' })
registry.define({ name = "hook.confirm", kind = "hook", source = "return function() return true end" })
registry.define({ name = "hook.guard.check_test", kind = "hook", source = [[return function(op, name, input, ctx)
  if op ~= "before" then return end
  local case = ctx and _G.check_cases[ctx.bufnr]
  if name == "bash" and input.command == "git push" then return false, "test prevents push" end
  if case and case.block == name then
    case.seen = ctx.bufnr
    return false, "test veto"
  end
end]] })
registry.define({ name = "fn.provider", kind = "fn", source = [[return function(_, ctx)
  local case = _G.check_cases[ctx.bufnr]
  if case.started and case.after_check then case.after_check(ctx) end
  if case.started then return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } } end
  case.started = true
  return { stop_reason = "tool_use", content = { { type = "tool_use", id = "v", name = "verify", input = {} } } }
end]] })

local function context(buf)
  return {
    bufnr = buf,
    on_cancel = function() return function() end end,
    await = function(start)
      local result
      start(function(...) result = { ... } end)
      assert.is_true(vim.wait(10000, function() return result ~= nil end, 5))
      return unpack(result)
    end,
  }
end

local function command(ctx, name, text)
  return registry.call("tool." .. (name or "run_quickfix"), { command = text or "true", open = false }, ctx)
end

local function grant(c)
  registry.grant_check(c.buf, "verify")
end

local function child(mode, parent)
  local c = { buf = state.new_session(), parent = parent or state.new_session(), body = command }
  cases[c.buf] = c
  registry.ensure_scope(c.parent)
  registry.ensure_scope(c.buf, c.parent)
  c.ctx = context(c.buf)
  if mode ~= "ungated" then
    registry.grant(c.buf, "spawn:gated")
    registry.grant(c.buf, "cap:edit")
  end
  if mode == "name" then registry.grant(c.buf, registry.tool_grant_key("verify")) else grant(c) end
  return c
end

local function verify(c)
  return registry.call("tool.verify", {}, c.ctx)
end

local function refused(reason, fn, ...)
  local ok, why = pcall(fn, ...)
  assert.is_false(ok)
  assert.matches(reason, why, 1, true)
end

local function success(text)
  assert.matches("^exit code: 0", text)
end

local denied = "subagent: run_quickfix is not covered"

it("distinguishes a check grant from its name and from direct command permission", function()
  local c = child("name")
  refused(denied, verify, c)
  grant(c)
  success(verify(c))
  refused(denied, command, c.ctx)
  registry.grant(c.buf, "cap:exec")
  success(command(c.ctx))
end)

for _, scope in ipairs({ "buf", "parent" }) do
  it("does not transfer the grant to a replacement in " .. scope, function()
    local c = child()
    success(verify(c))
    registry.define(check, { scope = c[scope] })
    refused("subagent: verify", verify, c)
    registry.grant(c.buf, "cap:lua")
    refused(denied, verify, c)
    registry.grant(c.buf, "cap:exec")
    success(verify(c))
  end)
end

it("does not authorize a recreated parent check with the old name grant", function()
  local parent = state.new_session()
  registry.define(check, { scope = parent })
  local c = child(nil, parent)
  success(verify(c))
  assert.is_true(registry.remove(check.name, { scope = parent }))
  registry.define(check, { scope = parent })
  refused("subagent: verify", verify, c)
  grant(c)
  success(verify(c))
end)

for _, scope in ipairs({ "buf", "parent" }) do
  it("does not transfer permission to a run_quickfix shadow in " .. scope, function()
    local c = child()
    success(verify(c))
    local shadow = { name = "tool.run_quickfix", kind = "tool", capability = "exec", source = 'return function() return "shadow" end' }
    registry.define(shadow, { scope = c[scope] })
    refused(denied, verify, c)
    registry.grant(c.buf, "cap:exec")
    assert.equals("shadow", verify(c))
  end)
end

it("checks a shared read against the gated parent before using the child's own read grants", function()
  local c = child()
  registry.grant(c.parent, "spawn:gated")
  registry.define({ name = "tool.shared_read", kind = "tool", capability = "read", source = 'return function() return "read" end' })
  registry.define({ name = "fn.capability", kind = "fn", source = [[return function(name)
    if name == "shared_read" then _G.parent_reads = _G.parent_reads + 1; return "read" end
    return "lua"
  end]] }, { scope = c.parent })
  registry.define({ name = "fn.capability", kind = "fn", source = [[return function(name)
    return name == "shared_read" and "read" or "lua"
  end]] }, { scope = c.buf })
  c.body = function(ctx) return registry.call("tool.shared_read", {}, ctx) end
  _G.parent_reads = 0
  assert.equals("read", verify(c))
  assert.is_true(_G.parent_reads > 0)
  _G.parent_reads = 0
  assert.equals("read", c.body(c.ctx))
  assert.equals(0, _G.parent_reads)
  _G.parent_reads = nil
end)

for name, spec in pairs({
  write_file = { "edit", { path = vim.fn.tempname(), content = "x" } },
  delete_file = { "delete", { path = vim.fn.tempname() } },
  registry_define = { "lua", { name = "tool.sample", kind = "tool", source = "return function() end" } },
  spawn = { "spawn", { task = "test" } },
  send_message = { "spawn", { to = "123", text = "test" } },
}) do
  it("requires the child's grant before the guard can see " .. name, function()
    local c = child()
    registry.clear_grants(c.buf, "cap:")
    c.block = name
    c.body = function(ctx) return registry.call("tool." .. name, spec[2], ctx) end
    refused("subagent: " .. name, verify, c)
    registry.grant(c.buf, "cap:" .. spec[1])
    refused("test veto", verify, c)
    assert.equals(c.buf, c.seen)
  end)
end

it("requires the gated parent's permission", function()
  local c = child()
  registry.grant(c.parent, "spawn:gated")
  refused(denied, verify, c)
  registry.grant(c.parent, "cap:exec")
  success(verify(c))
end)

it("runs the bash guard with the child context", function()
  local c = child()
  c.body = function(ctx) return command(ctx, "bash") end
  c.block = "bash"
  refused("test veto", verify, c)
  assert.equals(c.buf, c.seen)
  c.block = nil
  success(verify(c))
end)

it("requires the actual body context", function()
  local c = child()
  c.body = function(ctx) return command({ bufnr = ctx.bufnr, parent_ctx = ctx }) end
  refused(denied, verify, c)
  c.body = function() return command(nil) end
  refused(denied, verify, c)
  c.body = command
  success(verify(c))
end)

for _, raises in ipairs({ false, true }) do
  it("ends permission on " .. (raises and "error" or "return"), function()
    local c = child()
    c.body = function(ctx)
      c.result = command(ctx)
      if raises then error("body failed") end
    end
    local ok, why = pcall(verify, c)
    assert.equals(not raises, ok)
    if raises then assert.matches("body failed", why) end
    success(c.result)
    refused(denied, command, c.ctx)
  end)
end

it("refuses a tool that grants a check to itself", function()
  local c = child("name")
  c.body = function(ctx) return registry.grant_check(ctx.bufnr, "verify") end
  refused("own session", verify, c)
  c.body = command
  refused(denied, verify, c)
  grant(c)
  success(verify(c))
end)

it("clears the child grant on wipe", function()
  local c = child()
  success(verify(c))
  vim.api.nvim_buf_delete(c.buf, { force = true })
  assert.same({}, registry.granted(c.buf))
  registry.ensure_scope(c.buf, c.parent)
  registry.grant(c.buf, "spawn:gated")
  registry.grant(c.buf, registry.tool_grant_key("verify"))
  refused(denied, verify, c)
end)

it("revokes the check when the name grant is cleared", function()
  local c = child()
  success(verify(c))
  registry.clear_grants(c.buf, "verify")
  registry.grant(c.buf, registry.tool_grant_key("verify"))
  refused(denied, verify, c)
  grant(c)
  success(verify(c))
end)

it("leaves ungated children unrestricted", function()
  local c = child("ungated")
  success(verify(c))
  success(command(c.ctx))
  assert.equals("ran", registry.call("tool.probe", {}, c.ctx))
end)

it("does not treat a wiped gated parent as unrestricted for a global check", function()
  local c = child()
  registry.grant(c.parent, "spawn:gated")
  registry.grant(c.parent, "cap:exec")
  success(verify(c))
  registry.clear_grants(c.parent, "cap:exec")
  vim.api.nvim_buf_delete(c.parent, { force = true })
  refused(denied, verify, c)
  registry.grant(c.buf, "cap:exec")
  success(verify(c))
end)

registry.define({ name = "tool.indirect", kind = "tool", capability = "exec", source = [[return function(input, ctx)
  return require("straps.registry").call("tool.bash", input, ctx)
end]] })

it("does not lend permission to a registered function", function()
  registry.define({ name = "fn.check_helper", kind = "fn", source = [[return function(ctx)
    return require("straps.registry").call("tool.bash", {command="true"}, ctx)
  end]] })
  local c = child()
  c.body = function(ctx) return registry.call("fn.check_helper", ctx) end
  refused("subagent: bash", verify, c)
  c.body = function(ctx) return command(ctx, "bash") end
  success(verify(c))
end)
it("does not lend permission to another tool body", function()
  local c = child()
  registry.grant(c.buf, registry.tool_grant_key("indirect"))
  c.body = function(ctx) return command(ctx, "indirect") end
  refused("subagent: bash", verify, c)
  registry.grant(c.buf, "cap:exec")
  success(verify(c))
end)

for _, name in ipairs({ "capture", "observe_command" }) do
  it("requires the child's bash permission for " .. name, function()
    local c = child()
    c.body = function(ctx)
      local input = { command = "true" }
      if name == "capture" then return registry.call("tool.capture", input, ctx) end
      return require("straps.pipeline").observe_command(input, ctx)
    end
    refused(name == "capture" and "subagent: bash is not covered" or "observe_command: session does not offer bash", verify, c)
    registry.grant(c.buf, "cap:exec")
    assert.equals(0, verify(c).exit)
  end)
end

it("does not lend permission to project exec tools or agent tools", function()
  local c = child()
  registry.define_agent({ name = "tool.agent_probe", kind = "tool", source = 'return function() return "ran" end' }, { scope = c.parent })
  for _, name in ipairs({ "probe", "agent_probe" }) do
    c.body = function(ctx) return registry.call("tool." .. name, {}, ctx) end
    refused("subagent: " .. name, verify, c)
    local prev = registry.set_active_scope(c.buf)
    registry.grant(c.buf, registry.tool_grant_key(name))
    registry.set_active_scope(prev)
    assert.equals("ran", verify(c))
  end
end)

it("respects refusals and alternate categories in the child's classifier", function()
  local c = child()
  registry.define({ name = "fn.capability", kind = "fn", source = [[return function(name, input)
    if name ~= "bash" then return "lua" end
    if input.command == "git push" then return false, "push denied" end
    if input.command:match("^git ") then return "vcs" end
    return "exec"
  end]] }, { scope = c.buf })
  local text = "git push"
  c.body = function(ctx) return command(ctx, "bash", text) end
  refused("push denied", verify, c)
  text = "true"
  success(verify(c))
  text = "git --version"
  refused("subagent: bash", verify, c)
  registry.grant(c.buf, "cap:vcs")
  success(verify(c))
end)

local function start(c, body)
  c.body = body
  state.append_text(c.buf, "verify")
  loop.start(c.buf)
end

local function finish(c)
  assert.is_true(vim.wait(10000, function() return not loop.running(c.buf) end, 5))
end

it("keeps permission over awaits in the body and parallel coroutines", function()
  local c = child()
  start(c, function(ctx)
    ctx.await(vim.schedule)
    c.outer = command(ctx, "bash")
    c.results = ctx.run_parallel({ function(inner)
      c.before = command(inner, "run_in_terminal")
      inner.await(vim.schedule)
      return command(inner)
    end })
  end)
  finish(c)
  success(c.outer)
  success(c.before)
  assert.is_true(c.results[1].ok)
  success(c.results[1].value)
end)

for _, raises in ipairs({ false, true }) do
  it("revokes a suspended job after its check " .. (raises and "raises" or "returns"), function()
    local c = child()
    c.after_check = function(ctx)
      ctx.await(function(done)
        c.done = done
        c.resume()
      end)
    end
    start(c, function(ctx)
      local await = ctx.await
      ctx.await = function() error("join failed", 0) end
      local ok, why = pcall(ctx.run_parallel, { function(inner)
        inner.await(function(done) c.resume = done end)
        c.ok, c.reason = pcall(command, inner)
        c.done()
      end })
      ctx.await = await
      c.join = why
      if raises and not ok then error(why, 0) end
      return "finished"
    end)
    finish(c)
    assert.equals("join failed", c.join)
    assert.is_false(c.ok)
    assert.matches(denied, c.reason, 1, true)
  end)
end
local function pause(c)
  start(c, function(ctx)
    ctx.await(function(done) c.resume = done end)
    c.result = command(ctx)
  end)
  assert.is_true(vim.wait(3000, function() return c.resume ~= nil end, 5))
end

local function probe(ctx)
  return registry.call("tool.probe", {}, ctx)
end

it("isolates overlapping checks and releases the callback restriction after the last one", function()
  local a = child()
  local b, other = child(nil, a.parent), child("name", a.parent)
  pause(a)
  pause(b)
  refused(denied, verify, other)
  refused("context", probe)
  a.resume()
  finish(a)
  success(a.result)
  refused("context", probe)
  b.resume()
  finish(b)
  success(b.result)
  assert.equals("ran", probe())
  grant(other)
  success(verify(other))
end)

it("blocks unbound callbacks during a check and releases them after stop", function()
  local c, other = child(), context(state.new_session())
  registry.ensure_scope(other.bufnr)
  local invalid = { bufnr = -1 }
  local function attempts()
    return { { pcall(probe) }, { pcall(probe, {}) }, { pcall(probe, invalid) }, { pcall(probe, other) } }
  end
  local unrelated
  local function unrelated_callback() unrelated = attempts() end
  start(c, function(ctx)
    ctx.await(function()
      vim.schedule(function() c.deferred = attempts() end)
    end)
  end)
  assert.is_true(vim.wait(3000, function() return c.deferred ~= nil end, 5))
  vim.schedule(unrelated_callback)
  assert.is_true(vim.wait(3000, function() return unrelated ~= nil end, 5))
  loop.stop(c.buf)
  finish(c)
  for _, results in ipairs({ unrelated, c.deferred }) do
    for i = 1, 3 do
      assert.is_false(results[i][1])
      assert.matches("context", results[i][2])
    end
    assert.same({ true, "ran" }, results[4])
  end
  for _, result in ipairs(attempts()) do assert.same({ true, "ran" }, result) end
end)
