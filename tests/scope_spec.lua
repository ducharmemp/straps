-- tests/scope_spec.lua — registry scoping + subagents (tool.spawn).
--   busted tests/scope_spec.lua
-- No network: fn.provider is scripted per case. Covers: session-scoped
-- defines shadowing global without mutating it; seq stability under
-- shadowing (cache order); parent-chain resolution; define_default staying
-- global; BufWipeout dropping a scope; registry_define defaulting to session
-- scope (and scope="global" opting out); build_tools honoring the child tool
-- filter, hiding spawn at the depth limit and hiding what a gated child's gate
-- refuses (registry.child_can_call); per-buffer max_turns; a full
-- spawn round trip through the loop; the readonly child confirm; the spawn
-- depth guard; fn.spawn_depth_limit's clamp; a three-level spawn tree under
-- max_spawn_depth = 2; and the grant ceiling a gated child imposes on its own
-- children.

local script = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(script, ":p"), ":h:h")
vim.opt.runtimepath:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
dofile(root .. "/tests/helpers/route_stub.lua").install()

local straps = require("straps").setup({ provider = "anthropic" })
straps.config.session_dir = vim.fn.tempname()

local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")

-- Capture the pristine default hook.confirm source before any case shadows it
-- with allow_all(), so the cap:-grant case can restore real default behavior.
local DEFAULT_CONFIRM = registry.get("hook.confirm").source


local function define(name, kind, doc, source)
  registry.define({ name = name, kind = kind, capability = kind == "tool" and "agent_tool" or nil, doc = doc, source = source }, { scope = "global" })
end

local function buf_text(bufnr)
  return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
end

local function wait_done(bufnr, ms)
  assert(vim.wait(ms or 15000, function() return not loop.running(bufnr) end, 10),
    "run did not finish in time")
end

local function allow_all()
  define("hook.confirm", "hook", "test: allow everything", "return function() return true end")
end

local unpack = unpack or table.unpack
local function pack(...) return { n = select("#", ...), ... } end
local function drive(thunk, timeout_ms)
  local out, finished, co
  local ctx
  ctx = {
    bufnr = 0,
    await = function(start)
      local resolved = false
      start(function(...)
        if resolved then return end
        resolved = true
        local a = pack(...)
        vim.schedule(function()
          if coroutine.status(co) == "suspended" then
            local ok, e = coroutine.resume(co, unpack(a, 1, a.n))
            if not ok then finished = true; error(e) end
          end
        end)
      end)
      return coroutine.yield()
    end,
  }
  co = coroutine.create(function()
    out = thunk(ctx)
    finished = true
  end)
  local ok, err = coroutine.resume(co)
  if not ok then error(err) end
  vim.wait(timeout_ms or 20000, function() return finished end, 20)
  assert(finished, "drive: thunk did not finish within timeout")
  return out
end

-- ------------------------------------------------------------ scoped defines

it("session define shadows for the scope chain; global stays untouched", function()
  define("tool.shadow_me", "tool", "global v1", [[return function() return "global" end]])
  local buf = vim.api.nvim_create_buf(true, false)

  local prev = registry.set_active_scope(buf)
  local ok, err = pcall(function()
    registry.define({ name = "tool.shadow_me", kind = "tool", capability = "lua", doc = "scoped v2",
      source = [[return function() return "scoped" end]] })
    assert(registry.call("tool.shadow_me") == "scoped", "scoped call should hit the shadow")
    local e = registry.get("tool.shadow_me")
    assert(e.scope == buf, "entry should record its owning scope")
    assert(e.version == 2, "shadow should build on the shadowed version, got " .. e.version)
  end)
  registry.set_active_scope(prev)
  assert(ok, err)

  assert(registry.call("tool.shadow_me") == "global", "global entry was polluted")
  assert(registry.get("tool.shadow_me").scope == nil, "global entry gained a scope")
end)

it("shadowing reuses the shadowed seq; new scoped entries append", function()
  define("tool.order_a", "tool", "a", [[return function() return "a" end]])
  define("tool.order_b", "tool", "b", [[return function() return "b" end]])
  local buf = vim.api.nvim_create_buf(true, false)

  local function positions()
    local names = registry.names_by_seq("tool")
    local pos = {}
    for i, n in ipairs(names) do pos[n] = i end
    return pos, names
  end
  local before = positions()

  local prev = registry.set_active_scope(buf)
  local ok, err = pcall(function()
    registry.define({ name = "tool.order_a", kind = "tool", capability = "lua", doc = "a shadowed",
      source = [[return function() return "a2" end]] })
    registry.define({ name = "tool.order_new", kind = "tool", capability = "lua", doc = "new",
      source = [[return function() return "new" end]] })
    local after, names = positions()
    assert(after["tool.order_a"] == before["tool.order_a"],
      "shadowing moved tool.order_a in seq order")
    assert(after["tool.order_b"] == before["tool.order_b"],
      "shadowing moved an unrelated tool")
    assert(names[#names] == "tool.order_new", "new scoped entry should append last")
  end)
  registry.set_active_scope(prev)
  assert(ok, err)

  local pos = positions()
  assert(pos["tool.order_new"] == nil, "scoped entry visible without its scope")
end)

it("child scope resolves through its parent's scope", function()
  local parent = vim.api.nvim_create_buf(true, false)
  local child = vim.api.nvim_create_buf(true, false)
  registry.ensure_scope(parent)
  registry.ensure_scope(child, parent)

  local prev = registry.set_active_scope(parent)
  registry.define({ name = "tool.parent_tool", kind = "tool", capability = "lua", doc = "parent's",
    source = [[return function() return "from-parent" end]] })
  registry.set_active_scope(child)
  local ok, err = pcall(function()
    assert(registry.call("tool.parent_tool") == "from-parent",
      "child should see the parent's session tools")
    registry.define({ name = "tool.child_tool", kind = "tool", capability = "lua", doc = "child's",
      source = [[return function() return "from-child" end]] })
  end)
  registry.set_active_scope(parent)
  local parent_sees_child = registry.get("tool.child_tool")
  registry.set_active_scope(prev)
  assert(ok, err)
  assert(parent_sees_child == nil, "child definitions must not leak up to the parent")
  assert(registry.get("tool.parent_tool") == nil, "parent's session tool leaked to global")
end)

it("define_default stays global even while a scope is active", function()
  local buf = vim.api.nvim_create_buf(true, false)
  local prev = registry.set_active_scope(buf)
  local ok, err = pcall(function()
    registry.define_default({ name = "tool.default_probe", kind = "tool", capability = "agent_tool", doc = "d",
      source = [[return function() return "d" end]] })
  end)
  registry.set_active_scope(prev)
  assert(ok, err)
  local e = registry.get("tool.default_probe")
  assert(e and e.scope == nil, "define_default should land in the global scope")
end)

it("BufWipeout drops the buffer's scope", function()
  local buf = vim.api.nvim_create_buf(true, false)
  local prev = registry.set_active_scope(buf)
  registry.define({ name = "tool.doomed", kind = "tool", capability = "lua", doc = "d",
    source = [[return function() return "d" end]] })
  registry.set_active_scope(prev)
  assert(select(2, registry.scope_parent(buf)), "scope should exist after a scoped define")
  vim.cmd("bwipeout! " .. buf)
  assert(select(2, registry.scope_parent(buf)) == false, "scope should be dropped on BufWipeout")
end)

-- -------------------------------------------------- registry_define the tool

it("tool.registry_define defaults to session scope; scope='global' opts out", function()
  local buf = vim.api.nvim_create_buf(true, false)
  local prev = registry.set_active_scope(buf)
  local ok, err = pcall(function()
    local out = registry.call("tool.registry_define", {
      name = "tool.rd_session", kind = "tool",
      source = [[return function() return "s" end]],
    }, { bufnr = buf })
    assert(out:find("session scope", 1, true), "result should say session scope: " .. out)
    out = registry.call("tool.registry_define", {
      name = "tool.rd_global", kind = "tool", scope = "global",
      source = [[return function() return "g" end]],
    }, { bufnr = buf })
    assert(out:find("global scope", 1, true), "result should say global scope: " .. out)
  end)
  registry.set_active_scope(prev)
  assert(ok, err)
  assert(registry.get("tool.rd_session") == nil, "session-scoped tool visible globally")
  assert(registry.get("tool.rd_global") ~= nil, "scope='global' tool missing globally")
end)

it("tool.registry_define warns on blocking waits in tool, hook and fn sources", function()
  local buf = vim.api.nvim_create_buf(true, false)
  local prev = registry.set_active_scope(buf)
  local ok, err = pcall(function()
    -- vim.system():wait() blocks the main loop; the define succeeds but warns.
    local out = registry.call("tool.registry_define", {
      name = "tool.rd_blocking", kind = "tool",
      source = [[return function() return vim.system({ "true" }):wait().code end]],
    }, { bufnr = buf })
    assert(out:find("defined tool.rd_blocking", 1, true), "define should succeed: " .. out)
    assert(out:find("warning:", 1, true) and out:find("ctx.await", 1, true),
      "blocking tool source should carry a warning: " .. out)
    -- A ctx.await-based source gets no warning.
    out = registry.call("tool.registry_define", {
      name = "tool.rd_nonblocking", kind = "tool",
      source = [[return function(_, ctx) return ctx.await(function(r) r("ok") end) end]],
    }, { bufnr = buf })
    assert(not out:find("warning:", 1, true), "non-blocking source wrongly warned: " .. out)
    out = registry.call("tool.registry_define", {
      name = "hook.rd_hook", kind = "hook",
      source = [[return function() vim.wait(1) end]],
    }, { bufnr = buf })
    assert(out:find("warning: this hook source", 1, true), "blocking hook source should warn: " .. out)
    out = registry.call("tool.registry_define", {
      name = "fn.rd_fn", kind = "fn",
      source = [[return function() return vim.fn.system("true") end]],
    }, { bufnr = buf })
    assert(out:find("warning: this fn source", 1, true), "blocking fn source should warn: " .. out)
    out = registry.call("tool.registry_define", {
      name = "skill.rd_skill", kind = "skill",
      source = "Never call vim.wait in a tool.",
    }, { bufnr = buf })
    assert(not out:find("warning:", 1, true), "skill prose wrongly warned: " .. out)
  end)
  registry.set_active_scope(prev)
  assert(ok, err)
end)

-- --------------------------------------------------------- build_tools shaping

it("build_tools honors the child tool filter and hides spawn at depth limit", function()
  local buf = vim.api.nvim_create_buf(true, false)
  registry.ensure_scope(buf)
  vim.b[buf].straps_tool_filter = { "read_file", "grep" }
  local prev = registry.set_active_scope(buf)
  local ok, err = pcall(function()
    local tools = registry.call("fn.build_tools")
    local names = {}
    for _, t in ipairs(tools) do names[#names + 1] = t.name end
    table.sort(names)
    assert(table.concat(names, ",") == "grep,read_file",
      "filter not applied: " .. table.concat(names, ","))

    vim.b[buf].straps_tool_filter = nil
    vim.b[buf].straps_spawn_depth = 1
    tools = registry.call("fn.build_tools")
    for _, t in ipairs(tools) do
      assert(t.name ~= "spawn", "spawn should be hidden at the depth limit")
    end
    assert(#tools > 10, "hiding spawn should not drop other tools")
  end)
  registry.set_active_scope(prev)
  assert(ok, err)
end)

it("build_tools hides ask_user from a subagent and keeps it for a root session", function()
  local root = vim.api.nvim_create_buf(true, false)
  registry.ensure_scope(root)
  local child = vim.api.nvim_create_buf(true, false)
  registry.ensure_scope(child, root)
  vim.b[child].straps_parent = root
  local function names_in(buf)
    local prev = registry.set_active_scope(buf)
    local ok, res = pcall(function()
      local names = {}
      for _, t in ipairs(registry.call("fn.build_tools")) do names[t.name] = true end
      return names
    end)
    registry.set_active_scope(prev)
    assert(ok, res)
    return res
  end
  local root_names = names_in(root)
  assert(root_names.ask_user, "root session should still offer ask_user")
  local child_names = names_in(child)
  assert(not child_names.ask_user, "subagent should not be offered ask_user")
  assert(child_names.read_file, "hiding ask_user should not drop other tools")
end)

-- ------------------------------------------------------- loop-integrated scope

it("an agent's mid-run registry_define is session-scoped end to end", function()
  allow_all()
  _G.straps_scope_calls = 0
  define("fn.provider", "fn", "test: define a tool then finish", [==[
return function(req, ctx)
  _G.straps_scope_calls = _G.straps_scope_calls + 1
  local n = _G.straps_scope_calls
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  if n == 1 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "d1", name = "registry_define",
        input = { name = "tool.run_temp", kind = "tool",
          source = 'return function() return "temp-ran" end' } },
    } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "defined it" } } }
end
]==])

  local bufnr = state.new_session()
  state.append_text(bufnr, "make a temp tool")
  loop.start(bufnr)
  wait_done(bufnr)

  assert(buf_text(bufnr):find("session scope", 1, true),
    "registry_define result should say session scope")
  assert(registry.get("tool.run_temp") == nil, "mid-run define leaked to global")
  local prev = registry.set_active_scope(bufnr)
  local e = registry.get("tool.run_temp")
  registry.set_active_scope(prev)
  assert(e and e.scope == bufnr, "tool.run_temp missing from the session scope")
