vim.opt.rtp:prepend(vim.fn.getcwd())
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
require("straps.provider").register()
require("straps.tools").register()
local cfg = require("straps").config
cfg.session_dir = vim.fn.tempname()
cfg.stop_backstop_ms = 20
teardown(function() vim.fn.delete(cfg.session_dir, "rf") end)

local receipt = "[straps image " .. string.rep("a", 32) .. ": frame.png]"
local requests, discarded, mode
require("straps.attachments").stage = function()
  return receipt, function() error("unexpected commit") end, function() discarded = true end
end
_G.receipt_provider = function()
  requests = requests + 1
  if requests == 1 then
    local tool = { type = "tool_use", name = "view_image", id = "frame", input = { path = "frame.png" } }
    return { stop_reason = "tool_use", content = { tool } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } }
end
_G.receipt_hook = function(_, input, text, _, ctx)
  if mode == "append" then return text .. "\nannotation" end
  if mode == "change path" then input.path = "other.png" end
  if mode == "stop" then ctx.await(function() vim.schedule(function() loop.stop(ctx.bufnr) end) end) end
end
registry.define({ name = "fn.provider", kind = "fn", source = "return _G.receipt_provider" })
registry.define({ name = "hook.after_tool.receipt", kind = "hook", source = "return _G.receipt_hook" })

for _, scenario in ipairs({ "append", "change path", "stop" }) do
  it("keeps the next request valid after the hook discards an image: " .. scenario, function()
    requests, discarded, mode = 0, false, scenario
    local buf = state.new_session()
    local function send()
      state.append_text(buf, "inspect")
      loop.start(buf)
      if not vim.wait(3000, function() return not loop.running(buf) end, 5) then error("run timed out") end
    end
    send()
    if scenario == "stop" then send() end
    assert.is_true(discarded)
    assert.equals(2, requests)
    local errors = {}
    for _, block in ipairs(state.list_blocks(buf)) do
      if block.kind == "tool_result" and block.attrs.is_error then errors[#errors + 1] = block.attrs.id end
    end
    assert.same({ "frame" }, errors)
  end)
end
