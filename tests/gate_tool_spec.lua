local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local registry

local function define(name, source)
  return registry.define({ name = "tool." .. name, kind = "tool", capability = "agent_tool", input_schema = { nested = { value = 1 } },
    source = source or "return function(input) return input.value end" })
end

before_each(function()
  package.loaded["straps.registry"] = nil
  registry = require("straps.registry")
  define("sample")
end)

it("copies public metadata and never reuses a definition identity", function()
  local old = registry.get("tool.sample")
  old.input_schema.nested.value = 9
  assert.equals(1, registry.get("tool.sample").input_schema.nested.value)
  registry.remove("tool.sample")
  assert.is_true(define("sample").identity > old.identity)
end)

it("freezes the input at the gate and runs an allowed call once", function()
  local input = { value = 7 }
  local allowed, _, run = registry.gate_tool("sample", input)
  assert.is_true(allowed)
  input.value = 9
  local ok, result = run()
  assert.is_true(ok)
  assert.equals(7, result)
  assert.has_error(function() run() end, "straps.registry: gate result already used")
end)

it("rejects inputs that are not acyclic data", function()
  local cyclic = {}
  cyclic.self = cyclic
  for name, case in pairs({ ["function"] = { { value = function() end }, "data-only" }, metatable = { setmetatable({}, {}), "data-only" },
    nan = { { value = 0 / 0 }, "data-only" }, cycle = { cyclic, "acyclic" } }) do
    local allowed, reason = registry.gate_tool("sample", case[1])
    assert.is_false(allowed, name)
    assert.matches(case[2], reason, 1, true)
  end
end)

it("accepts Neovim's empty JSON object", function()
  local allowed, _, run = registry.gate_tool("sample", vim.empty_dict())
  assert.is_true(allowed)
  assert.is_true(run())
end)

it("keeps a guard's input mutation out of the call and refuses a confirmation that mutates its input", function()
  registry.define({ name = "hook.guard.mutate", kind = "hook", source = [[return function(op, name, input)
    if op == "before" then input.value = 8 end
  end]] })
  local guarded, guard_reason = registry.gate_tool("sample", { value = 7 })
  assert.is_false(guarded)
  assert.matches("mutat", guard_reason, 1, true)
  registry.remove("hook.guard.mutate")
  local allowed, reason = registry.gate_tool("sample", { value = 7 }, nil, { confirm = function(_, input)
    input.value = 8
    return true
  end })
  assert.is_false(allowed)
  assert.equals("confirmation mutated tool input", reason)
end)

it("refuses to run a call whose context or directory changed after the gate", function()
  local ctx = { bufnr = 1 }
  local _, _, run = registry.gate_tool("sample", { value = 7 }, ctx)
  ctx.cancelled = function() return false end
  assert.same({ false, "execution context changed" }, { run(ctx) })
  ctx.cancelled = nil
  local _, _, moved = registry.gate_tool("sample", { value = 7 }, ctx)
  local cwd = vim.fn.getcwd()
  vim.cmd.cd(vim.fn.fnamemodify(cwd, ":h"))
  local result = { moved(ctx) }
  vim.cmd.cd(cwd)
  assert.same({ false, "execution directory changed" }, result)
end)

it("denies a gated child when fn.capability yields", function()
  registry.define({ name = "fn.capability", kind = "fn", source = 'return function() return coroutine.yield("read") end' })
  registry.ensure_scope(1)
  registry.grant(1, "spawn:gated")
  assert.same({ false, "execution validation must not yield" }, { registry.gate_tool("sample", { value = 7 }, { bufnr = 1 }) })
end)

it("closes trusted setup while a tool body runs and after a session scope exists", function()
  define("probe", 'return function() return tostring(require("straps.registry").trusted_setup_allowed()) end')
  assert.is_true(registry.trusted_setup_allowed())
  assert.equals("false", registry.call("tool.probe", {}))
  assert.is_true(registry.trusted_setup_allowed())
  registry.ensure_scope(1)
  assert.is_false(registry.trusted_setup_allowed())
end)
