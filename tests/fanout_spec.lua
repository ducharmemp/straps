
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local dir = vim.fn.tempname()
vim.env.XDG_CONFIG_HOME = dir
vim.env.XDG_DATA_HOME = vim.fn.tempname()
require("straps.delegation").resolve_route = function(buf, provider)
  if not (type(provider) == "string" and provider ~= "") then
    provider = nil
    pcall(function() provider = vim.b[buf].straps_provider end)
  end
  provider = provider or "anthropic"
  local base = "https://" .. provider .. ".invalid"
  return { provider = provider, base = base, endpoint = base .. "/v1", auth = "none", definitions = {},
    transport = { curl = { "/stub/curl", 0, 0, 0, 0, 0 } } }
end
local straps = require("straps").setup({ provider = "anthropic", session_dir = dir })
local config = straps.config
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
local dock = require("straps.dock")
local findings = require("straps.findings")
local original_confirm = dock.confirm
registry.define({ name = "hook.guard.fanout_veto", kind = "hook", doc = "fanout fixture",
  source = [[return function(op, name, input)
    if op == "before" and name == "spawn" and type(input) == "table" and tostring(input.task):find("VETO", 1, true) then
      return false, "vetoed by fixture"
    end
  end]] }, { scope = "global" })
for _, name in ipairs({ "fn.provider", "fn.provider_openai" }) do
  registry.define({ name = name, kind = "fn", doc = "fanout fixture",
    source = "return function(req, ctx) return _G.fanout_provider(req, ctx) end" }, { scope = "global" })
end

local log, parent_turns, parent_seen, prompts, events, notices = {}, {}, {}, {}, {}, {}
local original_notify = vim.notify