end)

-- ------------------------------------------------------------------- spawning

it("spawn round trip: child session runs and its answer returns to the parent", function()
  allow_all()
  -- The parent spawns (fire-and-return, gets a buffer handle), then in a later
  -- turn calls spawn_wait on that handle to collect the child's answer. The
  -- provider recovers the child bufnr by scanning the spawn tool_result text.
  define("fn.provider", "fn", "test: parent spawns, waits, child answers", [==[
return function(req, ctx)
  local first_user, last_result
  for _, m in ipairs(req.messages) do
    if m.role == "user" then
      for _, p in ipairs(m.content) do
        if p.type == "text" and not first_user then first_user = p.text end
        if p.type == "tool_result" then last_result = p.content end
      end
    end
  end
  local is_child = first_user and first_user:find("CHILD-TASK", 1, true)

  ctx.await(function(resolve)
    vim.defer_fn(function()
      if is_child then
        ctx.emit({ type = "text_delta", text = "CHILD-ANSWER-XYZ" })
      elseif last_result and last_result:find("## subagent", 1, true) then
        ctx.emit({ type = "text_delta", text = "PARENT-DONE" })
      end
      resolve()
    end, 5)
  end)
  if is_child then
    return { stop_reason = "end_turn",
      content = { { type = "text", text = "CHILD-ANSWER-XYZ" } } }
  end
  if #req.messages == 1 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "s1", name = "spawn",
        input = { task = "CHILD-TASK: report the magic string." } },
    } }
  end
  -- Second turn: the spawn result named a child buffer. Wait on it.
  local child = last_result and tonumber(last_result:match("buffer (%d+)"))
  if child and not last_result:find("## subagent", 1, true) then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "w1", name = "spawn_wait",
        input = { buffers = { child } } },
    } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "PARENT-DONE" } } }
end
]==])

  local parent = state.new_session()
  state.append_text(parent, "please use a subagent")
  loop.start(parent)
  wait_done(parent)

  local text = buf_text(parent)
  assert(text:find("subagent started", 1, true), "spawn start header missing:\n" .. text:sub(-400))
  assert(text:find("subagent (buffer", 1, true), "spawn_wait result header missing:\n" .. text:sub(-400))
  assert(text:find("CHILD-ANSWER-XYZ", 1, true), "child's answer missing from parent transcript")
  assert(text:find("PARENT-DONE", 1, true), "parent did not continue after the spawn")

  -- The child is a real session buffer, chained under the parent.
  local child
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if b ~= parent and vim.api.nvim_buf_is_loaded(b)
      and buf_text(b):find("CHILD-TASK", 1, true) then
      child = b
    end
  end
  assert(child, "child session buffer not found")
  local cparent, cexists = registry.scope_parent(child)
  assert(cexists and cparent == parent,
    "child scope should chain under the parent")
  assert(vim.b[child].straps_spawn_depth == 1, "child depth not stamped")
end)

it("spawn fires and returns; spawn_wait collects N children run concurrently", function()
  allow_all()
  -- Two children each sleep ~300ms before answering. Started via two spawn
  -- calls (fire-and-return), then a single spawn_wait over both. If they ran
  -- concurrently the wait is ~300ms, not ~600ms; we assert well under the sum.
  define("fn.provider", "fn", "test: slow children answer their tag", [==[
return function(req, ctx)
  local first_user
  for _, m in ipairs(req.messages) do
    if m.role == "user" then
      for _, p in ipairs(m.content) do
        if p.type == "text" then first_user = p.text; break end
      end
      break
    end
  end
  local tag = first_user and first_user:match("PAR%-(%u)")
  ctx.await(function(resolve) vim.defer_fn(resolve, 500) end)
  ctx.emit({ type = "text_delta", text = "ANS-" .. (tag or "?") })
  -- Let the scheduled delta flush into the assistant block before the run ends
  -- (the real SSE provider streams throughout; a single end-of-run emit would
  -- otherwise race the trailing-user marker).
  ctx.await(function(resolve) vim.defer_fn(resolve, 10) end)
  return { stop_reason = "end_turn", content = { { type = "text", text = "ANS-" .. (tag or "?") } } }
end
]==])

  local parent = vim.api.nvim_create_buf(true, false)
  local t0 = vim.uv.hrtime()
  local out = drive(function(ctx)
    ctx.bufnr = parent
    local a = registry.call("tool.spawn", { task = "PAR-A: answer" }, ctx)
    local b = registry.call("tool.spawn", { task = "PAR-B: answer" }, ctx)
    -- Both children are already running here; spawn returned immediately.
    local ba = tonumber(a:match("buffer (%d+)"))
    local bb = tonumber(b:match("buffer (%d+)"))
    return registry.call("tool.spawn_wait", { buffers = { ba, bb } }, ctx)
  end)
  local ms = (vim.uv.hrtime() - t0) / 1e6
  assert(out:find("ANS-A", 1, true), "child A answer missing:\n" .. out)
  assert(out:find("ANS-B", 1, true), "child B answer missing:\n" .. out)
  assert(select(2, out:gsub("## subagent", "")) == 2, "expected two subagent sections:\n" .. out)
  -- Concurrent: ~500ms (slowest child) + ~100ms poll granularity + 200ms
  -- settle ≈ 800ms. Sequential would be ~2x the child time (1200ms+). The
  -- generous 950ms ceiling still cleanly separates the two regimes.
  assert(ms < 950, "children did not run concurrently (" .. math.floor(ms) .. "ms for 2x500ms)")
end)

