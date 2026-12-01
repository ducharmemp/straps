vim.opt.rtp:prepend(vim.fn.getcwd())
require("straps").setup({})
local registry = require("straps.registry")
local store = require("straps.session_tool_store")
local tools = require("straps.session_tools")
local root, path, buf, ctx, previous, old_state

local checks = 0
local function check(value)
  checks = checks + 1
  if tonumber(vim.env.POLICY_BREAK) == checks then value = not value end
  assert(value, "check " .. checks)
end
local function spec(name, result)
  return { name = "tool." .. name, kind = "tool", source = string.format("return function() return %q end", result) }
end

local function restore(specs)
  store.commit(path, nil, specs)
  tools.resumed(buf, path)
  tools.restore(buf, ctx, function(name, input, context) return registry.call("hook.confirm", name, input, context) end)
end

before_each(function()
  old_state = vim.env.XDG_STATE_HOME
  root = vim.fn.tempname()
  vim.fn.mkdir(root, "p")
  vim.env.XDG_STATE_HOME = root .. "/state"
  path = root .. "/policy.straps"
  vim.fn.writefile({}, path)
  buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  vim.b[buf].straps_session = true
  registry.ensure_scope(buf)
  previous = registry.set_active_scope(buf)
  ctx = { bufnr = buf }
end)

after_each(function()
  registry.set_active_scope(previous)
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.env.XDG_STATE_HOME = old_state
  vim.fn.delete(root, "rf")
end)

it("restores the ordinary tool before the approved registry_define shadow", function()
  local ordinary, shadow = spec("policy_ordinary", "ordinary"), spec("registry_define", "shadow")
  registry.define({ name = "hook.confirm", kind = "hook", source = [[return function(name, input)
    return name == "registry_define" and (input.name ~= "tool.registry_define" or
      require("straps.registry").get("tool.policy_ordinary") ~= nil)
  end]] })
  restore({ shadow, ordinary })
  check(registry.call(ordinary.name, {}, ctx) == "ordinary")
  check(registry.call(shadow.name, {}, ctx) == "shadow")
end)

it("honors a custom confirm veto and retains the skipped definition across unrelated writes", function()
  local denied = spec("policy_denied", "denied")
  registry.define({ name = "hook.confirm", kind = "hook", source = [[return function(name, input)
    return input.name ~= "tool.policy_denied", "policy veto"
  end]] })
  restore({ denied })
  check(registry.get(denied.name) == nil)
  for _, name in ipairs({ "policy_first", "policy_second" }) do
    local added = spec(name, name)
    local allowed, reason, run = registry.gate_tool("registry_define", added, ctx, { confirm = function(...) return registry.call("hook.confirm", ...) end })
    check(allowed)
    local ok, result = run(ctx)
    check(ok)
    local persisted = {}
    for _, saved in ipairs(store.read(path).tools) do persisted[saved.name] = saved end
    check(added.source == persisted[added.name].source)
    check(vim.deep_equal(denied, persisted[denied.name]))
  end
end)