local function text_of(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

local function reply(ctx, text)
  ctx.await(function(resolve) vim.schedule(function() ctx.emit({ type = "text_delta", text = text }); resolve() end) end)
  return { content = { { type = "text", text = text } }, stop_reason = "end_turn" }
end

local function worker(ctx)
  local b = ctx.bufnr
  local text = text_of(b)
  local path, line = text:match("Location: (%S+):(%d+)")
  local verb, rest = text:match("Task: (%a+) ([^\n]*)")
  if vim.b[b].fanout_crash then error("worker crashed", 0) end
  local rerun = vim.b[b].fanout_rerun
  if rerun then
    vim.b[b].fanout_rerun = nil
    if rerun == "hang" then ctx.await(function(resolve) ctx.on_cancel(resolve) end) end
    if rerun == "slow" then ctx.await(function(resolve) vim.defer_fn(resolve, 600) end) end
    return reply(ctx, "ran again")
  end
  if not vim.b[b].fanout_turn then
    vim.b[b].fanout_turn = 1
    local old, new, wait = (rest or ""):match("^(%S+) with (%S+) ?w?a?i?t? ?(%d*)")
    log[#log + 1] = { event = "start", old = old or rest, line = tonumber(line), path = path,
      model = vim.b[b].straps_model or vim.b[b].straps_openai_model,
      provider = vim.b[b].straps_provider, effort = vim.b[b].straps_effort }
    if verb == "crash" then error("worker crashed", 0) end
    if verb == "deaf" then
      ctx.await(function() end)
      error("resumed without a result", 0)
    end
    if verb == "slowstop" then
      ctx.await(function(resolve) ctx.on_cancel(function() vim.defer_fn(resolve, 700) end) end)
      log[#log + 1] = { event = "end", old = rest }
      return reply(ctx, "stopped " .. rest)
    end
    if verb == "hang" then
      ctx.await(function(resolve) ctx.on_cancel(resolve) end)
      log[#log + 1] = { event = "end", old = rest }
      return reply(ctx, "stopped " .. rest)
    end
    ctx.await(function(resolve) vim.defer_fn(resolve, tonumber(wait) or 40) end)
    return { content = { { type = "tool_use", id = "e" .. b, name = "edit_file",
      input = { path = path, old_string = old, new_string = (new:gsub("|", "\n")) } } }, stop_reason = "tool_use" }
  end
  local old = (rest or ""):match("^(%S+)")
  log[#log + 1] = { event = "end", old = old }
  return reply(ctx, "replaced " .. old)
end

_G.fanout_provider = function(_, ctx)
  if vim.b[ctx.bufnr].straps_parent then return worker(ctx) end
  local turn = table.remove(parent_turns, 1)
  if turn then return { content = turn, stop_reason = "tool_use" } end
  parent_seen[#parent_seen + 1] = text_of(ctx.bufnr)
  return reply(ctx, "parent done")
end

vim.api.nvim_create_autocmd("User", { pattern = "StrapsFanout", callback = function(ev)
  events[#events + 1] = vim.deepcopy(ev.data)
end })

local function file(lines)
  local p = vim.fn.tempname() .. ".txt"
  vim.fn.writefile(lines, p)
  return p
end

local function find(event, old)
  for i, e in ipairs(log) do
    if e.event == event and e.old == old then return i, e end
  end
  error(("no %s for %s in %s"):format(event, tostring(old), vim.inspect(log)))
end

local function has(event, old)
  for _, e in ipairs(log) do
    if e.event == event and e.old == old then return true end
  end
  return false
end

local function children_of(parent)
  local out = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.b[b].straps_parent == parent then out[#out + 1] = b end
  end
  return out
end

local function session(items, opts)
  opts = opts or {}
  local parent = state.new_session()
  local list = {}
  for _, it in ipairs(items) do
    list[#list + 1] = { filename = it[1], lnum = it[2], text = it[3], bufnr = it.bufnr }
  end
  findings.set_locations(parent, { title = "jobs", items = list })
  if opts.grant ~= false then registry.grant(parent, "cap:spawn") end
  return parent
end

local function start(parent, input)
  parent_turns = { { { type = "tool_use", id = "fan", name = "fanout", input = input } } }
  state.append_text(parent, "fan out the findings")
  loop.start(parent)
end

local function wait_done(parent, ms)
  assert(vim.wait(ms or 10000, function() return not loop.running(parent) end, 10), "parent run did not finish")
end

local function result_text()
  return parent_seen[#parent_seen] or ""
end

local function events_for(index)
  local out = {}
  for _, e in ipairs(events) do
    if e.index == index then out[#out + 1] = e.status end
  end
  return out
end

before_each(function()
  log, parent_seen, prompts, events, notices = {}, {}, {}, {}, {}
  config.max_fanout = nil
  config.stop_backstop_ms = nil
  config.openai_base_url = nil
  dock.confirm = function(ctx, _, spec)
    prompts[#prompts + 1] = spec.name
    if spec.name == "spawn provider disclosure" and ctx and ctx.await then
      return ctx.await(function(resolve) vim.defer_fn(function() resolve(1) end, 100) end)
    end
    return 1
  end
  vim.notify = function(msg, ...)
    notices[#notices + 1] = tostring(msg)
    return original_notify(msg, ...)
  end
end)

after_each(function()
  dock.confirm = original_confirm
  vim.notify = original_notify
end)

it("starts a file's next entry when that file's worker ends, without waiting for other files", function()
  local a = file({ "slow", "x" })
  local b = file({ "bee", "y", "cee" })
  local parent = session({ { a, 1, "replace slow with SLOW wait 1200" }, { b, 1, "replace bee with b1|b2" },
    { b, 3, "replace cee with CEE" } })
  local run_end_hooks = #vim.api.nvim_get_autocmds({ event = "User", pattern = "StrapsRunEnd" })
  start(parent, { model = "cheap-model", instruction = "Edit only the named line." })
  wait_done(parent)
  assert.equals(run_end_hooks, #vim.api.nvim_get_autocmds({ event = "User", pattern = "StrapsRunEnd" }))

  assert.same({ "SLOW", "x" }, vim.fn.readfile(a))
  assert.same({ "b1", "b2", "y", "CEE" }, vim.fn.readfile(b))
  assert.is_true(find("start", "cee") < find("end", "slow"), vim.inspect(log))
  assert.is_true(find("end", "bee") < find("start", "cee"), vim.inspect(log))
  assert.equals(4, select(2, find("start", "cee")).line)
  for _, old in ipairs({ "slow", "bee", "cee" }) do
    assert.equals("cheap-model", select(2, find("start", old)).model)
  end
  local out = result_text()
  assert.truthy(out:find("fanout: 3 entries on cheap-model: 3 finished, 0 timed out, 0 not started, 0 errors, 0 cancelled, 0 skipped", 1, true), out)
  assert.truthy(out:find("finished %(worker buffer %d+%)\nreplaced cee"), out)
end)

it("passes provider and effort to every worker and asks provider disclosure once", function()
  config.openai_base_url = "https://fanout.invalid"
  local a, b, c = file({ "a1" }), file({ "b1" }), file({ "c1" })
  local parent = session({ { a, 1, "replace a1 with A" }, { b, 1, "replace b1 with B" }, { c, 1, "replace c1 with C" } })
  start(parent, { model = "gpt-cheap", provider = "openai", effort = "low" })
  wait_done(parent)
  local disclosures = 0
  for _, name in ipairs(prompts) do
    if name == "spawn provider disclosure" then disclosures = disclosures + 1 end
  end
  config.openai_base_url = nil
  assert.equals(1, disclosures, vim.inspect(prompts))
  for _, old in ipairs({ "a1", "b1", "c1" }) do
    local _, s = find("start", old)
    assert.equals("gpt-cheap", s.model)
    assert.equals("openai", s.provider)
    assert.equals("low", s.effort)
  end
  assert.same({ "A" }, vim.fn.readfile(a))
  assert.same({ "C" }, vim.fn.readfile(c))
end)

it("runs a file's entries in list order, not line order", function()
  local a = file({ "p", "q" })
  local parent = session({ { a, 2, "replace q with Q" }, { a, 1, "replace p with P" } })
  start(parent, { model = "m" })
  wait_done(parent)
  assert.same({ "P", "Q" }, vim.fn.readfile(a))
  assert.is_true(find("end", "q") < find("start", "p"), vim.inspect(log))
end)

it("runs files one at a time with max_fanout = 1 and clamps out-of-range values", function()
  config.max_fanout = 1
  local a, b = file({ "p" }), file({ "q" })
  local parent = session({ { a, 1, "replace p with P wait 200" }, { b, 1, "replace q with Q" } })
  start(parent, { model = "m" })
  wait_done(parent)
  assert.is_true(find("end", "p") < find("start", "q"), vim.inspect(log))
  config.max_fanout = 0
  assert.equals(1, registry.call("fn.fanout_limit"))
  config.max_fanout = 99
  assert.equals(32, registry.call("fn.fanout_limit"))
  config.max_fanout = nil
  assert.equals(10, registry.call("fn.fanout_limit"))
end)

it("runs only the named entries, once each, and refuses bad indices before spawning", function()
  local a = file({ "one", "two", "three" })
  local parent = session({ { a, 1, "replace one with ONE" }, { a, 2, "replace two with TWO" }, { a, 3, "replace three with THREE" } })
  start(parent, { model = "m", entries = { 3, 1, 3 } })
  wait_done(parent)
  assert.same({ "ONE", "two", "THREE" }, vim.fn.readfile(a))
  local starts = 0
  for _, e in ipairs(log) do if e.event == "start" then starts = starts + 1 end end
  assert.equals(2, starts)
  assert.truthy(result_text():find("## 1%..*## 3%."), result_text())

  for _, bad in ipairs({ { 0 }, { 4 }, { -1 }, { 1.5 } }) do
    log, parent_seen = {}, {}
    local p2 = session({ { a, 1, "replace ONE with one" } })
    start(p2, { model = "m", entries = bad })
    wait_done(p2)
    assert.equals(0, #children_of(p2))
    assert.truthy(result_text():find("is not an index into the findings list", 1, true), result_text())
  end
end)

it("reports a worker that overruns timeout_ms as timed out and lists it for a re-run", function()
  local a, b = file({ "fast" }), file({ "z" })
  local parent = session({ { a, 1, "replace fast with FAST" }, { b, 1, "hang forever" } })
  start(parent, { model = "m", timeout_ms = 300 })
  wait_done(parent)
  local out = result_text()
  assert.truthy(out:find("## 2%. [^\n]* hang forever\ntimed out %(stopped%)"), out)
  assert.truthy(out:find("Did not finish: entries = { 2 }", 1, true), out)
  assert.truthy(out:find("1 finished, 1 timed out", 1, true), out)
end)

it("stops running workers when the parent stops, without warning about finished ones", function()
  local a, b = file({ "done" }), file({ "z" })
  local parent = session({ { a, 1, "replace done with DONE" }, { b, 1, "hang forever" } })
  start(parent, { model = "m" })
  assert(vim.wait(5000, function()
    for _, s in ipairs(events_for(1)) do if s == "finished" then return true end end
    return false
  end, 10), "entry 1 did not finish")
  local hung
  for _, c in ipairs(children_of(parent)) do
    if loop.running(c) then hung = c end
  end
  assert.truthy(hung)
  config.stop_backstop_ms = 60000
  loop.stop(parent)
  assert(vim.wait(2000, function() return not loop.running(parent) end, 10), "fanout waited for the stop backstop")
  assert(vim.wait(2000, function() return not loop.running(hung) end, 10), "hung worker still running")
  assert.same({ "started", "cancelled" }, events_for(2))
  for _, n in ipairs(notices) do
    assert.falsy(n:find("no active run", 1, true), n)
  end
end)

it("lets the parent choose the model and gives children no tool to change it", function()
  assert.is_nil(registry.get("tool.escalate"))
  for _, name in ipairs({ "spawn", "fanout" }) do
    local fields = registry.get("tool." .. name).input_schema.properties
    assert.equals("string", fields.model.type, name)
    assert.is_nil(fields.escalate, name)
  end
end)

it("hides fanout at the depth limit and from gated sessions without spawn, and lists it last otherwise", function()
  local names = {}
  for _, t in ipairs(registry.call("fn.build_tools")) do names[#names + 1] = t.name end
  assert.equals("fanout", names[#names])
  assert.truthy(registry.call("fn.system_prompt_core"):find("then call fanout{model=...}", 1, true))

  local buf = state.new_session()
  vim.b[buf].straps_spawn_depth = 1
  local prev = registry.set_active_scope(buf)
  local ok, err = pcall(function()
    for _, t in ipairs(registry.call("fn.build_tools")) do assert.is_not.equals("fanout", t.name) end
  end)
  registry.set_active_scope(prev)
  assert(ok, err)
  local ran, why = pcall(require("straps.pipeline").capture, { tool = "fanout", args = { model = "m" } }, { bufnr = buf })
  assert.is_false(ran)
  assert.truthy(tostring(why):find("no tool named fanout is offered", 1, true), tostring(why))

  local gated = state.new_session()
  registry.grant(gated, "spawn:gated")
  registry.grant(gated, "cap:edit")
  prev = registry.set_active_scope(gated)
  ok, err = pcall(function()
    for _, t in ipairs(registry.call("fn.build_tools")) do assert.is_not.equals("fanout", t.name) end
  end)
  registry.set_active_scope(prev)
  assert(ok, err)
end)

it("returns one error and starts no worker when allow exceeds a gated parent's grants", function()
  local a = file({ "x" })
  local parent = session({ { a, 1, "replace x with X" }, { a, 1, "replace x with Y" } })
  registry.grant(parent, "spawn:gated")
  local run_end_hooks = #vim.api.nvim_get_autocmds({ event = "User", pattern = "StrapsRunEnd" })
  start(parent, { model = "m" })
  wait_done(parent)
  assert.equals(run_end_hooks, #vim.api.nvim_get_autocmds({ event = "User", pattern = "StrapsRunEnd" }))
  assert.equals(0, #children_of(parent))
  assert.truthy(result_text():find("the first worker did not start, so no worker ran", 1, true), result_text())
  assert.truthy(result_text():find("exceeds this session's own grants", 1, true), result_text())
end)

it("errors outside the run context", function()
  local parent = session({ { file({ "x" }), 1, "replace x with X" } })
  local ok, err = pcall(registry.call, "tool.fanout", { model = "m" }, { bufnr = parent, cancelled = function() return false end })
  assert.is_false(ok)
  assert.truthy(tostring(err):find("fanout: needs the run context", 1, true), tostring(err))
  assert.equals(0, #children_of(parent))
end)

it("skips entries whose findings list was replaced mid-run, by buffer or by text", function()
  local a = file({ "one", "two" })
  local parent = session({ { a, 1, "replace one with ONE wait 300" }, { a, 2, "replace two with TWO" },
    { a, 2, "replace two with 2" } })
  start(parent, { model = "m" })
  assert(vim.wait(5000, function() return #events_for(1) > 0 end, 10))
  local other = file({ "o1", "two" })
  findings.set_locations(parent, { title = "outline", items = {
    { filename = other, lnum = 1, text = "replace o1 with O1" },
    { filename = other, lnum = 2, text = "replace two with TWO" },
    { filename = a, lnum = 2, text = "replace two with 3" } } })
  wait_done(parent)
  assert.same({ "ONE", "two" }, vim.fn.readfile(a))
  assert.same({ "o1", "two" }, vim.fn.readfile(other))
  assert.same({ "findings list replaced" }, events_for(2))
  assert.same({ "findings list replaced" }, events_for(3))
  assert.equals(1, #children_of(parent))
  local out = result_text()
  assert.truthy(out:find("1 finished, 0 timed out, 0 not started, 0 errors, 0 cancelled, 2 skipped", 1, true), out)
  assert.falsy(out:find("Did not finish", 1, true), out)
end)

it("skips each kind of unusable entry and runs an entry in an unloaded buffer", function()
  local a = file({ "keep", "ok" })
  local wiped = file({ "gone" })
  local wiped_buf = vim.fn.bufadd(wiped)
  vim.fn.bufload(wiped_buf)
  local noname = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_lines(noname, 0, -1, false, { "n" })
  local other = state.new_session()
  local parent = session({
    { a, 2, "replace ok with OK" },
    { a, 1, "" },
    { a, 0, "replace keep with K" },
    { a, 9, "replace keep with K" },
    { nil, 1, "replace n with N", bufnr = noname },
    { nil, 1, "replace s with S", bufnr = other },
    { wiped, 1, "replace gone with G" },
    { nil, 1, "replace keep with K" },
  })
  vim.api.nvim_buf_delete(wiped_buf, { force = true })
  assert.is_false(vim.api.nvim_buf_is_loaded(vim.fn.bufnr(a)))
  start(parent, { model = "m" })
  wait_done(parent)
  assert.same({ "keep", "OK" }, vim.fn.readfile(a))
  assert.same({ "skipped: empty text" }, events_for(2))
  assert.same({ "skipped: no line" }, events_for(3))
  assert.same({ "skipped: line past the end of the buffer" }, events_for(4))
  assert.same({ "skipped: buffer has no name" }, events_for(5))
  assert.same({ "skipped: straps session buffer" }, events_for(6))
  assert.same({ "skipped: invalid buffer" }, events_for(7))
  assert.same({ "skipped: no buffer" }, events_for(8))
  assert.equals(1, #children_of(parent))
  local out = result_text()
  assert.truthy(out:find("1 finished, 0 timed out, 0 not started, 0 errors, 0 cancelled, 7 skipped", 1, true), out)
  assert.falsy(out:find("Did not finish", 1, true), out)
end)

it("keeps waiting when a message arrives, and the parent reads it after fanout without worker notices", function()
  local a, b = file({ "m1" }), file({ "m2" })
  local parent = session({ { a, 1, "replace m1 with M1 wait 300" }, { b, 1, "replace m2 with M2 wait 300" } })
  start(parent, { model = "m" })
  assert(vim.wait(5000, function() return #events_for(2) > 0 end, 10))
  loop.steer(parent, "a note from the user")
  wait_done(parent)
  assert.same({ "M1" }, vim.fn.readfile(a))
  assert.same({ "M2" }, vim.fn.readfile(b))
  local seen = result_text()
  assert.truthy(seen:find("a note from the user", 1, true), seen)
  assert.truthy(seen:find("fanout: 2 entries on m: 2 finished", 1, true), seen)
  assert.falsy(seen:find("[straps] subagent buffer", 1, true), seen)
end)

it("fires StrapsFanout started and a final status per entry", function()
  local a, b = file({ "e1" }), file({ "e2" })
  local parent = session({ { a, 1, "replace e1 with E1" }, { b, 1, "replace e2 with E2" } })
  start(parent, { model = "m" })
  wait_done(parent)
  assert.same({ "started", "finished" }, events_for(1))
  assert.same({ "started", "finished" }, events_for(2))
  for _, e in ipairs(events) do
    assert.equals(parent, e.bufnr)
    assert.is_number(e.child)
  end
end)

it("asks once per call with the default hook.confirm, not with cap:spawn, and a custom hook sees every spawn", function()
  local a, b = file({ "c1" }), file({ "c2" })
  local parent = session({ { a, 1, "replace c1 with C1" }, { b, 1, "replace c2 with C2" } }, { grant = false })
  start(parent, { model = "m" })
  wait_done(parent)
  assert.same({ "fanout" }, prompts)
  assert.same({ "C1" }, vim.fn.readfile(a))

  prompts = {}
  local p2 = session({ { a, 1, "replace C1 with c1" } })
  start(p2, { model = "m" })
  wait_done(p2)
  assert.same({}, prompts)
  assert.same({ "c1" }, vim.fn.readfile(a))

  local seen = {}
  _G.fanout_confirm_seen = seen
  local p3 = session({ { a, 1, "replace c1 with x1" }, { b, 1, "replace C2 with x2" } }, { grant = false })
  registry.define({ name = "hook.confirm", kind = "hook", doc = "fanout fixture",
    source = "return function(name) table.insert(_G.fanout_confirm_seen, name); return true end" }, { scope = p3 })
  start(p3, { model = "m" })
  wait_done(p3)
  assert.same({ "fanout", "spawn" }, { seen[1], seen[2] })
  local spawns = 0
  for _, name in ipairs(seen) do if name == "spawn" then spawns = spawns + 1 end end
  assert.equals(2, spawns, vim.inspect(seen))
end)

it("reports a spawn that raises as an error for that entry and runs the file's next entry", function()
  local a = file({ "v1", "v2", "v3" })
  local parent = session({ { a, 1, "replace v1 with V1" }, { a, 2, "replace v2 with VETO" }, { a, 3, "replace v3 with V3" } })
  start(parent, { model = "m" })
  wait_done(parent)
  assert.same({ "V1", "v2", "V3" }, vim.fn.readfile(a))
  assert.same({ "error" }, events_for(2))
  assert.truthy(result_text():find("vetoed by fixture", 1, true), result_text())
end)

it("starts no other worker when the parent stops during the first spawn", function()
  local a, b = file({ "s1" }), file({ "s2" })
  local parent = session({ { a, 1, "replace s1 with S1" }, { b, 1, "replace s2 with S2" } }, { grant = false })
  _G.fanout_confirm_waiting, _G.fanout_confirm_spawns = false, 0
  registry.define({ name = "hook.confirm", kind = "hook", doc = "fanout fixture", source = [[return function(name, input, ctx)
    if name ~= "spawn" then return true end
    _G.fanout_confirm_spawns = _G.fanout_confirm_spawns + 1
    _G.fanout_confirm_waiting = true
    return ctx.await(function(resolve) ctx.on_cancel(function() resolve(false, "stopped") end) end)
  end]] }, { scope = parent })
  start(parent, { model = "m" })
  assert(vim.wait(5000, function() return _G.fanout_confirm_waiting end, 10), "confirm never awaited")
  loop.stop(parent)
  wait_done(parent)
  assert.equals(0, #children_of(parent))
  assert.same({ "cancelled" }, events_for(1))
  assert.same({ "cancelled" }, events_for(2))
  assert.equals(1, _G.fanout_confirm_spawns)
end)

it("fires a final event for every entry and errors when the first spawn raises", function()
  local a = file({ "x", "y" })
  local parent = session({ { a, 1, "replace x with X" }, { a, 2, "replace y with Y" } })
  registry.grant(parent, "spawn:gated")
  start(parent, { model = "m" })
  wait_done(parent)
  assert.same({ "error" }, events_for(1))
  assert.same({ "not started" }, events_for(2))
  assert.truthy(result_text():find("the first worker did not start", 1, true), result_text())
end)

it("reads fn.fanout_limit before starting any worker", function()
  local a, b = file({ "x" }), file({ "y" })
  local parent = session({ { a, 1, "replace x with X" }, { b, 1, "replace y with Y" } })
  registry.define({ name = "fn.fanout_limit", kind = "fn", doc = "fanout fixture",
    source = "return function() error('limit failed', 0) end" }, { scope = parent })
  start(parent, { model = "m" })
  wait_done(parent)
  assert.truthy(result_text():find("limit failed", 1, true), result_text())
  assert.equals(0, #children_of(parent))
  assert.same({ "not started" }, events_for(1))
  assert.same({ "not started" }, events_for(2))
  assert.same({ "x" }, vim.fn.readfile(a))
end)

it("reports a worker that ended before the stop as finished and releases every worker's claim", function()
  local a, b = file({ "x" }), file({ "z" })
  local parent = session({ { a, 1, "replace x with X" }, { b, 1, "hang forever" } })
  start(parent, { model = "m" })
  assert(vim.wait(5000, function() return has("end", "x") end, 5))
  local fast
  for _, e in ipairs(events) do if e.index == 1 then fast = e.child end end
  assert.truthy(fast)
  assert(vim.wait(2000, function() return not loop.running(fast) end, 5))
  assert(vim.wait(5000, function() return #events_for(2) > 0 end, 5), "entry 2 did not start")
  loop.stop(parent)
  wait_done(parent)
  assert.same({ "X" }, vim.fn.readfile(a))
  assert.same({ "started", "finished" }, events_for(1))
  assert.same({ "started", "cancelled" }, events_for(2))
  assert.truthy(text_of(parent):find("Did not finish: entries = { 2 }", 1, true), text_of(parent):sub(-800))
  assert.truthy(text_of(parent):find("finished %(worker buffer %d+%)\nreplaced x"), text_of(parent):sub(-800))
  for _, k in ipairs(children_of(parent)) do
    assert.is_nil(vim.b[k].straps_spawn_claimed, "claim left on worker " .. k)
  end
end)

it("reports a worker stopped on its own as cancelled and lists it for a re-run", function()
  local a, b = file({ "x" }), file({ "z" })
  local parent = session({ { a, 1, "replace x with X" }, { b, 1, "hang forever" } })
  start(parent, { model = "m" })
  assert(vim.wait(5000, function() return #events_for(2) > 0 end, 10), "entry 2 did not start")
  local hung
  for _, e in ipairs(events) do if e.index == 2 then hung = e.child end end
  assert(vim.wait(2000, function() return loop.running(hung) end, 10))
  loop.stop(hung)
  wait_done(parent)
  assert.same({ "started", "cancelled" }, events_for(2))
  local out = result_text()
  assert.truthy(out:find("1 finished, 0 timed out, 0 not started, 0 errors, 1 cancelled", 1, true), out)
  assert.truthy(out:find("Did not finish: entries = { 2 }", 1, true), out)
end)

it("starts a file's next entry only after a timed-out worker has ended", function()
  local a = file({ "x", "y" })
  local parent = session({ { a, 1, "slowstop here" }, { a, 2, "replace y with Y" } })
  start(parent, { model = "m", timeout_ms = 200 })
  wait_done(parent)
  assert.same({ "x", "Y" }, vim.fn.readfile(a))
  assert.is_true(find("end", "here") < find("start", "y"), vim.inspect(log))
end)

it("reports a worker whose run ended in an error as ended and lists it for a re-run", function()
  local a, b = file({ "x" }), file({ "z" })
  local parent = session({ { a, 1, "replace x with X" }, { b, 1, "crash now" } })
  start(parent, { model = "m" })
  wait_done(parent)
  assert.same({ "started", "ended: error" }, events_for(2))
  local out = result_text()
  assert.truthy(out:find("1 finished, 0 timed out, 0 not started, 1 errors", 1, true), out)
  assert.truthy(out:find("Did not finish: entries = { 2 }", 1, true), out)
end)

it("reports a worker that ended in an error before the stop by its run ending", function()
  local a, b = file({ "x" }), file({ "z" })
  local parent = session({ { a, 1, "crash now" }, { b, 1, "hang forever" } })
  start(parent, { model = "m" })
  assert(vim.wait(5000, function() return #events_for(1) > 0 and #events_for(2) > 0 end, 5), "workers did not start")
  local crashed
  for _, e in ipairs(events) do if e.index == 1 then crashed = e.child end end
  assert(vim.wait(5000, function() return not loop.running(crashed) end, 5), "crash worker still running")
  loop.stop(parent)
  wait_done(parent)
  assert.same({ "started", "ended: error" }, events_for(1))
  assert.same({ "started", "cancelled" }, events_for(2))
end)


it("keeps a timed-out status when the parent stops while the worker is still shutting down", function()
  local a, b = file({ "x" }), file({ "z" })
  local parent = session({ { a, 1, "slowstop here" }, { b, 1, "hang forever" } })
  start(parent, { model = "m", timeout_ms = 200 })
  assert(vim.wait(5000, function() return #events_for(1) > 0 and #events_for(2) > 0 end, 5), "workers did not start")
  vim.wait(600, function() return false end, 10)
  local slow
  for _, e in ipairs(events) do if e.index == 1 then slow = e.child end end
  assert.is_true(loop.running(slow), "slowstop worker ended before the parent stop")
  loop.stop(parent)
  wait_done(parent)
  assert.same({ "started", "timed out (stopped)" }, events_for(1))
end)

it("keeps a timed-out status when the parent stops before the wait returns", function()
  local a, b = file({ "x" }), file({ "z" })
  local parent = session({ { a, 1, "hang here" }, { b, 1, "hang forever" } })
  local before_stop
  local au = vim.api.nvim_create_autocmd("User", { pattern = "StrapsRunEnd", callback = function(ev)
    if before_stop == nil and vim.b[ev.data.bufnr].straps_parent == parent then
      before_stop = events_for(1)
      loop.stop(parent)
    end
  end })
  start(parent, { model = "m", timeout_ms = 300 })
  wait_done(parent)
  vim.api.nvim_del_autocmd(au)
  assert.same({ "started" }, before_stop)
  assert.same({ "started", "timed out (stopped)" }, events_for(1))
end)

it("reports a worker whose buffer is wiped right after it ends by how its run ended", function()
  local a = file({ "x" })
  local parent = session({ { a, 1, "replace x with X" } })
  local wipe = vim.api.nvim_create_autocmd("User", { pattern = "StrapsRunEnd", callback = function(ev)
    if vim.b[ev.data.bufnr].straps_parent == parent then
      vim.schedule(function() pcall(vim.api.nvim_buf_delete, ev.data.bufnr, { force = true }) end)
    end
  end })
  start(parent, { model = "m" })
  wait_done(parent)
  vim.api.nvim_del_autocmd(wipe)
  assert.same({ "X" }, vim.fn.readfile(a))
  assert.same({ "started", "finished" }, events_for(1))
  assert.truthy(result_text():find("finished %(worker buffer %d+%)\nreplaced x"), result_text())
end)

it("reports a worker stopped on its own as cancelled when its forced resume raises", function()
  local a, b = file({ "x" }), file({ "z" })
  local parent = session({ { a, 1, "deaf here" }, { b, 1, "hang forever" } })
  start(parent, { model = "m" })
  assert(vim.wait(5000, function() return #events_for(1) > 0 and #events_for(2) > 0 end, 5), "workers did not start")
  local deaf, hung
  for _, e in ipairs(events) do
    if e.index == 1 then deaf = e.child else hung = e.child end
  end
  config.stop_backstop_ms = 100
  loop.stop(deaf)
  assert(vim.wait(3000, function() return #events_for(1) > 1 end, 10), "entry 1 got no final event")
  loop.stop(hung)
  wait_done(parent)
  assert.equals("error", vim.b[deaf].straps_run_reason)
  assert.same({ "started", "cancelled" }, events_for(1))
end)

it("keeps the reason of a worker whose run ends inside spawn and whose buffer is wiped", function()
  local a = file({ "x" })
  local parent = session({ { a, 1, "crash now" } })
  local wipe = vim.api.nvim_create_autocmd("User", { pattern = "StrapsRunEnd", callback = function(ev)
    if vim.b[ev.data.bufnr].straps_parent == parent then
      vim.schedule(function() pcall(vim.api.nvim_buf_delete, ev.data.bufnr, { force = true }) end)
    end
  end })
  start(parent, { model = "m" })
  wait_done(parent)
  vim.api.nvim_del_autocmd(wipe)
  assert.same({ "started", "ended: error" }, events_for(1))
end)

it("reports a running worker whose buffer is wiped as cancelled", function()
  local a, b = file({ "x" }), file({ "z" })
  local parent = session({ { a, 1, "replace x with X" }, { b, 1, "hang forever" } })
  start(parent, { model = "m" })
  assert(vim.wait(5000, function() return #events_for(2) > 0 end, 10), "worker 2 did not start")
  local hung
  for _, e in ipairs(events) do if e.index == 2 then hung = e.child end end
  assert(vim.wait(2000, function() return loop.running(hung) end, 10), "worker 2 is not running")
  vim.api.nvim_buf_delete(hung, { force = true })
  wait_done(parent)
  assert.same({ "started", "cancelled" }, events_for(2))
end)

it("reports a worker started again before its entry settles by its last run", function()
  local a = file({ "x" })
  local parent = session({ { a, 1, "replace x with X" } })
  local restarted
  local au = vim.api.nvim_create_autocmd("User", { pattern = "StrapsRunEnd", callback = function(ev)
    local bb = ev.data.bufnr
    if restarted or not vim.api.nvim_buf_is_valid(bb) or vim.b[bb].straps_parent ~= parent then return end
    restarted = bb
    vim.schedule(function()
      vim.b[bb].fanout_crash = true
      state.append_text(bb, "again")
      loop.start(bb)
    end)
  end })
  start(parent, { model = "m" })
  wait_done(parent)
  vim.api.nvim_del_autocmd(au)
  assert.equals("error", vim.b[restarted].straps_run_reason)
  assert.same({ "started", "ended: error" }, events_for(1))
end)

local function restart_after_first_end(parent, verb, delay)
  local restarted
  local au = vim.api.nvim_create_autocmd("User", { pattern = "StrapsRunEnd", callback = function(ev)
    local bb = ev.data.bufnr
    if restarted or not vim.api.nvim_buf_is_valid(bb) or vim.b[bb].straps_parent ~= parent then return end
    restarted = bb
    vim.defer_fn(function()
      vim.b[bb].fanout_rerun = verb
      state.append_text(bb, "again")
      loop.start(bb)
    end, delay or 0)
  end })
  return au, function() return restarted end
end

it("keeps the completion notice of a worker started again before its entry settles out of the parent", function()
  local a = file({ "x" })
  local parent = session({ { a, 1, "replace x with X" } })
  local au, restarted = restart_after_first_end(parent, "slow", 100)
  start(parent, { model = "m" })
  wait_done(parent)
  vim.api.nvim_del_autocmd(au)
  assert.truthy(restarted())
  assert.same({ "started", "finished" }, events_for(1))
  assert.falsy(text_of(parent):find("subagent buffer " .. restarted(), 1, true), text_of(parent))
  assert.is_nil(vim.b[restarted()].straps_spawn_claimed)
end)

it("reports a worker running again when the parent stops as cancelled", function()
  local a = file({ "x" })
  local parent = session({ { a, 1, "replace x with X" } })
  local au, restarted = restart_after_first_end(parent, "hang")
  start(parent, { model = "m" })
  assert(vim.wait(5000, function() return restarted() and loop.running(restarted()) end, 10), "worker did not run again")
  loop.stop(parent)
  wait_done(parent)
  vim.api.nvim_del_autocmd(au)
  assert.same({ "started", "cancelled" }, events_for(1))
  assert.is_nil(vim.b[restarted()].straps_spawn_claimed)
end)

it("stops a worker at its deadline when a message wakes the wait", function()
  local a = file({ "x" })
  local parent = session({ { a, 1, "hang forever" } })
  start(parent, { model = "m", timeout_ms = 600 })
  assert(vim.wait(5000, function() return #events_for(1) > 0 end, 10), "worker did not start")
  loop.steer(parent, "note from the user")
  wait_done(parent, 5000)
  assert.same({ "started", "timed out (stopped)" }, events_for(1))
end)

it("stops a worker started again before its entry settles at its deadline", function()
  local a = file({ "x" })
  local parent = session({ { a, 1, "replace x with X" } })
  local au, restarted = restart_after_first_end(parent, "hang", 100)
  start(parent, { model = "m", timeout_ms = 500 })
  wait_done(parent, 5000)
  vim.api.nvim_del_autocmd(au)
  assert.truthy(restarted())
  assert.same({ "started", "timed out (stopped)" }, events_for(1))
end)

it("stops a worker started again after its deadline stopped it", function()
  local a = file({ "x" })
  local parent = session({ { a, 1, "hang forever" } })
  local au, restarted = restart_after_first_end(parent, "hang", 0)
  start(parent, { model = "m", timeout_ms = 300 })
  wait_done(parent, 5000)
  vim.api.nvim_del_autocmd(au)
  assert.truthy(restarted())
  assert.is_false(loop.running(restarted()))
  assert.same({ "started", "timed out (stopped)" }, events_for(1))
end)


local function yield_every_step()
  local saved = findings.slice_ms
  findings.slice_ms = 0
  finally(function() findings.slice_ms = saved end)
end

it("starts each worker after the first in a later main-loop tick", function()
  yield_every_step()
  local files = { file({ "t1" }), file({ "t2" }), file({ "t3" }) }
  local parent = session({ { files[1], 1, "replace t1 with T1" }, { files[2], 1, "replace t2 with T2" },
    { files[3], 1, "replace t3 with T3" } })
  local order, ticks = {}, 0
  local group = vim.api.nvim_create_augroup("fanout_ticks_spec", {})
  finally(function() vim.api.nvim_del_augroup_by_id(group) end)
  vim.api.nvim_create_autocmd("User", { group = group, pattern = "StrapsFanout", callback = function(ev)
    if ev.data.status ~= "started" then return end
    order[#order + 1] = ticks
    ticks = ticks + 1
    vim.schedule(function() order[#order + 1] = "tick" end)
  end })
  start(parent, { model = "m" })
  wait_done(parent)
  assert.same({ 0, "tick", 1, "tick", 2, "tick" }, order)
end)

it("reports every entry cancelled once when the parent stops while entries are checked", function()
  yield_every_step()
  local a, b = file({ "k1" }), file({ "k2" })
  local parent = session({ { a, 1, "replace k1 with K1" }, { b, 1, "replace k2 with K2" } })
  local group = vim.api.nvim_create_augroup("fanout_skip_cancel_spec", {})
  local quiet_groups = require("straps").config.quiet_load_groups
  require("straps").config.quiet_load_groups = { "fanout_skip_cancel_spec" }
  finally(function() require("straps").config.quiet_load_groups = quiet_groups; vim.api.nvim_del_augroup_by_id(group) end)
  vim.api.nvim_create_autocmd("BufReadPost", { group = group, pattern = vim.fn.fnamemodify(a, ":p"), once = true,
    callback = function() vim.schedule(function() loop.stop(parent) end) end })
  start(parent, { model = "m" })
  wait_done(parent)
  assert.equals(0, #children_of(parent))
  assert.same({ "cancelled" }, events_for(1))
  assert.same({ "cancelled" }, events_for(2))
  assert.is_false(vim.api.nvim_buf_is_loaded(vim.fn.bufnr(b)), "checked an entry after the stop")
  assert.same({ "k1" }, vim.fn.readfile(a))
end)

it("keeps a skipped entry's status when the parent stops while entries are checked", function()
  yield_every_step()
  local a, b, c = file({ "j1" }), file({ "j2" }), file({ "j3" })
  local parent = session({ { a, 1, "" }, { b, 1, "replace j2 with J2" }, { c, 1, "replace j3 with J3" } })
  local group = vim.api.nvim_create_augroup("fanout_skip_kept_spec", {})
  local quiet_groups = require("straps").config.quiet_load_groups
  require("straps").config.quiet_load_groups = { "fanout_skip_kept_spec" }
  finally(function() require("straps").config.quiet_load_groups = quiet_groups; vim.api.nvim_del_augroup_by_id(group) end)
  vim.api.nvim_create_autocmd("BufReadPost", { group = group, pattern = vim.fn.fnamemodify(b, ":p"), once = true,
    callback = function() vim.schedule(function() loop.stop(parent) end) end })
  start(parent, { model = "m" })
  wait_done(parent)
  assert.equals(0, #children_of(parent))
  assert.same({ "skipped: empty text" }, events_for(1))
  assert.same({ "cancelled" }, events_for(2))
  assert.same({ "cancelled" }, events_for(3))
  assert.is_false(vim.api.nvim_buf_is_loaded(vim.fn.bufnr(c)), "checked an entry after the stop")
end)

local function use_worker(fn)
  local saved = worker
  worker = fn
  finally(function() worker = saved end)
end

local function tool_result(buf)
  local messages = state.parse(buf).messages
  for i = #messages, 1, -1 do
    for _, part in ipairs(messages[i].content) do
      if part.type == "tool_result" then return part end
    end
  end
  error("missing tool result in " .. text_of(buf))
end

it("overlaps edit tasks, requires a fresh read after a competing write and checks after both workers end", function()
  local parent, path = session({}), file({ "alpha", "beta" })
  local turns, held, results, checked = {}, {}, {}, {}
  _G.fanout_check = function()
    local stopped = 0
    for _, child in ipairs(children_of(parent)) do
      if not loop.running(child) then stopped = stopped + 1 end
    end
    checked[#checked + 1] = { stopped, vim.fn.readfile(path) }
    return "verified"
  end
  finally(function() _G.fanout_check = nil end)
  registry.define({ name = "tool.verify_edits", kind = "tool", capability = "read", doc = "Check both edits",
    input_schema = { type = "object", properties = {} }, source = "return function() return _G.fanout_check() end" }, { scope = parent })
  use_worker(function(ctx)
    local b = ctx.bufnr
    local word = text_of(b):match("capitalize (%a+)")
    local turn = (turns[word] or 0) + 1
    turns[word] = turn
    if turn > 1 then results[word .. turn] = tool_result(b) end
    if turn == 2 then ctx.await(function(resolve) held[word] = resolve end) end
    if turn == 3 and word == "alpha" or turn == 5 then return reply(ctx, "edited " .. word) end
    local read = turn == 1 or turn == 3
    return { content = { { type = "tool_use", id = word .. turn, name = read and "read_file" or "edit_file",
      input = read and { path = path } or { path = path, old_string = word, new_string = word:upper() } } }, stop_reason = "tool_use" }
  end)
  start(parent, { model = "m", from = { tasks = { "capitalize alpha", "capitalize beta" } }, allow = { "edit" }, check = "verify_edits" })
  assert.is_true(vim.wait(5000, function() return held.alpha ~= nil and held.beta ~= nil end, 10))
  held.alpha()
  assert.is_true(vim.wait(5000, function() return results.alpha3 ~= nil end, 10))
  held.beta()
  wait_done(parent)
  for _, word in ipairs({ "alpha", "beta" }) do
    assert.matches("alpha.*beta", results[word .. 2].content)
  end
  assert.is_false(results.alpha3.is_error)
  assert.is_true(results.beta3.is_error)
  assert.matches("modified by another agent", results.beta3.content)
  assert.matches("ALPHA.*beta", results.beta4.content)
  assert.is_false(results.beta5.is_error)
  assert.same({ "ALPHA", "BETA" }, vim.fn.readfile(path))
  assert.same({ { 2, { "ALPHA", "BETA" } } }, checked)
  assert.matches("check verify_edits: passed", result_text())
end)

local function hold_workers()
  local held = {}
  use_worker(function(ctx)
    ctx.await(function(resolve) held[#held + 1] = resolve end)
    return reply(ctx, "reviewed")
  end)
  return held
end

it("limits five tasks to two concurrent agents and returns all five answers", function()
  local parent, held = session({}), hold_workers()
  config.max_fanout = 2
  start(parent, { model = "m", from = { tasks = { "one", "two", "three", "four", "five" } } })
  for i = 1, 5 do
    assert.is_true(vim.wait(5000, function() return #held >= math.min(i + 1, 5) end, 10))
    held[i]()
  end
  wait_done(parent)
  local count, peak = 0, 0
  for _, event in ipairs(events) do
    count = count + (event.status == "started" and 1 or -1)
    peak = math.max(peak, count)
  end
  assert.equals(2, peak)
  for i = 1, 5 do assert.same({ "started", "finished" }, events_for(i)) end
  assert.equals(5, select(2, result_text():gsub("reviewed", "")))
end)

it("reruns a task by its original index and includes the shared instruction", function()
  local parent = session({})
  local input = { model = "m", instruction = "report omissions", from = { tasks = { "review docs", "review tests" } } }
  use_worker(function(ctx) return reply(ctx, "done") end)
  start(parent, input)
  wait_done(parent)
  events = {}
  input.entries = { 2 }
  start(parent, input)
  wait_done(parent)
  assert.equals(2, #events)
  assert.same({ "started", "finished" }, events_for(2))
  assert.matches("report omissions.*review tests", text_of(events[1].child))
end)

it("selects the second line range of a file for a read-only agent", function()
  local path, parent = file({ "a", "b", "c", "d", "e" }), session({})
  use_worker(function(ctx) return reply(ctx, "done") end)
  start(parent, { model = "m", from = { files = { path }, split = "lines:2" }, entries = { 2 }, allow = { "read_file" }, instruction = "review" })
  wait_done(parent)
  assert.equals(1, #children_of(parent))
  assert.same({ "started", "finished" }, events_for(2))
  assert.truthy(text_of(events[1].child):find(path .. ":3-4", 1, true))
end)

it("runs duplicate file items in parallel even with edit grants", function()
  local path, parent, held = file({ "a" }), session({}), hold_workers()
  start(parent, { model = "m", from = { files = { path, path } }, allow = { "edit" }, instruction = "review" })
  assert.is_true(vim.wait(5000, function() return #held == 2 end, 10))
  for _, resolve in ipairs(held) do resolve() end
  wait_done(parent)
  for i = 1, 2 do assert.same({ "started", "finished" }, events_for(i)) end
end)

local function rejected(input)
  local parent = session({ { file({ "x" }), 1, "replace x with X" } })
  input.model = "m"
  start(parent, input)
  wait_done(parent)
  local result = tool_result(parent)
  assert.is_true(result.is_error, result.content)
  assert.equals(0, #children_of(parent), result.content)
  return result.content
end

it("rejects malformed or unavailable agent sources before starting a worker", function()
  local path = file({ "a", "b" })
  for _, from in ipairs({ { tasks = { "review" }, files = { path } }, { unknown = true }, {}, { tasks = {} }, { files = {} },
    { handle = "capture:3" } }) do
    rejected({ from = from })
  end
  for _, allow in ipairs({ { "edit" }, { "edit_file" }, { "exec" }, { "code_action" }, { "fix_diagnostic" } }) do
    rejected({ from = { files = { path }, split = "lines:1" }, allow = allow })
  end
  rejected({ from = { files = { path }, split = "lines:1" } })
end)

it("names every field given to the wrong worker kind", function()
  local schema = { type = "object", properties = { quote = { type = "string" } }, required = { "quote" }, additionalProperties = false }
  local requests = { schema = schema, max_requests = 1, max_tokens = 10000, quote_field = "quote", max_output_tokens = 100 }
  local agents = { allow = {}, tools = { "read_file" }, timeout_ms = 5000, check = "read_file", check_input = {} }
  for field, value in pairs(requests) do
    local err = rejected({ from = { tasks = { "review" } }, [field] = value })
    assert.truthy(err:find(field, 1, true), err)
  end
  for field, value in pairs(agents) do
    local input = vim.tbl_extend("force", requests, { worker = "request", from = { tasks = { "review" } }, instruction = "quote", [field] = value })
    local err = rejected(input)
    assert.truthy(err:find(field, 1, true), err)
  end
end)
