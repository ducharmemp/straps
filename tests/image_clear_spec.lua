vim.opt.rtp:prepend(vim.fn.getcwd())
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
require("straps.provider").register()
require("straps.tools").register()
local cfg = require("straps").config
cfg.session_dir = vim.fn.tempname()
teardown(function() vim.fn.delete(cfg.session_dir, "rf") end)
dofile("plugin/straps.lua")

it("discards a staged image when the user clears images during hook.after_tool", function()
  local receipt = "[straps image " .. string.rep("a", 32) .. ": frame.png]"
  local events, resume, requests = {}, nil, 0
  require("straps.attachments").stage = function()
    local function commit() events[#events + 1] = "commit" end
    local function discard() events[#events + 1] = "discard" end
    return receipt, commit, discard
  end
  _G.clear_provider = function()
    requests = requests + 1
    if requests == 1 then
      local tool = { type = "tool_use", name = "view_image", id = "frame", input = { path = "frame.png" } }
      return { stop_reason = "tool_use", content = { tool } }
    end
    return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } }
  end
  _G.clear_hook = function(_, _, text, _, ctx)
    if text == receipt then ctx.await(function(done) resume = done end) end
  end
  registry.define({ name = "fn.provider", kind = "fn", source = "return _G.clear_provider" })
  registry.define({ name = "hook.after_tool.clear", kind = "hook", source = "return _G.clear_hook" })
  local buf = state.new_session()
  vim.api.nvim_set_current_buf(buf)
  state.append_text(buf, "inspect")
  loop.start(buf)
  if not vim.wait(3000, function() return resume ~= nil end, 5) then error("hook did not pause") end
  vim.cmd("StrapsClearImages")
  assert.same({ "discard" }, events)
  resume()
  if not vim.wait(3000, function() return not loop.running(buf) end, 5) then error("run timed out") end
  assert.same({ "discard" }, events)
  assert.equals(2, requests)
end)
