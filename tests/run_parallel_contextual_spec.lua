local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(here, ":p:h:h")
vim.opt.runtimepath:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local registry, state, loop, controller, operation
local function define(name, kind, source)
  registry.define({ name = name, kind = kind, capability = kind == "tool" and "agent_tool" or nil, source = source })
end
local function session()
  local buf = state.new_session()
  state.append_text(buf, "local task")
  return buf
end
local function wait_for(fn) assert(vim.wait(3000, fn, 5), "condition timed out") end
local function text(buf) return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end

before_each(function()
  for _, name in ipairs({ "loop", "registry", "state", "contextual", "authorization", "consent" }) do
    package.loaded["straps." .. name] = nil
  end
  registry, state, loop = require("straps.registry"), require("straps.state"), require("straps.loop")
  require("straps").config.session_dir = vim.fn.tempname()
  controller = registry.setup_authorization({
    assess = function() return { decision = "allow" } end,
    execution_stamp = function() return { revision = 1 } end,
    validate_stamp = function() return true end,
  })
  loop.install_contextual({
    begin = function(ctx) return controller.begin_family(ctx) end,
    bind = controller.bind_context,
    finish = function(family) controller.cancel_family(family) end,
    stop = function() end,
    close = function() end,
  })
  loop.install_human_operations(function(a) operation = a end)
  define("hook.confirm", "hook", "return function() return true end")
  define("fn.build_tools", "fn", "return function() return {} end")
  define("tool.sample", "tool", "return function() return 'sample result' end")
end)

it("binds each body to the run's family so a nested gate passes, and a body ctx with its own cancelled fails", function()
  local buf = session()
  controller.install_ceiling(buf, {})
  _G.rpc_results = nil
  define("tool.fan", "tool", [[return function(_, ctx)
    local registry = require("straps.registry")
    local results = ctx.run_parallel({
      function(c)
        c.await(function(resolve) vim.defer_fn(resolve, 10) end)
        local allowed, reason, run = registry.gate_tool("sample", {}, c)
        if not allowed then return "denied: " .. tostring(reason) end
        local ok, result = run(c)
        return ok and result or ("failed: " .. tostring(result))
      end,
      function(c)
        local forged = setmetatable({ cancelled = function() return false end }, { __index = c })
        local allowed, reason = registry.gate_tool("sample", {}, forged)
        return allowed and "allowed" or ("denied: " .. tostring(reason))
      end,
    })
    _G.rpc_results = results
    return "fanned"
  end]])
  local calls = 0
  _G.rpc_provider = function(_, ctx)
    calls = calls + 1
    if calls == 1 then return { stop_reason = "tool_use", content = { { type = "tool_use", name = "fan", id = "fan", input = {} } } } end
    ctx.emit({ type = "text_delta", text = "done" })
    return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } }
  end
  define("fn.provider", "fn", "return function(...) return _G.rpc_provider(...) end")
  loop.start(buf)
  wait_for(function() return not loop.running(buf) end)
  assert.truthy(_G.rpc_results, text(buf))
  assert.same({ ok = true, value = "sample result" }, _G.rpc_results[1])
  assert.truthy(tostring(_G.rpc_results[2].value):find("execution context changed", 1, true), vim.inspect(_G.rpc_results[2]))
end)

it("runs bodies on a human operation context and resolves on the operation's cancel", function()
  local buf = session()
  controller.install_ceiling(buf, {})
  local results, done, waiting = nil, false, false
  assert.is_true(operation(buf, function(ctx)
    results = ctx.run_parallel({
      function(c) c.await(function(resolve) vim.defer_fn(resolve, 10) end); return "awaited" end,
      function(c) waiting = true; c.await(function() end) end,
    })
    done = true
  end))
  wait_for(function() return waiting end)
  loop.stop(buf)
  wait_for(function() return done end)
  assert.same({ ok = false, value = "run cancelled" }, results[2])
end)

it("returns every body's result on a human operation context", function()
  local buf = session()
  controller.install_ceiling(buf, {})
  local results
  assert.is_true(operation(buf, function(ctx)
    results = ctx.run_parallel({
      function(c) c.await(function(resolve) vim.defer_fn(resolve, 30) end); return "slow" end,
      function(c) c.await(function(resolve) vim.defer_fn(resolve, 10) end); return "fast" end,
    })
  end))
  wait_for(function() return results ~= nil end)
  assert.same({ { ok = true, value = "slow" }, { ok = true, value = "fast" } }, results)
end)