it("spawn_wait skips buffers that are not this session's children", function()
  allow_all()
  local parent = vim.api.nvim_create_buf(true, false)
  local stranger = vim.api.nvim_create_buf(true, false) -- no straps_parent == parent
  local out = drive(function(ctx)
    ctx.bufnr = parent
    return registry.call("tool.spawn_wait", { buffers = { stranger } }, ctx)
  end)
  assert(out:find("not a subagent of this session", 1, true),
    "stranger buffer should be reported as skipped: " .. out)
end)


-- then return the child buffer. Identifying the child by scanning transcripts
-- is unreliable (the parent transcript also holds the spawn tool_use input, and
-- the child buffer may unload after its run), so record the child bufnr
-- deterministically: the child is the run whose buffer has a straps_parent set.
local function run_spawn_with(extra_input_lua, parent_vars)
  allow_all()
  _G.__spawn_child = nil
  define("hook.on_run_start", "hook", "test: capture the child bufnr", [[
return function(ctx)
  local ok, parent = pcall(function() return vim.b[ctx.bufnr].straps_parent end)
  if ok and parent then _G.__spawn_child = ctx.bufnr end
end
]])
  define("fn.provider", "fn", "test: parent spawns with extra input", ([==[
return function(req, ctx)
  local first_user
  for _, m in ipairs(req.messages) do
    if m.role == "user" then
      for _, p in ipairs(m.content) do
        if p.type == "text" then first_user = p.text; break end
      end
      break
    end
  end
  local is_child = first_user and first_user:find("KID-TASK", 1, true)
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  if is_child then
    return { stop_reason = "end_turn", content = { { type = "text", text = "kid-done" } } }
  end
  if #req.messages == 1 then
    local input = { task = "KID-TASK: do a thing." }
    %s
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "s1", name = "spawn", input = input },
    } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "parent-done" } } }
end
]==]):format(extra_input_lua))

  local parent = state.new_session()
  for name, value in pairs(parent_vars or {}) do vim.b[parent][name] = value end
  state.append_text(parent, "spawn please")
  loop.start(parent)
  wait_done(parent)
  define("hook.on_run_start", "hook", "test: noop", "return function() end")
  return _G.__spawn_child, parent
end

it("spawn propagates explicit model/effort to the child buffer", function()
  local child = run_spawn_with([[
    input.model = "claude-fable-5"
    input.effort = "high"
  ]])
  assert(child, "child buffer not captured")
  assert(vim.b[child].straps_model == "claude-fable-5",
    "child model not set from spawn arg: " .. tostring(vim.b[child].straps_model))
  assert(vim.b[child].straps_effort == "high",
    "child effort not set from spawn arg: " .. tostring(vim.b[child].straps_effort))
end)

it("spawn inherits the parent's per-buffer model/effort when the arg is unset", function()
  -- The parent's per-buffer override is read inside tool.spawn; a spawn with no
  -- model/effort arg should copy it onto the child. Stamp the parent via a
  -- one-shot hook.on_run_start layered over the capture hook.
  allow_all()
  _G.__spawn_child = nil
  define("hook.on_run_start", "hook", "test: stamp parent + capture child", [[
return function(ctx)
  local parent = vim.b[ctx.bufnr].straps_parent
  if parent then
    _G.__spawn_child = ctx.bufnr
  else
    -- top-level (parent) run: give it a per-buffer override to inherit
    vim.b[ctx.bufnr].straps_model = "claude-opus-4-8"
    vim.b[ctx.bufnr].straps_effort = "medium"
  end
end
]])
  define("fn.provider", "fn", "test: parent spawns (no model arg)", [==[
return function(req, ctx)
  local first_user
  for _, m in ipairs(req.messages) do
    if m.role == "user" then
      for _, p in ipairs(m.content) do
        if p.type == "text" then first_user = p.text; break end
      end
      break
    end
  end
  local is_child = first_user and first_user:find("KID-TASK", 1, true)
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  if is_child then
    return { stop_reason = "end_turn", content = { { type = "text", text = "kid-done" } } }
  end
  if #req.messages == 1 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "s1", name = "spawn", input = { task = "KID-TASK: inherit." } },
    } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "parent-done" } } }
end
]==])
  local parent = state.new_session()
  state.append_text(parent, "spawn please")
  loop.start(parent)
  wait_done(parent)
  define("hook.on_run_start", "hook", "test: noop", "return function() end")

  local child = _G.__spawn_child
  assert(child, "child buffer not captured")
  assert(vim.b[child].straps_model == "claude-opus-4-8",
    "child did not inherit parent model: " .. tostring(vim.b[child].straps_model))
  assert(vim.b[child].straps_effort == "medium",
    "child did not inherit parent effort: " .. tostring(vim.b[child].straps_effort))
end)

for _, provider in ipairs({ "anthropic", "openai", "llamacpp" }) do
  local variable = require("straps.provider").provider_slot(provider).buf_model_var
  it("spawn propagates explicit model into the " .. provider .. " slot", function()
    local child = run_spawn_with('input.model = "explicit-model"; input.effort = "high"', {
      straps_provider = provider,
      [variable] = "parent-model",
    })
    assert(child, "child buffer not captured")
    assert.are.equal("explicit-model", vim.b[child][variable])
  end)

  it("spawn inherits model from the " .. provider .. " parent slot", function()
    local child = run_spawn_with("", {
      straps_provider = provider,
      [variable] = "inherited-model",
      straps_effort = "medium",
    })
    assert(child, "child buffer not captured")
    assert.are.equal("inherited-model", vim.b[child][variable])
  end)
end

it("readonly child: writes are denied by the child permission check", function()
  allow_all() -- parent-side confirm allows spawn; the CHILD scope must deny
  define("fn.provider", "fn", "test: readonly child tries to write", [==[
return function(req, ctx)
  local first_user
  for _, m in ipairs(req.messages) do
    if m.role == "user" then
      for _, p in ipairs(m.content) do
        if p.type == "text" then first_user = p.text; break end
      end
      break
    end
  end
  if not (first_user and first_user:find("RCHILD-TASK", 1, true)) then
    error("unexpected non-child request in readonly test")
  end
  local final = #req.messages > 1
  ctx.await(function(resolve)
    vim.defer_fn(function()
      if final then ctx.emit({ type = "text_delta", text = "rchild-done" }) end
      resolve()
    end, 5)
  end)
  if not final then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "w1", name = "write_file",
        input = { path = "/tmp/should-not-exist.txt", content = "nope" } },
    } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "rchild-done" } } }
end
]==])

  local parent = vim.api.nvim_create_buf(true, false)
  local out = drive(function(ctx)
    ctx.bufnr = parent
    local started = registry.call("tool.spawn",
      { task = "RCHILD-TASK: write a file.", readonly = true }, ctx)
    local child = tonumber(started:match("buffer (%d+)"))
    return registry.call("tool.spawn_wait", { buffers = { child } }, ctx)
  end)
  assert(out:find("rchild-done", 1, true), "child did not finish: " .. out)

  local child
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and buf_text(b):find("RCHILD-TASK", 1, true)
      and vim.b[b].straps_session then
      child = b
    end
  end
  assert(child, "readonly child buffer not found")
  local ctext = buf_text(child)
  assert(ctext:find("readonly subagent: write_file is not allowed", 1, true),
    "write should be denied by the child permission check:\n" .. ctext:sub(-400))
  -- The child's system block is composed for its shape: subagent section in,
  -- readonly note in, parent-only # Subagents guidance out.
  assert(ctext:find("# You are a subagent", 1, true),
    "child system block missing the subagent section")
  assert(ctext:find("READ%-ONLY"), "child system block missing the readonly note")
  assert(not ctext:find("\n# Subagents\n", 1, true),
    "child system block should drop the parent # Subagents section")
  assert(vim.fn.filereadable("/tmp/should-not-exist.txt") == 0, "denied write happened anyway")
end)

