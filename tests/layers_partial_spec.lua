-- tests/layers_partial_spec.lua — config-gated layer registration: partial
-- table keeps the other layer's default ON.
--   busted tests/layers_partial_spec.lua
-- setup{ layers = { editor = false } } ONCE: tbl_deep_extend("force") merges
-- nested tables key-by-key, so leaving layers.openai unset in the user's
-- table must not turn it off.

local script = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(script, ":p"), ":h:h")
vim.opt.runtimepath:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local straps = require("straps").setup({ layers = { editor = false } })
straps.config.session_dir = vim.fn.tempname()

local registry = require("straps.registry")


it("partial layers table: editor off, editor tools absent", function()
  assert(registry.get("tool.definition") == nil, "tool.definition should be absent")
  assert(registry.get("tool.diagnostics") == nil, "tool.diagnostics should be absent")
end)

it("partial layers table: openai left unset stays ON (default true)", function()
  assert(registry.get("fn.provider_openai"), "fn.provider_openai should still be present")
  assert(registry.get("fn.openai_api_key"), "fn.openai_api_key should still be present")
  assert(registry.get("fn.openai_oauth_login"), "fn.openai_oauth_login should still be present")
  assert(registry.get("fn.openai_oauth_refresh"), "fn.openai_oauth_refresh should still be present")
end)

it("partial layers table: editor off, fanout absent from the tools and the prompt", function()
  assert(registry.get("tool.fanout") == nil, "tool.fanout should be absent")
  for _, t in ipairs(registry.call("fn.build_tools")) do
    assert(t.name ~= "fanout", "fn.build_tools should not offer fanout")
  end
  local prompt = registry.call("fn.system_prompt_core")
  assert(prompt:find("\n# Subagents\n", 1, true), "the # Subagents section should remain")
  assert(not prompt:find("fanout", 1, true), "the prompt should not mention fanout")
end)

it("partial layers table: editor off, show_terminal and spawn show=true still open a window", function()
  local loop = require("straps.loop")
  local start = loop.start
  loop.start = function() end
  local session = require("straps.state").new_session()
  local terminal = vim.api.nvim_create_buf(false, false)
  vim.api.nvim_buf_call(terminal, function() vim.fn.jobstart({ "true" }, { term = true }) end)
  vim.b[terminal].straps_terminal = { session = session, command = "true" }
  local ok, err = pcall(function()
    registry.call("tool.show_terminal", { buffer = terminal }, { bufnr = session })
    assert.are.equal(1, #vim.fn.win_findbuf(terminal))
    local before = #vim.api.nvim_list_wins()
    registry.call("tool.spawn", { task = "look", show = true }, { bufnr = session })
    assert.are.equal(before + 1, #vim.api.nvim_list_wins())
  end)
  loop.start = start
  vim.cmd("only")
  assert(ok, err)
end)
