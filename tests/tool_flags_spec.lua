vim.opt.rtp:prepend(vim.fn.getcwd())
require("straps").setup({})
local registry = require("straps.registry")
local source = "return function() end"
local name = "tool.flags_sample"

it("preserves scheduling flags across define, inspect and executable render", function()
  for _, flags in ipairs({ { read = false, write = true }, { read = true, write = false }, { read = true, write = true }, {} }) do
    registry.call("tool.registry_define", vim.tbl_extend("force", { name = name, kind = "tool", source = source }, flags))
    local rendered = registry.call("tool.registry_get", { name = name })
    registry.remove(name)
    assert(load(rendered))()
    for _, flag in ipairs({ "read", "write" }) do assert.same(flags[flag], registry.get(name)[flag]) end
  end
end)

it("advertises optional booleans and preserves definition permission categories", function()
  local schema = registry.get("tool.registry_define").input_schema
  for _, flag in ipairs({ "read", "write" }) do
    assert.same("boolean", schema.properties[flag].type)
    assert.is_false(vim.list_contains(schema.required, flag))
  end
  local spec = { name = name, kind = "tool", source = source, read = true, write = false }
  assert.same("lua", registry.call("fn.capability", "registry_define", spec))
end)

it("rejects non-booleans and flags on non-tools before replacing the entry", function()
  for _, flag in ipairs({ "read", "write" }) do
    for _, kind in ipairs({ "tool", "fn", "skill", "hook" }) do
      local spec = { name = kind .. ".flags_invalid", kind = kind, source = source }
      local trusted = vim.tbl_extend("force", spec, { capability = kind == "tool" and "agent_tool" or nil })
      local prior = registry.define(trusted)
      for _, value in ipairs(kind == "tool" and { "false", 1, {} } or { false, true }) do
        spec[flag] = value
        trusted[flag] = value
        local ok, err = pcall(registry.define, trusted)
        assert.is_false(ok)
        assert.matches(flag, err, 1, true)
        assert.same(prior.identity, registry.get(spec.name).identity)
        assert.same("define", registry.call("fn.capability", "registry_define", spec))
      end
    end
  end
end)