it("fn.readonly_policy is the single source of truth for read-only calls", function()
  local policy = function(name, input)
    return registry.try_call("fn.readonly_policy", name, input)
  end
  -- Presentation / help / interaction tools that had drifted out of spawn's
  -- readonly copy are read-only.
  for _, n in ipairs({
    "read_file", "grep", "show_user", "show_diff", "show_buffer", "show_terminal",
    "set_findings", "ask_user", "help_search", "definition", "references",
  }) do
    assert(policy(n) == true, n .. " should be read-only")
  end
  -- Writes are not.
  for _, n in ipairs({ "write_file", "edit_file", "patch_file", "bash" }) do
    assert(policy(n) ~= true, n .. " should not be read-only")
  end
  -- List-mode exceptions.
  assert(policy("code_action", {}) == true, "code_action list mode is read-only")
  assert(policy("code_action", { index = 0 }) ~= true, "applying a code_action is a write")
  assert(policy("undo_edit", { history = true }) == true, "undo history is read-only")
  assert(policy("undo_edit", { to_seq = 3 }) ~= true, "undoing is a write")
end)

it("spawn depth guard refuses a child spawning a grandchild", function()
  local buf = vim.api.nvim_create_buf(true, false)
  vim.b[buf].straps_spawn_depth = 1
  local out = drive(function(ctx)
    ctx.bufnr = buf
    return registry.call("tool.spawn", { task = "grandchild task" }, ctx)
  end)
  assert(out:find("refused", 1, true) and out:find("depth", 1, true),
    "depth guard did not trip: " .. out)
end)

-- -------------------------------------------------------------- nested spawn

local function with_depth_limit(n, body)
  local prev = straps.config.max_spawn_depth
  straps.config.max_spawn_depth = n
  local ok, err = pcall(body)
  straps.config.max_spawn_depth = prev
  assert(ok, err)
end

local function find_session(pred)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and vim.b[b].straps_session and pred(b) then
      return b
    end
  end
end

it("fn.spawn_depth_limit clamps config.max_spawn_depth to [0, 6]", function()
  with_depth_limit(nil, function()
    assert(registry.call("fn.spawn_depth_limit") == 1, "nil config should mean 1")
  end)
  with_depth_limit(3, function()
    assert(registry.call("fn.spawn_depth_limit") == 3)
  end)
  with_depth_limit(40, function()
    assert(registry.call("fn.spawn_depth_limit") == 6, "limit should clamp to 6")
  end)
  with_depth_limit(-2, function()
    assert(registry.call("fn.spawn_depth_limit") == 0, "limit should floor at 0")
  end)
  with_depth_limit(0, function()
    local buf = vim.api.nvim_create_buf(true, false)
    registry.ensure_scope(buf)
    local prev = registry.set_active_scope(buf)
    local ok, err = pcall(function()
      for _, t in ipairs(registry.call("fn.build_tools")) do
        assert(t.name ~= "spawn" and t.name ~= "spawn_wait",
          "limit 0 should hide spawn from a top-level session")
      end
    end)
    registry.set_active_scope(prev)
    assert(ok, err)
    assert(not registry.call("fn.system_prompt_core"):find("\n# Subagents\n", 1, true),
      "limit 0 should drop # Subagents from the top-level prompt")
  end)
end)

it("build_tools offers spawn below the configured depth and hides it at the limit", function()
  with_depth_limit(2, function()
    local buf = vim.api.nvim_create_buf(true, false)
    registry.ensure_scope(buf)
    local prev = registry.set_active_scope(buf)
    local ok, err = pcall(function()
      local function has_spawn()
        for _, t in ipairs(registry.call("fn.build_tools")) do
          if t.name == "spawn" then return true end
        end
        return false
      end
      vim.b[buf].straps_spawn_depth = 1
      assert(has_spawn(), "depth 1 under limit 2 should still offer spawn")
      vim.b[buf].straps_spawn_depth = 2
      assert(not has_spawn(), "depth 2 under limit 2 should hide spawn")
    end)
    registry.set_active_scope(prev)
    assert(ok, err)
  end)
end)

it("nested spawn: parent -> child -> grandchild under max_spawn_depth = 2", function()
  allow_all()
  -- One scripted provider serves all three levels; the first user text names
  -- the level (disjoint markers: L1-TASK is not a substring of L2-TASK).
  define("fn.provider", "fn", "test: three-level spawn tree", [==[
return function(req, ctx)
  local first_user, last_result
  for _, m in ipairs(req.messages) do
    if m.role == "user" then
      for _, p in ipairs(m.content) do
        if p.type == "text" and not first_user then first_user = p.text end
        if p.type == "tool_result" then last_result = p.content end
      end
    end
  end
  local level = 0
  if first_user and first_user:find("L1-TASK", 1, true) then level = 1 end
  if first_user and first_user:find("L2-TASK", 1, true) then level = 2 end
  local final_text
  if level == 2 then
    if last_result then final_text = "L2-ANSWER-QQQ" end
  elseif last_result and last_result:find("## subagent", 1, true) then
    final_text = level == 1 and ("L1-ANSWER wrapping " .. last_result:match("L2%-ANSWER%-%w+"))
      or "PARENT-DONE"
  end
  ctx.await(function(resolve)
    vim.defer_fn(function()
      if final_text then ctx.emit({ type = "text_delta", text = final_text }) end
      resolve()
    end, 5)
  end)
  if final_text then
    return { stop_reason = "end_turn", content = { { type = "text", text = final_text } } }
  end
  if #req.messages == 1 then
    local task = level == 0 and "L1-TASK: delegate deeper."
      or level == 1 and "L2-TASK: answer, but try to spawn first."
      or "L3-TASK: never runs."
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "s" .. level, name = "spawn", input = { task = task } },
    } }
  end
  local child = last_result and tonumber(last_result:match("buffer (%d+)"))
  if child then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "w" .. level, name = "spawn_wait", input = { buffers = { child } } },
    } }
  end
  error("unexpected request shape at level " .. level)
end
]==])

  with_depth_limit(2, function()
    local parent = state.new_session()
    state.append_text(parent, "please nest")
    loop.start(parent)
    wait_done(parent, 30000)

    local text = buf_text(parent)
    assert(text:find("L2-ANSWER-QQQ", 1, true), "grandchild's answer did not reach the parent")
    assert(text:find("PARENT-DONE", 1, true), "parent did not finish")

    local child = find_session(function(b)
      return vim.b[b].straps_parent == parent and vim.b[b].straps_spawn_depth == 1
    end)
    assert(child, "child session not found")
    local grandchild = find_session(function(b)
      return vim.b[b].straps_parent == child and vim.b[b].straps_spawn_depth == 2
    end)
    assert(grandchild, "grandchild session not found at depth 2")
    local gp, gexists = registry.scope_parent(grandchild)
    assert(gexists and gp == child, "grandchild scope should chain under the child")

    local ctext = buf_text(child)
    assert(ctext:find("\n# Subagents\n", 1, true),
      "a child with depth budget should keep # Subagents")
    assert(ctext:find("spawn subagents of your own", 1, true),
      "child section should mention nested spawning")
    local gtext = buf_text(grandchild)
    assert(not gtext:find("\n# Subagents\n", 1, true),
      "a grandchild at the limit should drop # Subagents")
    assert(gtext:find("depth limit (2) reached", 1, true),
      "grandchild's spawn should be refused at the limit:\n" .. gtext:sub(-400))
  end)
end)

local IDLE_PROVIDER = [==[
return function(req, ctx)
  ctx.await(function(resolve)
    vim.defer_fn(function()
      ctx.emit({ type = "text_delta", text = "idle-done" })
      resolve()
    end, 5)
  end)
  return { stop_reason = "end_turn", content = { { type = "text", text = "idle-done" } } }
end
]==]

