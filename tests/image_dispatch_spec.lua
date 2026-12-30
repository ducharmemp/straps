local root = vim.fn.getcwd()
vim.opt.runtimepath:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
local images = require("straps.layers.images")
require("straps.provider").register()
require("straps.tools").register()
require("straps").config.session_dir = vim.fn.tempname()
require("straps").config.stop_backstop_ms = 20

local events, mode, calls, buf
local function log(text) events[#events + 1] = text end
local function transcript() return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end
local function producer()
  log("produce")
  if mode == "fail" then error("secret") end
  return { bytes = "secret", filename = "screen.png" }
end
images.register_producer("screen", producer)
images.register_producer("copy", producer)
package.loaded["straps.attachments"] = {
  prepare = function() end,
  stage = function(ctx, id, source)
    log(id .. ":" .. (source.path or source.filename))
    local function commit() log(transcript():find("receipt", 1, true) and "committed" or "too early") end
    return "receipt", commit, function() log("discarded") end
  end,
  release = function(session, id, agent)
    if session == buf and agent then log("release:" .. id) end
    return "released"
  end,
}

_G.dispatch_provider = function()
  if not calls then return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } } end
  local blocks = calls
  calls = nil
  return { stop_reason = "tool_use", content = blocks }
end
_G.dispatch_guard = function(op, name, _, text)
  if op == "before" and mode == "before" then return false end
  if op ~= "after" then return end
  log("guard:" .. text)
  if mode == "guard" then return false end
end
_G.dispatch_after = function(name, input, text, ok, ctx)
  log("hook:" .. text)
  if mode == "replace" then return "replacement" end
  if mode == "mutate" then input.path = "other.png" end
  if mode == "stop" then ctx.await(function() vim.schedule(function() loop.stop(buf) end) end) end
  if mode == "crash" then return setmetatable({}, { __tostring = function() error("post failed") end }) end
end
registry.define({ name = "fn.provider", kind = "fn", source = "return _G.dispatch_provider" })
registry.define({ name = "hook.guard.images", kind = "hook", source = "return _G.dispatch_guard" })
registry.define({ name = "hook.after_tool.images", kind = "hook", source = "return _G.dispatch_after" })

local function run(scenario, names)
  events, mode, calls = {}, scenario, {}
  buf = state.new_session()
  state.append_text(buf, "inspect")
  if mode == "child" or mode == "allowed" then registry.grant(buf, "spawn:gated") end
  for i, name in ipairs(names) do
    if mode ~= "child" and name ~= "view_image" then registry.grant(buf, registry.tool_grant_key(name)) end
    if mode == "allowed" then registry.grant(buf, registry.tool_grant_key(name)) end
    local input = name == "view_image" and { path = "local.png" } or name == "release_image" and { id = "one" } or vim.empty_dict()
    calls[i] = { type = "tool_use", name = name, id = "t" .. i, input = input }
  end
  loop.start(buf)
  if not vim.wait(3000, function() return not loop.running(buf) end, 5) then error("run timed out") end
  return table.concat(events, " ")
end

it("commits after append before the next tool runs", function()
  assert.equals("t1:local.png hook:receipt guard:receipt committed release:one hook:released guard:released", run("ok", { "view_image", "release_image" }))
end)

it("keeps producer bytes out of hooks and guards", function()
  assert.equals("produce t1:screen.png hook:receipt guard:receipt committed", run("ok", { "screen" }))
end)

it("hides producer errors", function()
  assert.equals("produce hook:screen: image producer failed guard:screen: image producer failed", run("fail", { "screen" }))
end)

it("honors a before guard", function()
  assert.equals("", run("before", { "screen" }))
end)

it("discards a withheld receipt", function()
  assert.equals("produce t1:screen.png hook:receipt guard:receipt discarded", run("guard", { "screen" }))
end)

it("discards a replaced receipt", function()
  assert.equals("produce t1:screen.png hook:receipt guard:replacement discarded", run("replace", { "screen" }))
end)

it("discards when a hook changes the path", function()
  assert.equals("t1:local.png hook:receipt guard:receipt discarded", run("mutate", { "view_image" }))
end)

it("discards on stop inside a suspended hook", function()
  assert.matches("hook:receipt discarded", run("stop", { "screen" }))
end)

it("discards on a postprocessing crash", function()
  assert.equals("produce t1:screen.png hook:receipt discarded", run("crash", { "screen" }))
end)

it("denies a readonly child", function()
  assert.equals("", run("child", { "view_image", "screen", "release_image" }))
end)

it("accepts the child's tool grant", function()
  assert.equals("t1:local.png hook:receipt guard:receipt committed", run("allowed", { "view_image" }))
end)

it("rejects late registration", function()
  assert.has_error(function() images.register_producer("late", producer) end, "Register image producers during setup.")
end)

it("rejects a copied definition", function()
  local entry = registry.get("tool.copy")
  registry.define({ kind = "tool", name = entry.name, capability = "agent_tool", source = entry.source })
  assert.matches("hook:Call copy as a direct tool", run("copy", { "copy" }))
end)

for _, name in ipairs({ "view_image", "release_image", "screen" }) do
  for wrapper, input in pairs({ capture = { tool = name }, peek = { tool = name }, tee = { tool = name }, pipe = { to = name, command = "false" } }) do
    it("refuses " .. wrapper .. " with " .. name, function()
      local ok, why = pcall(registry.call, "tool." .. wrapper, input, { bufnr = buf, cancelled = function() return false end })
      assert.matches("cannot be " .. name, not ok and why or "")
    end)
  end
end
