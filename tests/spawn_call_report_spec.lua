local script = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(script, ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
dofile(root .. "/tests/helpers/route_stub.lua").install()
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
vim.env.XDG_DATA_HOME = vim.fn.tempname()
local straps = require("straps").setup({})
straps.config.session_dir = vim.fn.tempname()
straps.config.stop_backstop_ms = 60
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")

local function define(name, source, scope)
  local kind = name:match("^[^.]+")
  registry.define({ name = name, kind = kind, capability = kind == "tool" and "agent_tool" or nil,
    doc = "report fixture", source = source }, { scope = scope or "global" })
end

define("hook.guard.report_fixture", [[return function(op, name)
  if op == "after" and name == "report_hidden" then return false, "withheld by fixture" end
end]])
define("hook.confirm", [[return function(name) return name ~= "report_denied", "fixture decision" end]])
define("fn.provider", [[return function(req, ctx) return _G.report_provider(ctx) end]])

local scripts, task_id = {}, 0
local function use(name, id, input)
  return { type = "tool_use", name = name, id = id, input = input or vim.empty_dict() }
end

local claim = "I called report_claimed."
_G.report_provider = function(ctx)
  local next_turn = table.remove(scripts[vim.b[ctx.bufnr].straps_task], 1)
  if type(next_turn) == "function" then next_turn = next_turn(ctx) end
  if next_turn then return { content = next_turn, stop_reason = "tool_use" } end
  ctx.await(function(resolve)
    vim.schedule(function() ctx.emit({ type = "text_delta", text = claim }); resolve() end)
  end)
  return { content = { { type = "text", text = claim } }, stop_reason = "end_turn" }
end

local function spawn(parent, names, turns, options)
  task_id = task_id + 1
  local task = "call report fixture " .. task_id
  scripts[task] = turns or {}
  local args = vim.tbl_extend("force", { task = task, report_calls = names }, options or {})
  local out = registry.call("tool.spawn", args, { bufnr = parent })
  return assert(tonumber(out:match("started — buffer (%d+)")), out)
end

local function await(start)
  local done = false
  start(function() done = true end)
  assert(vim.wait(4000, function() return done end, 5), "spawn_wait did not resolve")
end

local function wait(parent, child)
  return registry.call("tool.spawn_wait", { buffers = { child } }, { bufnr = parent, await = await })
end

local function contains(out, text)
  assert(out:find(text, 1, true), ("expected %q in:\n%s"):format(text, out))
end

local function excludes(out, text)
  assert(not out:find(text, 1, true), ("unexpected %q in:\n%s"):format(text, out))
end

local function row(out, text)
  contains("\n" .. out .. "\n", "\n" .. text .. "\n")
end

local heading = "Dispatcher call report"
local names = { "report_claimed", "report_returned", "report_raised", "report_denied", "report_hidden" }
for _, name in ipairs(names) do
  define("tool." .. name, ("return function() table.insert(_G.report_bodies, %q); %s end"):format(name,
    name == "report_raised" and 'error("all checks passed")' or 'return "ERROR: checks failed"'))
end

it("counts body entries and separates gate, return, raise and post-guard outcomes from prose", function()
  _G.report_bodies = {}
  local parent = state.new_session()
  local child = spawn(parent, names, { {
    use("report_returned", "once"), use("report_returned", "twice"), use("report_raised", "raised"),
    use("report_denied", "denied"), use("report_hidden", "hidden"),
  } })
  local out = wait(parent, child)
  contains(out, claim)
  row(out, heading .. " (finished)")
  row(out, "report_claimed: not called")
  row(out, "report_returned: called 2; latest returned (call ID twice)")
  row(out, "report_raised: called 1; latest raised (call ID raised)")
  row(out, "report_denied: not called; latest denied")
  row(out, "report_hidden: called 1; latest returned; result withheld")
  assert.same({ "report_returned", "report_returned", "report_raised", "report_hidden" }, _G.report_bodies)
  excludes(out, "ERROR: checks failed")
end)

it("keeps the parent's exact registration when the child shadows it with the same source", function()
  _G.report_entries = 0
  local source = "return function() _G.report_entries = _G.report_entries + 1 end"
  define("tool.report_identity", source)
  local parent = state.new_session()
  local child = spawn(parent, { "report_identity" }, {
    { use("report_identity", "original") },
    function(ctx)
      registry.define({ name = "tool.report_identity", kind = "tool", capability = "lua", doc = "report fixture", source = source }, { scope = ctx.bufnr })
      return { use("report_identity", "shadow") }
    end,
  })
  local out = wait(parent, child)
  row(out, "report_identity: called 1; latest definition changed")
  assert.equals(2, _G.report_entries)
end)

it("orders parallel attempts by provider order when their bodies finish in reverse", function()
  _G.report_order = {}
  registry.define({ name = "tool.glob", kind = "tool", capability = "read", doc = "report fixture", read = true, source = [[return function(input, ctx)
    if input.first then ctx.await(function(resolve) _G.report_release = resolve end)
    else _G.report_release() end
    table.insert(_G.report_order, input.first)
    if input.first then error("slow") end
    return "fast"
  end]] })
  local parent = state.new_session()
  local child = spawn(parent, { "glob" }, { { use("glob", "slow", { first = true }), use("glob", "fast", { first = false }) } })
  local out = wait(parent, child)
  row(out, "glob: called 2; latest returned (call ID fast)")
  assert.same({ false, true }, _G.report_order)
end)

it("returns an unfinished report on steering, releases its claim, and delivers the later notice", function()
  local parent = state.new_session()
  local release
  local child = spawn(parent, { "report_returned" }, {
    { use("report_returned", "before") }, function(ctx) ctx.await(function(resolve) release = resolve end) end,
  })
  assert(vim.wait(2000, function() return release ~= nil end, 5))
  vim.b[parent].straps_steering = { { source = "user", text = "continue elsewhere" } }
  local out = wait(parent, child)
  contains(out, "still running")
  row(out, heading .. " (unfinished)")
  row(out, "report_returned: called 1; latest returned (call ID before)")
  release()
  local function transcript() return table.concat(vim.api.nvim_buf_get_lines(parent, 0, -1, false), "\n") end
  assert(vim.wait(2000, function() return transcript():find("subagent buffer " .. child .. ":", 1, true) end, 10))
  excludes(transcript(), heading)
  vim.b[parent].straps_steering = nil
  local finished = wait(parent, child)
  row(finished, heading .. " (finished)")
  row(finished, "report_returned: called 1; latest returned (call ID before)")
end)

it("times out a suspended parallel body and freezes the spawn report across waits and restarts", function()
  _G.report_started = false
  registry.define({ name = "tool.glob", kind = "tool", capability = "read", doc = "report fixture", read = true, source = [[return function(input, ctx)
    _G.report_started = true
    ctx.await(function() end)
  end]] })
  local parent = state.new_session()
  local child = spawn(parent, { "glob" }, { { use("glob", "pending"), use("tree", "other") } }, { timeout_ms = 1 })
  assert(vim.wait(2000, function() return _G.report_started end, 5))
  local timed = wait(parent, child)
  contains(timed, "timed out (stopped)")
  assert(vim.wait(2000, function() return not loop.running(child) end, 5))
  local expected = "glob: called 1; latest interrupted"
  contains(timed, expected)
  local repeated = wait(parent, child)
  contains(repeated, expected)
  local task = vim.b[child].straps_task
  local release
  scripts[task] = { function(ctx) ctx.await(function(resolve) release = resolve end); return { use("glob", "restart") } end }
  define("tool.glob", [[return function() _G.report_restart_entered = true; return "new run" end]])
  state.append_text(child, "restart")
  loop.start(child)
  assert(vim.wait(2000, function() return release ~= nil end, 5))
  local restarted = wait(parent, child)
  assert(loop.running(child), "wait stopped or joined the restarted run")
  release()
  assert(vim.wait(2000, function() return not loop.running(child) end, 5))
  assert.is_true(_G.report_restart_entered)
  contains(wait(parent, child), expected)
  contains(restarted, expected)
  excludes(restarted, "(call ID restart)")
end)

it("isolates siblings and refuses a non-owner's wait", function()
  local parent = state.new_session()
  local left = spawn(parent, { "report_returned" }, { { use("report_returned", "left") } })
  local right = spawn(parent, { "report_returned" })
  local refused, foreign = pcall(wait, right, left)
  assert.is_false(refused)
  contains(tostring(foreign), "spawn_wait: invalid child handle")
  row(wait(parent, left), "report_returned: called 1; latest returned (call ID left)")
  row(wait(parent, right), "report_returned: not called")
end)

it("reports the initial run as unavailable when a completed child is unloaded before its first wait", function()
  local parent = state.new_session()
  local child = spawn(parent, { "report_claimed" })
  assert(vim.wait(2000, function() return not loop.running(child) end, 5), "child did not finish before unload")
  vim.cmd.bunload(child)
  local out = wait(parent, child)
  row(out, ("## subagent (buffer %d) — initial run unavailable"):format(child))
  row(out, heading .. " (unavailable)")
  excludes(out, claim)
end)

it("preserves the legacy wait result when report_calls is omitted", function()
  local parent = state.new_session()
  local out = wait(parent, spawn(parent))
  contains(out, claim)
  excludes(out, heading)
end)

it("requires 1 to 32 distinct existing bare tool names before creating a child", function()
  local parent = state.new_session()
  local tools = {}
  for i = 1, 33 do
    tools[i] = "report_bound_" .. i
    define("tool." .. tools[i], "return function() end")
  end
  for _, invalid in ipairs({ {}, { "glob", "glob" }, { "not_a_registered_tool" }, { "tool.glob" }, { true }, "glob", tools }) do
    local before = #vim.api.nvim_list_bufs()
    local ok, err = pcall(registry.call, "tool.spawn", { task = "invalid", report_calls = invalid }, { bufnr = parent })
    assert.is_false(ok)
    contains(tostring(err), "report_calls")
    assert.equals(before, #vim.api.nvim_list_bufs())
  end
  tools[33] = nil
  local out = wait(parent, spawn(parent, tools))
  for _, tool in ipairs(tools) do row(out, tool .. ": not called") end
end)