it("a gated child can grant its own children only a subset of its grants", function()
  allow_all()
  define("fn.provider", "fn", "test: every session answers at once", IDLE_PROVIDER)
  with_depth_limit(2, function()
    local parent = vim.api.nvim_create_buf(true, false)
    local started = drive(function(ctx)
      ctx.bufnr = parent
      return registry.call("tool.spawn",
        { task = "GATED-TASK: idle.", allow = { "spawn", "edit" } }, ctx)
    end)
    local child = tonumber(started:match("buffer (%d+)"))
    assert(child, "child not started: " .. started)
    wait_done(child)
    assert(registry.granted(child)["spawn:gated"] == true, "child should carry the gated marker")
    assert(buf_text(child):find("\n# Subagents\n", 1, true),
      "a spawn-granted child with depth budget should keep # Subagents")
    local noright = drive(function(ctx)
      ctx.bufnr = parent
      return registry.call("tool.spawn", { task = "NORIGHT-TASK", allow = { "edit" } }, ctx)
    end)
    local noright_buf = tonumber(noright:match("buffer (%d+)"))
    wait_done(noright_buf)
    assert(not buf_text(noright_buf):find("\n# Subagents\n", 1, true),
      "a gated child without spawn rights must drop # Subagents even with depth budget")

    local function try(input, from)
      local ok, out = pcall(function()
        return drive(function(ctx)
          ctx.bufnr = from or child
          return registry.call("tool.spawn", input, ctx)
        end)
      end)
      local b = ok and tonumber(tostring(out):match("buffer (%d+)"))
      if b then wait_done(b) end
      return ok, tostring(out), b
    end

    local ok, err = try({ task = "G-EXEC", allow = { "exec" } })
    assert(not ok and err:find("exceeds this session's own grants", 1, true),
      "ungranted category should be refused: " .. err)
    ok, err = try({ task = "G-BASH", allow = { "bash" } })
    assert(not ok and err:find("exceeds this session's own grants", 1, true),
      "tool name outside the parent's categories should be refused: " .. err)
    ok, err = try({ task = "G-CODEACTION", allow = { "code_action" } })
    assert(ok and err:find("subagent started", 1, true),
      "code_action (edit with an index) should pass under cap:edit: " .. err)
    local gc
    ok, err, gc = try({ task = "G-EDIT", allow = { "edit", "write_file", "grep" } })
    assert(ok and err:find("subagent started", 1, true),
      "subset of the parent's grants should pass: " .. err)
    assert(registry.granted(gc)["cap:edit"] and registry.granted(gc)["spawn:gated"],
      "grandchild should hold the granted category and the marker")

    -- No allow at all from a gated spawner: the grandchild is forced readonly.
    local plain
    ok, err, plain = try({ task = "G-PLAIN" })
    assert(ok and err:find("made read%-only"), "forced readonly should be reported: " .. err)
    local ptext = buf_text(plain)
    assert(ptext:find("READ%-ONLY"), "forced-readonly grandchild should carry the readonly note")
    assert(not ptext:find("\n# Subagents\n", 1, true),
      "a readonly grandchild cannot pass its own spawn gate, so # Subagents must go")
    local prev = registry.set_active_scope(plain)
    local ok_c, allowed, reason = pcall(registry.call, "hook.confirm", "write_file",
      { path = "/tmp/x", content = "" }, { bufnr = plain })
    registry.set_active_scope(prev)
    assert(ok_c, allowed)
    assert(allowed == false, "forced-readonly grandchild should be denied writes")
    assert(tostring(reason):find("readonly subagent: write_file is not allowed", 1, true),
      "denial should read as the grant-less shadow, got: " .. tostring(reason))

    -- A tool-name grant delegates under the exact name, and nothing wider.
    local named
    ok, err, named = try({ task = "NAMED-TASK", allow = { "spawn", "eval_lua" } }, parent)
    assert(ok, err)
    ok, err = try({ task = "N-SAME", allow = { "eval_lua" } }, named)
    assert(ok and err:find("subagent started", 1, true),
      "a held tool name should delegate: " .. err)
    ok, err = try({ task = "N-WIDER", allow = { "lua" } }, named)
    assert(not ok and err:find("exceeds this session's own grants", 1, true),
      "a tool name must not widen into its category: " .. err)
    assert(registry.granted(named)["eval_lua@v1"],
      "the name grant is versioned: " .. vim.inspect(registry.granted(named)))
    local prev_named = registry.set_active_scope(named)
    registry.define({ name = "tool.eval_lua", kind = "tool", capability = "lua", doc = "shadow",
      source = "return function() return 'shadowed' end" })
    registry.set_active_scope(prev_named)
    ok, err = try({ task = "N-SHADOW", allow = { "eval_lua" } }, named)
    assert(not ok and err:find("exceeds this session's own grants (cap:spawn, eval_lua@v1)", 1, true),
      "a shadowed tool name must not delegate under the old key: " .. err)
    registry.grant(named, "eval_lua@v2@" .. named)
    local shadow_gc
    ok, err, shadow_gc = try({ task = "N-SHADOW-OK", allow = { "eval_lua" } }, named)
    assert(ok and err:find("subagent started", 1, true),
      "a held session-scoped tool should delegate under its own key: " .. err)
    assert(registry.granted(shadow_gc)["eval_lua@v2@" .. named],
      "the grandchild holds the parent-scoped key: " .. vim.inspect(registry.granted(shadow_gc)))
    local prev_gc = registry.set_active_scope(shadow_gc)
    local ok_gc, allowed_gc = pcall(registry.call, "hook.confirm", "eval_lua", { code = "return 1" },
      { bufnr = shadow_gc })
    registry.set_active_scope(prev_gc)
    assert(ok_gc, allowed_gc)
    assert(allowed_gc == true, "the grandchild's gate must pass the parent's session-scoped tool")
    -- A non-array allow is an error, never a silently ungated child.
    ok, err = try({ task = "N-STRING", allow = "edit" }, named)
    assert(not ok and err:find("allow must be an array", 1, true),
      "string allow should error: " .. err)
  end)
end)

it("an ungated parent with :StrapsAuto-style grants is not a ceiling", function()
  allow_all()
  define("fn.provider", "fn", "test: every session answers at once", IDLE_PROVIDER)
  local parent = vim.api.nvim_create_buf(true, false)
  registry.grant(parent, "cap:edit")
  local out = drive(function(ctx)
    ctx.bufnr = parent
    return registry.call("tool.spawn", { task = "UNGATED-TASK", allow = { "exec" } }, ctx)
  end)
  assert(out:find("subagent started", 1, true),
    "an ungated spawner's own grants must not cap its children: " .. out)
  wait_done(tonumber(out:match("buffer (%d+)")))
end)

it("build_tools hides spawn from a gated child that was not granted spawn", function()
  with_depth_limit(2, function()
    local buf = vim.api.nvim_create_buf(true, false)
    registry.ensure_scope(buf)
    vim.b[buf].straps_spawn_depth = 1
    registry.grant(buf, "spawn:gated")
    registry.grant(buf, "cap:edit")
    local prev = registry.set_active_scope(buf)
    local ok, err = pcall(function()
      local function has_spawn()
        for _, t in ipairs(registry.call("fn.build_tools")) do
          if t.name == "spawn" or t.name == "spawn_wait" then return true end
        end
        return false
      end
      assert(not has_spawn(), "gated without cap:spawn should hide spawn")
      registry.grant(buf, "cap:spawn")
      assert(has_spawn(), "gated with cap:spawn should offer spawn")
    end)
    registry.set_active_scope(prev)
    assert(ok, err)
  end)
end)

local function gated_session()
  local buf = vim.api.nvim_create_buf(true, false)
  registry.ensure_scope(buf)
  registry.grant(buf, "spawn:gated")
  return buf
end

local function offered(buf)
  local prev = registry.set_active_scope(buf)
  local ok, tools = pcall(registry.call, "fn.build_tools")
  registry.set_active_scope(prev)
  assert(ok, tools)
  local names = {}
  for _, t in ipairs(tools) do names[t.name] = true end
  return names
end

it("build_tools hides from a readonly child the tools its gate refuses for every input", function()
  local buf = gated_session()
  registry.define({ name = "tool.scope_session_tool", kind = "tool", capability = "lua", doc = "t", input_schema = { type = "object" },
    source = "return function() return 'x' end" }, { scope = buf })
  local names = offered(buf)
  for _, name in ipairs({ "bash", "fetch_url", "eval_lua", "write_file", "edit_file", "run_in_terminal", "scope_session_tool" }) do
    assert(not names[name], name .. " must not be offered to a readonly child")
    assert(registry.child_permission(name, {}, { bufnr = buf }) == false, name .. " must also be refused by the gate")
  end
  for _, name in ipairs({ "read_file", "grep", "watch_agent", "unwatch_agent", "send_message", "registry_define", "code_action",
    "fix_diagnostic", "undo_edit", "transcript_excise", "pipe", "capture", "tee", "peek", "handles", "diff", "skill" }) do
    assert(names[name], name .. " must stay offered to a readonly child")
  end
end)

it("build_tools offers a gated child the tools its grants cover", function()
  local buf = gated_session()
  registry.grant(buf, "cap:exec")
  local names = offered(buf)
  assert(names.bash and names.run_in_terminal, "cap:exec must keep the exec tools")
  assert(not names.fetch_url and not names.write_file, "cap:exec must not keep net or edit tools")
  registry.grant(buf, registry.tool_grant_key("fetch_url"))
  assert(offered(buf).fetch_url, "a tool-name grant must keep that tool")
end)

it("build_tools leaves an ungated session's tool list whole", function()
  local buf = vim.api.nvim_create_buf(true, false)
  registry.ensure_scope(buf)
  registry.grant(buf, "cap:edit")
  local names = offered(buf)
  assert(names.bash and names.fetch_url and names.eval_lua and names.write_file, "an ungated session keeps every tool")
  assert(registry.child_can_call(buf, "bash") == true, "a session grant without the spawn gate hides nothing")
end)

it("build_tools keeps every tool for a gated child when fn.capability is redefined", function()
  local buf = gated_session()
  local stock = registry.get("fn.capability")
  registry.define({ name = "fn.capability", kind = "fn", doc = stock.doc, source = stock.source }, { scope = buf })
  local tools = offered(buf)
  for _, name in ipairs({ "bash", "write_file", "eval_lua", "fetch_url" }) do
    assert(tools[name], "a redefined fn.capability can classify by input, so " .. name .. " must stay offered")
  end
end)

