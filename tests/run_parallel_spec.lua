local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
dofile(root .. "/tests/helpers/route_stub.lua").install()
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
vim.env.XDG_DATA_HOME = vim.fn.tempname()
local straps = require("straps").setup({})
straps.config.session_dir = vim.fn.tempname()
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")

local function define(name, source)
  registry.define({ name = name, kind = name:match("^[^.]+"), doc = "run_parallel fixture", source = source }, { scope = "global" })
end
define("hook.confirm", "return function() return true end")
define("fn.provider", "return function(req, ctx) return _G.rp_provider(ctx) end")
registry.define({ name = "tool.rp_probe", kind = "tool", capability = "read", doc = "run_parallel fixture",
  source = "return function(input, ctx) return _G.rp_tool(input, ctx) end" }, { scope = "global" })

local turns
_G.rp_provider = function(ctx)
  local turn = table.remove(turns, 1)
  if turn then return { content = turn, stop_reason = "tool_use" } end
  ctx.await(function(resolve) vim.schedule(function() ctx.emit({ type = "text_delta", text = "done" }); resolve() end) end)
  return { content = { { type = "text", text = "done" } }, stop_reason = "end_turn" }
end

local function run(tool)
  _G.rp_tool = tool
  turns = { { { type = "tool_use", id = "probe", name = "rp_probe", input = vim.empty_dict() } } }
  local parent = state.new_session()
  state.append_text(parent, "probe")
  loop.start(parent)
  return parent
end

local function wait_done(parent)
  assert(vim.wait(5000, function() return not loop.running(parent) end, 10), "run did not finish")
end

local function sleep(c, ms)
  c.await(function(resolve) vim.defer_fn(resolve, ms) end)
end

it("runs bodies that await independently and returns results in body order", function()
  local order, results = {}, nil
  local parent = run(function(_, ctx)
    results = ctx.run_parallel({
      function(c) sleep(c, 200); order[#order + 1] = "slow"; return "a" end,
      function(c) sleep(c, 20); order[#order + 1] = "fast"; return "b" end,
    })
    return "ok"
  end)
  wait_done(parent)
  assert.same({ "fast", "slow" }, order)
  assert.same({ { ok = true, value = "a" }, { ok = true, value = "b" } }, results)
end)

it("records a body's error and keeps the other bodies running", function()
  local results, reached
  local parent = run(function(_, ctx)
    results = ctx.run_parallel({
      function(c) sleep(c, 20); error("body failed", 0) end,
      function(c) sleep(c, 100); reached = true; return "kept" end,
      function() error("failed at once", 0) end,
    })
    return "ok"
  end)
  wait_done(parent)
  assert.is_true(reached)
  assert.is_false(results[1].ok)
  assert.truthy(tostring(results[1].value):find("body failed", 1, true))
  assert.same({ ok = true, value = "kept" }, results[2])
  assert.is_false(results[3].ok)
  assert.truthy(tostring(results[3].value):find("failed at once", 1, true))
end)

it("skips the caller's await when every body finishes synchronously", function()
  local awaits, results = 0, nil
  local parent = run(function(_, ctx)
    local await = ctx.await
    ctx.await = function(...) awaits = awaits + 1; return await(...) end
    results = ctx.run_parallel({ function() return 1 end, function() return 2 end })
    ctx.await = await
    return "ok"
  end)
  wait_done(parent)
  assert.equals(0, awaits)
  assert.same({ { ok = true, value = 1 }, { ok = true, value = 2 } }, results)
end)

it("resolves the caller on cancel and marks unfinished bodies cancelled", function()
  local results, waiting = nil, false
  local parent = run(function(_, ctx)
    results = ctx.run_parallel({
      function() return "quick" end,
      function(c) waiting = true; c.await(function() end) end,
    })
    return "ok"
  end)
  assert(vim.wait(2000, function() return waiting end, 10))
  straps.config.stop_backstop_ms = 60000
  loop.stop(parent)
  local done = vim.wait(1000, function() return not loop.running(parent) end, 10)
  straps.config.stop_backstop_ms = nil
  assert.is_true(done, "run_parallel waited for the stop backstop")
  assert.same({ { ok = true, value = "quick" }, { ok = false, value = "run cancelled" } }, results)
end)

it("lets a body run bodies of its own only when nested is set", function()
  local plain, nested
  wait_done(run(function(_, ctx)
    plain = ctx.run_parallel({ function(c) return type(c.run_parallel) end })
    nested = ctx.run_parallel({
      function(c)
        local inner = c.run_parallel({
          function(i) sleep(i, 20); return "a" end,
          function(i) sleep(i, 5); return type(i.run_parallel) end,
        })
        return inner[1].value .. inner[2].value
      end,
      function() return "b" end,
    }, { nested = true })
    return "ok"
  end))
  assert.equals("nil", plain[1].value)
  assert.same({ "anil", "b" }, { nested[1].value, nested[2].value })
end)

it("starts no body on a cancelled run", function()
  local started, results = 0, nil
  local parent = run(function(_, ctx)
    loop.stop(ctx.bufnr)
    results = ctx.run_parallel({ function() started = started + 1 end, function() started = started + 1 end })
    return "ok"
  end)
  wait_done(parent)
  assert.equals(0, started)
  assert.same({ { ok = false, value = "run cancelled" }, { ok = false, value = "run cancelled" } }, results)
end)

it("gives each body a context that shares the run's cancel functions", function()
  local seen
  local parent = run(function(_, ctx)
    ctx.run_parallel({ function(c)
      seen = { cancelled = c.cancelled == ctx.cancelled, on_cancel = c.on_cancel == ctx.on_cancel, bufnr = c.bufnr == ctx.bufnr }
    end })
    return "ok"
  end)
  wait_done(parent)
  assert.same({ cancelled = true, on_cancel = true, bufnr = true }, seen)
end)

it("gates a nested tool call from a body and refuses a body context with its own cancelled function", function()
  registry.define({ name = "tool.rp_nested", kind = "tool", capability = "read", doc = "run_parallel fixture",
    source = "return function() return 'nested result' end" }, { scope = "global" })
  local results
  local parent = run(function(_, ctx)
    results = ctx.run_parallel({
      function(c)
        sleep(c, 10)
        local allowed, reason, execute = registry.gate_tool("rp_nested", {}, c)
        assert(allowed, reason)
        return select(2, execute(c))
      end,
      function(c)
        return select(2, registry.gate_tool("rp_nested", {}, setmetatable({ cancelled = function() return false end }, { __index = c })))
      end,
    })
    return "ok"
  end)
  wait_done(parent)
  assert.same({ { ok = true, value = "nested result" }, { ok = true, value = "execution context changed" } }, results)
end)