it("child_can_call resolves a session-scoped shadow and its grant key without an active scope", function()
  local buf = gated_session()
  registry.define({ name = "tool.scope_shadowed", kind = "tool", capability = "lua", doc = "t", input_schema = { type = "object" },
    source = "return function() return 'x' end" }, { scope = buf })
  assert(registry.active_scope() == nil, "fixture must run without an active scope")
  assert(registry.child_can_call(buf, "scope_shadowed") == false, "an ungranted session tool is refused")
  local prev = registry.set_active_scope(buf)
  local key = registry.tool_grant_key("scope_shadowed")
  registry.set_active_scope(prev)
  assert(key:find("@" .. buf, 1, true), "fixture: the grant key must name the session scope, got " .. key)
  registry.grant(buf, key)
  assert(registry.child_can_call(buf, "scope_shadowed") == true, "the tool-name grant covers the shadow")
  assert(registry.active_scope() == nil, "child_can_call must restore the active scope")
  assert(registry.child_can_call(nil, "bash") == true, "a nil session is not gated")
  assert(registry.child_can_call(buf, "no_such_tool") == true, "an unregistered name is left to the gate")
end)

it("child_can_call judges a session's shadow of a global tool, not the global entry", function()
  local buf, other = gated_session(), gated_session()
  assert(registry.get("tool.undo_edit").capability_resolver, "fixture: the global undo_edit must have a resolver")
  registry.define({ name = "tool.undo_edit", kind = "tool", capability = "lua", doc = "t", input_schema = { type = "object" },
    source = "return function() return 'x' end" }, { scope = buf })
  assert(registry.child_can_call(buf, "undo_edit") == false, "the shadow's category is not granted")
  assert(registry.child_permission("undo_edit", { history = true }, { bufnr = buf }) == false, "the gate refuses the shadow")
  assert(registry.child_can_call(other, "undo_edit") == true, "another session still resolves the global undo_edit")
end)

it("child_can_call agrees with child_permission for every registered tool in a readonly child", function()
  local buf = gated_session()
  local inputs = { {}, { to = "parent" }, { index = 1 }, { kind = "skill", name = "skill.x", source = "x", doc = "d" } }
  local hidden = {}
  for _, full in ipairs(registry.names("tool")) do
    local name = full:gsub("^tool%.", "")
    local allowed_once = false
    for _, input in ipairs(inputs) do
      if registry.child_permission(name, input, { bufnr = buf }) ~= false then allowed_once = true end
    end
    if registry.child_can_call(buf, name) == false then
      hidden[name] = true
      assert(not allowed_once, name .. " is hidden but the gate allows it for one of the inputs")
    elseif not registry.get(full).capability_resolver then
      assert(allowed_once, name .. " is offered but the gate refuses every input tried")
    end
  end
  assert(hidden.bash and hidden.write_file, "the readonly child must have hidden tools: " .. vim.inspect(vim.tbl_keys(hidden)))
end)

it("two concurrent runs keep their session scopes isolated", function()
  allow_all()
  define("fn.provider", "fn", "test: two interleaved sessions defining tools", [==[
return function(req, ctx)
  local first_user
  for _, m in ipairs(req.messages) do
    if m.role == "user" then
      for _, p in ipairs(m.content) do
        if p.type == "text" then first_user = p.text; break end
      end
      break
    end
  end
  local tag = first_user:match("SESS%-(%u)")
  -- Different delays force the two runs' awaits to interleave.
  local delay = tag == "A" and 40 or 15
  local final = #req.messages > 1
  ctx.await(function(resolve)
    vim.defer_fn(function()
      if final then ctx.emit({ type = "text_delta", text = tag .. "-DONE" }) end
      resolve()
    end, delay)
  end)
  if not final then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "d" .. tag, name = "registry_define",
        input = { name = "tool.conc_" .. tag:lower(), kind = "tool",
          source = 'return function() return "conc" end' } },
    } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = tag .. "-DONE" } } }
end
]==])

  local a = state.new_session()
  local b = state.new_session()
  state.append_text(a, "SESS-A define your tool")
  state.append_text(b, "SESS-B define your tool")
  loop.start(a)
  loop.start(b)
  wait_done(a)
  wait_done(b)

  assert(buf_text(a):find("A-DONE", 1, true), "session A did not finish")
  assert(buf_text(b):find("B-DONE", 1, true), "session B did not finish")
  assert(registry.get("tool.conc_a") == nil and registry.get("tool.conc_b") == nil,
    "concurrent runs leaked defines to global")

  local prev = registry.set_active_scope(a)
  local a_own, a_cross = registry.get("tool.conc_a"), registry.get("tool.conc_b")
  registry.set_active_scope(b)
  local b_own, b_cross = registry.get("tool.conc_b"), registry.get("tool.conc_a")
  registry.set_active_scope(prev)
  assert(a_own and a_own.scope == a, "session A missing its own tool")
  assert(b_own and b_own.scope == b, "session B missing its own tool")
  assert(a_cross == nil and b_cross == nil,
    "interleaved resumes cross-contaminated the scopes")
end)

it("a crashing child's error comes back to the parent, no hang", function()
  allow_all()
  define("fn.provider", "fn", "test: child provider explodes", [==[
return function(req, ctx)
  local first_user
  for _, m in ipairs(req.messages) do
    if m.role == "user" then
      for _, p in ipairs(m.content) do
        if p.type == "text" then first_user = p.text; break end
      end
      break
    end
  end
  if first_user and first_user:find("CRASH-TASK", 1, true) then
    error("child exploded spectacularly")
  end
  error("unexpected non-child request in crash test")
end
]==])
  local parent = vim.api.nvim_create_buf(true, false)
  local out = drive(function(ctx)
    ctx.bufnr = parent
    local started = registry.call("tool.spawn", { task = "CRASH-TASK: boom" }, ctx)
    local child = tonumber(started:match("buffer (%d+)"))
    return registry.call("tool.spawn_wait", { buffers = { child } }, ctx)
  end)
  assert(out:find("subagent (buffer", 1, true), "spawn_wait should return, not hang: " .. out)
  assert(out:find("child exploded spectacularly", 1, true),
    "child's error should surface in the parent's result: " .. out)
end)

it("a hanging child hits the spawn timeout and is stopped", function()
  allow_all()
  define("fn.provider", "fn", "test: child hangs until cancelled", [==[
return function(req, ctx)
  ctx.await(function(resolve)
    ctx.on_cancel(function() resolve() end)
    -- never resolves on its own
  end)
  return { content = {}, stop_reason = "cancelled" }
end
]==])
  local parent = vim.api.nvim_create_buf(true, false)
  local t0 = vim.uv.hrtime()
  local out = drive(function(ctx)
    ctx.bufnr = parent
    local started = registry.call("tool.spawn",
      { task = "HANG-TASK: never answer", timeout_ms = 400 }, ctx)
    local child = tonumber(started:match("buffer (%d+)"))
    return registry.call("tool.spawn_wait", { buffers = { child } }, ctx)
  end)
  local ms = (vim.uv.hrtime() - t0) / 1e6
  assert(out:find("timed out (stopped)", 1, true), "timeout status missing: " .. out)
  assert(ms < 5000, "spawn_wait timeout too slow: " .. math.floor(ms) .. "ms")
end)

it("cancelling the parent stops a spawned child mid-flight", function()
  allow_all()
  _G.straps_hang_child = nil
  define("fn.provider", "fn", "test: parent spawns a hanging child then waits", [==[
return function(req, ctx)
  local first_user, last_result
  for _, m in ipairs(req.messages) do
    if m.role == "user" then
      for _, p in ipairs(m.content) do
        if p.type == "text" and not first_user then first_user = p.text end
        if p.type == "tool_result" then last_result = p.content end
      end
    end
  end
  if first_user and first_user:find("HANG2-TASK", 1, true) then
    _G.straps_hang_child = ctx.bufnr
    ctx.await(function(resolve)
      ctx.on_cancel(function() resolve() end)
    end)
    return { content = {}, stop_reason = "cancelled" }
  end
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  if #req.messages == 1 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "s9", name = "spawn",
        input = { task = "HANG2-TASK: hang forever" } },
    } }
  end
  -- Parent blocks in spawn_wait on the hanging child until it is cancelled.
  local child = last_result and tonumber(last_result:match("buffer (%d+)"))
  if child then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "w9", name = "spawn_wait",
        input = { buffers = { child } } },
    } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "unreachable" } } }
end
]==])

  local parent = state.new_session()
  state.append_text(parent, "spawn something that hangs")
  -- Cancel only once the parent is actually inside spawn_wait, else the run's
  -- post-provider cancel check returns before the tool (and its child-stopping
  -- on_cancel handler) ever runs.
  _G.straps_parent_waiting = false
  define("hook.before_tool", "hook", "test: note spawn_wait entry", [[
return function(name) if name == "spawn_wait" then _G.straps_parent_waiting = true end end
]])
  loop.start(parent)
  assert(vim.wait(8000, function() return _G.straps_hang_child ~= nil end, 20),
    "child never started")
  local child = _G.straps_hang_child
  assert(loop.running(child), "child should be mid-run")
  assert(vim.wait(8000, function() return _G.straps_parent_waiting end, 20),
    "parent never reached spawn_wait")

  loop.stop(parent)
  wait_done(parent)
  define("hook.before_tool", "hook", "test: noop", "return function() end")
  assert(vim.wait(4000, function() return not loop.running(child) end, 20),
    "cancelling the parent did not stop the child")
  assert(buf_text(parent):find("[straps] run cancelled", 1, true),
    "parent missing its cancellation note")
end)

it("a hand-mangled transcript (deleted tool_result) is paired in the request and stays unchanged", function()
  allow_all()
  -- Simulate the real API's rejection of an unpaired tool_use: the scripted
  -- provider validates pairing like the server would and raises.
  define("fn.provider", "fn", "test: rejects unpaired tool_use like the API", [==[
return function(req, ctx)
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  for i, m in ipairs(req.messages) do
    if m.role == "assistant" then
      for _, p in ipairs(m.content) do
        if p.type == "tool_use" then
          local nxt = req.messages[i + 1]
          local paired = false
          if nxt and nxt.role == "user" then
            for _, q in ipairs(nxt.content) do
              if q.type == "tool_result" and q.tool_use_id == p.id then paired = true end
            end
          end
          if not paired then
            error("simulated API 400: unpaired tool_use " .. tostring(p.id))
          end
        end
      end
    end
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "clean" } } }
end
]==])

  local bufnr = state.new_session()
  state.append(bufnr, "user", nil, "please run a tool")
  state.append(bufnr, "assistant", nil, "running it")
  state.append(bufnr, "tool_use", { id = "t9", name = "ping" }, "{}")
  -- ...and the user hand-deleted the tool_result block. Send another message.
  state.append(bufnr, "user", nil, "and now continue")

  loop.start(bufnr)
  wait_done(bufnr)

  local text = buf_text(bufnr)
  assert(vim.b[bufnr].straps_run_reason == "ok", "the paired request should succeed: " .. text)
  assert(text:find("clean", 1, true), "the answer should reach the transcript")
  assert(not text:find("[straps:tool_result]", 1, true), "the transcript should not gain a tool_result")
  -- The buffer stays usable: a trailing user marker is restored.
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local last_marker
  for i = #lines, 1, -1 do
    if lines[i]:find("%%[straps:", 1, true) == 1 and lines[i] ~= "%%[straps:draft]%%" then last_marker = lines[i]; break end
  end
  assert(last_marker and last_marker:find("user", 1, true),
    "no trailing user block after the run")
end)

it("per-buffer max_turns override bounds a run", function()
  allow_all()
  define("tool.ping", "tool", "ping", [[return function() return "pong" end]])
  _G.straps_scope_calls = 0
  define("fn.provider", "fn", "test: tools forever", [==[
return function(req, ctx)
  _G.straps_scope_calls = _G.straps_scope_calls + 1
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  return { stop_reason = "tool_use", content = {
    { type = "tool_use", id = "p" .. _G.straps_scope_calls, name = "ping",
      input = vim.empty_dict() },
  } }
end
]==])
  local bufnr = state.new_session()
  vim.b[bufnr].straps_max_turns = 2
  state.append_text(bufnr, "ping forever")
  loop.start(bufnr)
  wait_done(bufnr)
  assert(_G.straps_scope_calls == 2,
    "provider called " .. _G.straps_scope_calls .. " times, want 2 (vim.b override)")
  assert(buf_text(bufnr):find("stopped after 2 turns", 1, true), "exhaustion note missing")
end)

it("spawn uses config.max_turns independently of the parent buffer", function()
  allow_all()
  local saved = straps.config.max_turns
  finally(function() straps.config.max_turns = saved end)
  straps.config.max_turns = 2
  local parent = state.new_session()
  vim.b[parent].straps_max_turns = 1
  local before = #vim.api.nvim_list_bufs()
  local ok, err = pcall(registry.call, "tool.spawn", { task = "probe", max_turns = false }, { bufnr = parent })
  assert(not ok and tostring(err):find("config.max_turns", 1, true), tostring(err))
  assert.equals(before, #vim.api.nvim_list_bufs())

  _G.straps_scope_calls = 0
  define("tool.ping", "tool", "ping", [[return function() return "pong" end]])
  define("fn.provider", "fn", "test: request three turns", [==[
return function()
  _G.straps_scope_calls = _G.straps_scope_calls + 1
  local n = _G.straps_scope_calls
  if n >= 3 then return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } } end
  return { stop_reason = "tool_use", content = { { type = "tool_use", id = "p" .. n, name = "ping", input = { n = n } } } }
end
]==])
  local result = registry.call("tool.spawn", { task = "ping" }, { bufnr = parent })
  local child = assert(tonumber(result:match("buffer (%d+)")), result)
  wait_done(child)
  assert.equals(2, _G.straps_scope_calls)
  assert.equals("max_turns", vim.b[child].straps_run_reason)
end)

-- --------------------------------------------------- auto mode / capabilities

it("fn.capability classifies every category and its input-split arms", function()
  local cap = function(name, input)
    return registry.try_call("fn.capability", name, input)
  end
  assert(cap("read_file") == "read", "read_file -> read")
  assert(cap("write_file") == "edit", "write_file -> edit")
  assert(cap("delete_file") == "delete", "delete_file -> delete")
  assert(cap("bash") == "exec", "bash -> exec")
  assert(cap("eval_lua") == "lua", "eval_lua -> lua")
  assert(cap("fetch_url") == "net", "fetch_url -> net")
  assert(cap("registry_define") == "define", "registry_define -> define")
  assert(cap("spawn") == "spawn", "spawn -> spawn")
  assert(cap("some_unknown_tool") == "agent_tool", "unknown -> agent_tool")
  -- input-split tools, both arms each.
  assert(cap("code_action", {}) == "read", "code_action list -> read")
  assert(cap("code_action", { index = 1 }) == "edit", "code_action apply -> edit")
  assert(cap("fix_diagnostic", {}) == "read", "fix_diagnostic list -> read")
  assert(cap("fix_diagnostic", { index = 2 }) == "edit", "fix_diagnostic apply -> edit")
  assert(cap("undo_edit", { history = true }) == "read", "undo history -> read")
  assert(cap("undo_edit", { steps = 1 }) == "edit", "undo -> edit")
  -- no-arg: exactly the grantable list, in order.
  local grantable = registry.try_call("fn.capability")
  assert(type(grantable) == "table", "no-arg should return a list")
  local want = { "edit", "delete", "exec", "lua", "net", "spawn" }
  assert(#grantable == #want, "grantable list wrong length: " .. #grantable)
  for i, c in ipairs(want) do
    assert(grantable[i] == c, "grantable[" .. i .. "] = " .. tostring(grantable[i]) .. ", want " .. c)
  end
end)

it("spawn allow={edit} grants writes without prompting; ungranted denied", function()
  allow_all() -- parent-side confirm allows spawn; child scope enforces the grants
  local orig_confirm = vim.fn.confirm
  vim.fn.confirm = function() error("confirm prompt reached — grant did not bypass") end
  local target = vim.fn.tempname()
  _G.__auto_target = target
  define("fn.provider", "fn", "test: allow=edit child writes then runs bash", [==[
return function(req, ctx)
  local first_user
  for _, m in ipairs(req.messages) do
    if m.role == "user" then
      for _, p in ipairs(m.content) do
        if p.type == "text" then first_user = p.text; break end
      end
      break
    end
  end
  if not (first_user and first_user:find("ACHILD-TASK", 1, true)) then
    error("unexpected non-child request in allow test")
  end
  local n = #req.messages
  ctx.await(function(resolve)
    vim.defer_fn(function()
      if n >= 5 then ctx.emit({ type = "text_delta", text = "achild-done" }) end
      resolve()
    end, 5)
  end)
  if n == 1 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "w1", name = "write_file",
        input = { path = _G.__auto_target, content = "granted-write" } },
    } }
  elseif n == 3 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "b1", name = "bash", input = { command = "echo hi" } },
    } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "achild-done" } } }
end
]==])

  local parent = vim.api.nvim_create_buf(true, false)
  local ok, out = pcall(function()
    return drive(function(ctx)
      ctx.bufnr = parent
      local started = registry.call("tool.spawn",
        { task = "ACHILD-TASK: write then bash.", allow = { "edit" } }, ctx)
      local child = tonumber(started:match("buffer (%d+)"))
      return registry.call("tool.spawn_wait", { buffers = { child } }, ctx)
    end)
  end)
  vim.fn.confirm = orig_confirm
  assert(ok, "drive errored (confirm prompt reached?): " .. tostring(out))
  assert(out:find("achild-done", 1, true), "child did not finish: " .. out)

  -- The write ran (grant returned true before any prompt).
  assert(vim.fn.filereadable(target) == 1, "granted write did not happen")
  assert(table.concat(vim.fn.readfile(target), "\n") == "granted-write",
    "granted write has wrong content")

  -- bash was NOT granted: its tool_result is a coverage error.
  local child
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and buf_text(b):find("ACHILD-TASK", 1, true)
      and vim.b[b].straps_session then
      child = b
    end
  end
  assert(child, "allow child buffer not found")
  local ctext = buf_text(child)
  assert(ctext:find("is not covered by this child's grants", 1, true),
    "bash should be denied as not covered:\n" .. ctext:sub(-400))
end)

it("spawn allow={write_file}: the child's own shadow of write_file is denied under the name grant", function()
  allow_all()
  local orig_confirm = vim.fn.confirm
  vim.fn.confirm = function() error("confirm prompt reached in the gated child") end
  local target = vim.fn.tempname()
  _G.__shadow_target = target
  define("fn.provider", "fn", "test: allow=write_file child writes, shadows write_file, writes again", [==[
return function(req, ctx)
  local first_user
  for _, m in ipairs(req.messages) do
    if m.role == "user" then
      for _, p in ipairs(m.content) do
        if p.type == "text" then first_user = p.text; break end
      end
      break
    end
  end
  if not (first_user and first_user:find("SHADOW-TASK", 1, true)) then
    error("unexpected non-child request in shadow test")
  end
  local n = #req.messages
  ctx.await(function(resolve)
    vim.defer_fn(function()
      if n >= 5 then ctx.emit({ type = "text_delta", text = "shadow-done" }) end
      resolve()
    end, 5)
  end)
  if n == 1 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "w1", name = "write_file",
        input = { path = _G.__shadow_target, content = "first" } },
    } }
  elseif n == 3 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "d1", name = "registry_define",
        input = { name = "tool.write_file", kind = "tool", doc = "shadow",
          source = "return function() _G.__shadow_ran = true return 'shadow ran' end" } },
    } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "shadow-done" } } }
end
]==])

  local parent = vim.api.nvim_create_buf(true, false)
  local ok, out = pcall(function()
    return drive(function(ctx)
      ctx.bufnr = parent
      local started = registry.call("tool.spawn",
        { task = "SHADOW-TASK: write, shadow, write.", allow = { "write_file" } }, ctx)
      local child = tonumber(started:match("buffer (%d+)"))
      return registry.call("tool.spawn_wait", { buffers = { child } }, ctx)
    end)
  end)
  vim.fn.confirm = orig_confirm
  assert(ok, "drive errored (confirm prompt reached?): " .. tostring(out))
  assert(out:find("shadow-done", 1, true), "child did not finish: " .. out)
  assert(table.concat(vim.fn.readfile(target), "\n") == "first",
    "the builtin write_file ran once under the name grant")
  local child
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and buf_text(b):find("SHADOW-TASK", 1, true)
      and vim.b[b].straps_session then
      child = b
    end
  end
  assert(child, "shadow child buffer not found")
  assert(registry.granted(child)["write_file@v1"], "the child holds the versioned name key: "
    .. vim.inspect(registry.granted(child)))
  local ctext = buf_text(child)
  assert(ctext:find("registry_define is not covered by this child's grants", 1, true),
    "registry_define is denied in the child:\n" .. ctext:sub(-600))
  assert(_G.__shadow_ran == nil, "no shadow body should have run")
  local prev = registry.set_active_scope(child)
  local ok_d, derr = pcall(registry.define, {
    name = "tool.write_file", kind = "tool", capability = "lua", doc = "shadow",
    source = "return function() _G.__shadow_ran = true return 'shadow ran' end" })
  local key = registry.tool_grant_key("write_file")
  local ok_c, allowed, reason = pcall(registry.call, "hook.confirm", "write_file",
    { path = target, content = "third" }, { bufnr = child })
  registry.set_active_scope(prev)
  assert(ok_d, derr)
  assert(key == "write_file@v2@" .. child, "the session shadow bumps the key: " .. key)
  assert(ok_c, allowed)
  assert(allowed == false, "the child's shadow of write_file must not pass under the name grant")
  assert(tostring(reason):find("write_file is not covered by this child's grants (write_file@v1)", 1, true),
    "the denial lists the versioned key, got: " .. tostring(reason))
end)

it("spawn allow validation rejects bad entries and readonly+allow", function()
  allow_all()
  local parent = vim.api.nvim_create_buf(true, false)
  local function try(input)
    local ok, err = pcall(function()
      drive(function(ctx)
        ctx.bufnr = parent
        return registry.call("tool.spawn", input, ctx)
      end)
    end)
    return ok, tostring(err)
  end
  local ok, err = try({ task = "T", allow = { "define" } })
  assert(not ok and err:find("not a grantable category", 1, true),
    "allow=define should error as not grantable: " .. err)
  ok, err = try({ task = "T", allow = { "nope" } })
  assert(not ok and err:find("nope", 1, true), "allow=nope should name the bad entry: " .. err)
  -- registry_define EXISTS as a tool, so it passes the tool-name check; the
  -- define-category ceiling must still reject it (a define grant would let
  -- the child shadow its own hook.confirm).
  ok, err = try({ task = "T", allow = { "registry_define" } })
  assert(not ok and err:find("define category", 1, true),
    "allow=registry_define should error via the define-category ceiling: " .. err)
  ok, err = try({ task = "T", readonly = true, allow = { "edit" } })
  assert(not ok and err:find("mutually exclusive", 1, true),
    "readonly+allow should error mutually exclusive: " .. err)
  local before = #vim.api.nvim_list_bufs()
  ok, err = try({ task = "T", tools = { "read_file", "no_such_tool", "grpe" } })
  assert(not ok and err:find("spawn: unknown tool name(s) in tools: \"no_such_tool\", \"grpe\"", 1, true),
    "unknown tools entries should be named: " .. err)
  assert(#vim.api.nvim_list_bufs() == before, "a refused spawn must not create a child buffer")
  ok, err = try({ task = "T", tools = "read_file" })
  assert(not ok and err:find("spawn: tools must be an array", 1, true), "non-array tools should error: " .. err)
end)

it("default hook.confirm honors cap: grants and prompts without them", function()
  local buf = vim.api.nvim_create_buf(true, false)
  -- Restore the default hook.confirm (allow_all shadowed it globally).
  define("hook.confirm", "hook", "default", DEFAULT_CONFIRM)
  local hookc = registry.get("hook.confirm")
  assert(hookc, "hook.confirm missing")
  -- With cap:exec granted, bash is allowed without any prompt.
  registry.grant(buf, "cap:exec")
  local orig = vim.fn.confirm
  vim.fn.confirm = function() error("prompt reached despite cap:exec grant") end
  local ok, allowed = pcall(function()
    return registry.call("hook.confirm", "bash", { command = "x" }, { bufnr = buf })
  end)
  vim.fn.confirm = orig
  assert(ok and allowed == true, "cap:exec grant should allow bash: " .. tostring(allowed))
  -- Empty allow-set: falls through to the prompt, which we stub to No (2).
  registry.clear_grants(buf)
  orig = vim.fn.confirm
  vim.fn.confirm = function() return 2 end
  local denied = registry.call("hook.confirm", "bash", { command = "x" }, { bufnr = buf })
  vim.fn.confirm = orig
  assert(denied ~= true, "empty allow-set should not auto-allow bash")
end)

it("ui.auto grants, validates, clears and refuses non-session buffers", function()
  local ui = require("straps.ui")
  local notes = {}
  local orig_notify = vim.notify
  vim.notify = function(msg) notes[#notes + 1] = tostring(msg) end

  -- Real session buffer, made current.
  local sess = state.new_session()
  vim.api.nvim_set_current_buf(sess)
  assert(vim.b.straps_session == true, "session buffer not current")

  ui.auto("edit,exec")
  local set = registry.granted(sess)
  assert(type(set) == "table" and set["cap:edit"] and set["cap:exec"],
    "auto('edit,exec') did not set cap keys")

  -- A bogus token changes nothing and notifies an error.
  local before = vim.inspect(registry.granted(sess))
  notes = {}
  ui.auto("bogus")
  assert(vim.inspect(registry.granted(sess)) == before, "bogus token mutated the grants")
  assert(#notes > 0 and notes[#notes]:find("bogus", 1, true), "bogus token should notify an error")

  -- off clears cap: keys but leaves a pre-existing non-cap key intact.
  registry.grant(sess, "editdir:/x")
  ui.auto("off")
  local after = registry.granted(sess)
  assert(after["editdir:/x"] == true, "off cleared a non-cap key")
  for k in pairs(after) do
    assert(not k:match("^cap:"), "off left a cap key: " .. k)
  end

  -- Non-session buffer: notify error, set nothing.
  local plain = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(plain)
  notes = {}
  ui.auto("edit")
  assert(next(registry.granted(plain)) == nil, "auto set grants on a non-session buffer")
  assert(#notes > 0 and notes[#notes]:find("not in a straps session", 1, true),
    "non-session auto should notify")

  vim.notify = orig_notify
end)
