local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local dir = vim.fn.tempname()
vim.env.XDG_CONFIG_HOME = dir
vim.env.XDG_DATA_HOME = vim.fn.tempname()
local delegation = require("straps.delegation")
delegation.resolve_route = function()
  return { provider = "anthropic", base = "https://anthropic.invalid", endpoint = "https://anthropic.invalid/v1",
    auth = "none", definitions = {}, transport = { curl = { "/stub/curl", 0, 0, 0, 0, 0 } } }
end
local straps = require("straps").setup({ provider = "anthropic", session_dir = dir, max_spawn_depth = 2, spawn_notify = false })
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
local dock = require("straps.dock")
local confirm, notify, now, original_wait = dock.confirm, vim.notify, vim.uv.now, delegation.wait
local parent, scripts, requests, held, calls, prompts, notices, veto, body, choice, waits

registry.define({ name = "fn.provider", kind = "fn", source = [[return function(...) return _G.check_provider(...) end]] })
registry.define({ name = "hook.guard.check_fixture", kind = "hook", source = [[
  return function(op, name) return _G.check_guard(op, name) end
]] })
_G.check_guard = function(op, name)
  if op == veto and name == "verify" then return false, "fixture veto " .. op end
end
registry.define({ name = "tool.verify", kind = "tool", capability = "exec", doc = "Check the result",
  input_schema = { type = "object", properties = { path = { type = "string" } } },
  source = [[return function(...) return _G.check_body(...) end]] })
registry.define({ name = "tool.ignore_stop", kind = "tool", capability = "read", doc = "Ignore stop",
  input_schema = { type = "object", properties = {} }, source = [[return function(_, ctx) return _G.ignore_stop(ctx) end]] })
_G.ignore_stop = function(ctx)
  ctx.await(function(resolve) held[ctx.bufnr] = resolve end)
  held[ctx.bufnr] = nil
  return "released"
end
_G.check_body = function(input, ctx)
  calls[#calls + 1] = { buf = ctx.bufnr, input = input, running = loop.running_sessions() }
  if body then return body(input, ctx) end
  return "failed in plain text"
end

local function turn(name, input)
  return { type = "tool_use", name = name, input = input }
end

_G.check_provider = function(req, ctx)
  local b = ctx.bufnr
  requests[b] = req
  local task = vim.b[b].straps_task or "parent"
  local step = type(scripts[b]) == "table" and table.remove(scripts[b], 1)
  if step then
    step.id = "fixture_" .. b .. "_" .. #req.messages
    return { content = { step }, stop_reason = "tool_use" }
  end
  if task == "deaf" then
    return { content = { { type = "tool_use", name = "ignore_stop", input = {}, id = "deaf" } }, stop_reason = "tool_use" }
  end
  if task == "hold" or scripts[b] == "hold" then
    ctx.await(function(resolve)
      held[b] = resolve
      ctx.on_cancel(resolve)
    end)
    held[b] = nil
  end
  local answer = "answer from " .. b .. (task:match("%a+ job") or "")
  ctx.await(function(resolve)
    vim.defer_fn(function() ctx.emit({ type = "text_delta", text = answer }); resolve() end, task:find("slow") and 100 or 1)
  end)
  return { content = { { type = "text", text = answer } }, stop_reason = "end_turn" }
end

local function wait_for(predicate)
  assert.is_true(vim.wait(4000, predicate, 5), "fixture timed out")
end

local function done(b)
  wait_for(function() return not loop.running(b) end)
end

local function session()
  local b = state.new_session()
  registry.grant(b, "cap:spawn")
  return b
end

local function start(b, steps)
  scripts[b] = steps
  state.append_text(b, "run the fixture")
  loop.start(b)
end

local function spawn(task, options, owner)
  local result = registry.call("tool.spawn", vim.tbl_extend("force", { task = task }, options or {}), { bufnr = owner or parent })
  local b = tonumber(result:match("started — buffer (%d+)"))
  assert.is_number(b, result)
  return b, result
end

local function results(b)
  local out, result = {}, nil
  for _, line in ipairs(vim.api.nvim_buf_get_lines(b, 0, -1, false)) do
    if vim.startswith(line, "%%[straps:") then
      result = nil
      if vim.startswith(line, "%%[straps:tool_result]%%") then
        result = { failed = vim.json.decode(line:match("{.*}")).is_error == true, text = "" }
        out[#out + 1] = result
      end
    elseif result then
      result.text = result.text .. line .. "\n"
    end
  end
  return out
end

local function run(b, step, failed)
  local index = #results(b) + 1
  start(b, { step })
  done(b)
  local r = results(b)[index]
  assert.is_table(r)
  assert.equals(failed or false, r.failed, r.text:sub(1, 300))
  return r.text
end

local function collect(buffers, input)
  return turn("spawn_wait", { buffers = buffers, check = "verify", check_input = input })
end

local function status(text, expected)
  local first = text:match("^[^\n]+")
  if expected == "not run" then
    assert.matches("^## check verify: not run: .+", first)
  else
    assert.equals("## check verify: " .. expected, first)
  end
  return first
end

local function children(b)
  return vim.tbl_filter(function(child) return vim.b[child].straps_parent == b end, vim.api.nvim_list_bufs())
end

local function file()
  local path = vim.fn.tempname() .. ".txt"
  vim.fn.writefile({ "original" }, path)
  return path
end

local function jobs(skip)
  require("straps.findings").set_locations(parent, { title = "fixtures", items = {
    { filename = file(), lnum = skip and 9 or 1, text = "slow job" },
    { filename = file(), lnum = skip and 9 or 1, text = "fast job" },
  } })
end

before_each(function()
  scripts, requests, held, calls, prompts, notices = {}, {}, {}, {}, {}, {}
  veto, body, choice, waits = nil, nil, 1, 0
  dock.confirm = function(ctx, _, spec)
    if spec.name ~= "verify" then return 1 end
    prompts[#prompts + 1] = ctx.bufnr
    if type(choice) == "function" then return choice(ctx) end
    return choice
  end
  vim.notify = function(msg) notices[#notices + 1] = tostring(msg) end
  delegation.wait = function(...)
    waits = waits + 1
    return original_wait(...)
  end
  parent = session()
end)

after_each(function()
  dock.confirm, vim.notify, vim.uv.now, delegation.wait = confirm, notify, now, original_wait
  for _, b in ipairs(loop.running_sessions()) do loop.stop(b) end
  for _, release in pairs(held) do release() end
  wait_for(function() return #loop.running_sessions() == 0 end)
end)

it("uses return or raise, keeps evidence and runs once after both children finish", function()
  local slow, fast = spawn("slow"), spawn("fast")
  local step = collect({ slow, fast }, { path = "src" })
  local out = run(parent, step)
  status(out, "passed")
  assert.matches("failed in plain text", out)
  assert.same({ { buf = parent, input = { path = "src" }, running = { parent } } }, calls)
  body = function() error("fixture failure", 0) end
  out = run(parent, collect({ slow, fast }))
  status(out, "failed")
  assert.matches("fixture failure", out)
  assert.matches("answer from " .. slow, out)
  assert.equals(2, #calls)
  assert.is_nil(next(calls[2].input))
end)

it("wakes on steering and checks after the next wait", function()
  local a, b = spawn("hold"), spawn("hold")
  start(parent, { collect({ a, b }) })
  wait_for(function() return waits == 1 and held[a] and held[b] ~= nil end)
  loop.steer(parent, "new message")
  done(parent)
  local first = status(results(parent)[1].text, "not run")
  assert.matches(tostring(a), first)
  assert.matches(tostring(b), first)
  assert.equals(0, #calls)
  held[a]()
  held[b]()
  status(run(parent, collect({ a, b })), "passed")
  assert.equals(1, #calls)
end)

for _, case in ipairs({ { "ungated", {} }, { "write_file", { allow = { "write_file" } } },
  { "code_action", { allow = { "code_action" } } }, { "check", { allow = {}, check = "read_file" } } }) do
  it("forgets six waits blocked by a running " .. case[1] .. " writer", function()
    local child, writer = spawn("fast"), spawn("hold", case[2], session())
    wait_for(function() return held[writer] ~= nil end)
    local steps = {}
    for i = 1, 7 do steps[i] = collect({ child }) end
    start(parent, steps)
    done(parent)
    local out = results(parent)
    assert.equals(7, #out)
    assert.equals("ok", vim.b[parent].straps_run_reason)
    for _, r in ipairs(out) do assert.matches(tostring(writer), status(r.text, "not run")) end
    assert.equals(0, #calls)
  end)
end

it("ignores readers and stock message grants", function()
  local reader = spawn("hold", { readonly = true })
  local peer = spawn("hold", { allow = { "net", "read_file", "send_message", "watch_agent", "unwatch_agent" } })
  wait_for(function() return held[reader] and held[peer] ~= nil end)
  local child = spawn("fast")
  status(run(parent, collect({ child })), "passed")
end)

for _, waiting in ipairs({ true, false }) do
  it(waiting and "excludes a waiting ancestor" or "counts a working ancestor", function()
    local middle = spawn("middle")
    done(middle)
    local leaf = spawn("hold", nil, middle)
    start(middle, { collect({ leaf }) })
    wait_for(function() return waits == 1 and held[leaf] ~= nil end)
    start(parent, waiting and { turn("spawn_wait", { buffers = { middle } }) } or "hold")
    wait_for(function() return waits == 2 or held[parent] ~= nil end)
    held[leaf]()
    done(middle)
    local first = status(results(middle)[1].text, waiting and "passed" or "not run")
    if not waiting then assert.matches(tostring(parent), first) end
    assert.equals(waiting and 1 or 0, #calls)
  end)
end

local function write(path)
  local b = vim.fn.bufadd(path)
  vim.fn.bufload(b)
  vim.api.nvim_buf_call(b, function() vim.cmd("silent write") end)
end

it("distinguishes a check write from another callback's write and forgets inconclusive results", function()
  local child, path = spawn("fast"), file()
  body = function() write(path); return "own write" end
  status(run(parent, collect({ child })), "passed")
  body = function(_, ctx)
    local written = false
    ctx.run_parallel({ function(c)
      c.await(function(resolve) vim.schedule(resolve) end)
      write(path)
      written = true
    end })
    return written and "parallel write" or error("write failed", 0)
  end
  status(run(parent, collect({ child })), "passed")
  body = function(_, ctx)
    ctx.await(function(resolve) vim.schedule(function() write(path); resolve() end) end)
    error("evidence retained", 0)
  end
  local steps = {}
  for i = 1, 7 do steps[i] = collect({ child }) end
  start(parent, steps)
  done(parent)
  local out = results(parent)
  assert.equals(9, #out)
  assert.equals("ok", vim.b[parent].straps_run_reason)
  for i = 3, 9 do
    local text = out[i].text
    status(text, "inconclusive")
    assert.matches(vim.pesc(vim.fn.fnamemodify(path, ":t")), text)
    assert.matches("failed", text)
    assert.matches("evidence retained", text)
  end
end)

it("records a writer that starts and finishes during the check", function()
  local child, writer = spawn("fast"), session()
  body = function(_, ctx)
    ctx.await(function(resolve)
      vim.schedule(function() start(writer, {}); vim.defer_fn(resolve, 100) end)
    end)
    return "writer evidence"
  end
  local out = run(parent, collect({ child }))
  assert.is_false(loop.running(writer))
  status(out, "inconclusive")
  assert.matches(tostring(writer), out)
  assert.matches("passed", out)
  assert.matches("writer evidence", out)
end)

it("rechecks writers after the permission prompt", function()
  local child, writer = spawn("fast"), session()
  choice = function(ctx)
    ctx.await(function(resolve) vim.schedule(function() start(writer, "hold"); resolve() end) end)
    return 1
  end
  local first = status(run(parent, collect({ child })), "not run")
  assert.matches(tostring(writer), first)
  assert.equals(0, #calls)
end)

it("keeps the timeout status after the child stops", function()
  local child = spawn("hold", { timeout_ms = 1 })
  wait_for(function() return held[child] ~= nil end)
  local out = run(parent, collect({ child }))
  status(out, "passed")
  assert.matches("timed out", out)
  assert.same({ parent }, calls[1].running)
  assert.matches("timed out", run(parent, collect({ child })))
end)

for _, manual in ipairs({ true, false }) do
it("limits settlement after " .. (manual and "manual stop" or "timeout"), function()
  local child = spawn("deaf", { timeout_ms = manual and 600000 or 1 })
  wait_for(function() return held[child] ~= nil end)
  if manual then loop.stop(child) end
  local clock, elapsed = now(), 0
  vim.uv.now = function() elapsed = elapsed + 1000; return clock + elapsed end
  local first = status(run(parent, collect({ child })), "not run")
  assert.matches(tostring(child), first)
  assert.is_true(elapsed >= 10000)
  assert.is_true(loop.running(child))
  assert.equals(0, #calls)
end)
end

it("rejects a mixed list of valid and invalid handles", function()
  local child = spawn("fast")
  run(parent, collect({ child, parent }), true)
  assert.equals(0, #calls)
end)

it("skips the check if fanout skips every entry", function()
  jobs(true)
  local out = run(parent, turn("fanout", { model = "fixture", check = "verify" }))
  status(out, "not run")
  assert.matches("2 skipped", out)
  assert.equals(0, #calls)
end)

it("honors user denial and refuses to save Always from inside spawn_wait", function()
  local child = spawn("fast")
  choice = 2
  assert.matches("denied", status(run(parent, collect({ child })), "not run"))
  assert.equals(0, #calls)
  choice = 3
  status(run(parent, collect({ child })), "passed")
  assert.equals(1, #calls)
  assert.is_nil(registry.granted(parent)[registry.tool_grant_key("verify")])
  assert.matches("grant not recorded", table.concat(notices))
  choice = 2
  status(run(parent, collect({ child })), "not run")
  assert.same({ parent, parent, parent }, prompts)
end)

for _, grant in ipairs({ "tool", "category" }) do
  it("uses a held " .. grant .. " grant without prompting", function()
    registry.grant(parent, grant == "tool" and registry.tool_grant_key("verify") or "cap:exec")
    choice = 2
    local child = spawn("fast")
    status(run(parent, collect({ child })), "passed")
    assert.same({}, prompts)
    assert.equals(1, #calls)
  end)
end

it("reports guard refusals and withholds evidence after an after-guard veto", function()
  local child = spawn("fast")
  veto = "before"
  assert.matches("fixture veto before", status(run(parent, collect({ child })), "not run"))
  assert.equals(0, #calls)
  veto = "after"
  local out = run(parent, collect({ child }))
  status(out, "failed")
  assert.matches("fixture veto after", out)
  assert.not_matches("failed in plain text", out)
  assert.equals(1, #calls)
  body = function() error("private failure", 0) end
  out = run(parent, collect({ child }))
  status(out, "failed")
  assert.matches("fixture veto after", out)
  assert.not_matches("private failure", out)
end)

it("cancels the check process with the parent", function()
  local child = spawn("fast")
  local process, exit
  body = function(_, ctx)
    ctx.await(function(resolve)
      process = vim.system({ "sleep", "5" }, vim.schedule_wrap(function(result) exit = result; resolve() end))
      ctx.on_cancel(function() process:kill(15) end)
    end)
    return "stopped"
  end
  start(parent, { collect({ child }) })
  wait_for(function() return process ~= nil end)
  loop.stop(parent)
  done(parent)
  wait_for(function() return exit ~= nil end)
  assert.equals(15, exit.signal)
end)

it("rejects unsupported checks and explicit readonly before creating a child", function()
  for _, name in ipairs({ "missing", "spawn", "spawn_wait", "fanout", "send_message", "ask_user", "context_retrieve",
    "finish", "capture", "tee", "view_image", "registry_define" }) do
    assert.has_error(function() registry.call("tool.spawn", { task = "fast", check = name }, { bufnr = parent }) end)
    assert.same({}, children(parent))
  end
  local ok, err = pcall(spawn, "fast", { check = "verify", readonly = true })
  assert.is_false(ok)
  assert.matches("allow%s*=%s*{}", err)
  assert.same({}, children(parent))
end)

it("enforces a gated parent's ceiling and grants the check without the category", function()
  registry.grant(parent, "spawn:gated")
  assert.has_error(function() registry.call("tool.spawn", { task = "fast", check = "verify" }, { bufnr = parent }) end)
  assert.same({}, children(parent))
  registry.grant(parent, "cap:exec")
  local child = spawn("fast", { check = "verify" })
  done(child)
  assert.same({ ["spawn:gated"] = true, [registry.tool_grant_key("verify")] = true }, registry.granted(child))
  assert.is_true(registry.has_check(child))
  assert.matches("failed in plain text", run(child, turn("verify", {})))
  assert.same({}, prompts)
end)

it("offers the check through tools and tells a restricted child how to finish", function()
  local child = spawn("fast", { tools = { "read_file" }, allow = {}, check = "verify" })
  done(child)
  local req = requests[child]
  assert.is_true(vim.tbl_contains(vim.tbl_map(function(t) return t.name end, req.tools), "verify"))
  assert.matches("Call verify to check your work before you finish", req.system)
  assert.matches("Use the check you were given", req.system)
  assert.not_matches("register it as a tool right then", req.system)
  run(parent, turn("spawn_wait", { buffers = { child } }))
  assert.matches("register it as a tool right then", requests[parent].system)
end)

it("validates names and schemas before waiting or starting workers", function()
  local child = spawn("fast")
  jobs(false)
  for _, fields in ipairs({ { check = "missing" }, { check = "capture" }, { check = "verify", check_input = { path = 7 } } }) do
    run(parent, turn("spawn_wait", vim.tbl_extend("force", { buffers = { child } }, fields)), true)
    run(parent, turn("fanout", vim.tbl_extend("force", { model = "fixture" }, fields)), true)
    assert.equals(0, waits)
    assert.same({ child }, children(parent))
    assert.equals(0, #calls)
  end
end)

it("reserves room for every child when the check returns one MiB", function()
  local a, b = spawn("fast"), spawn("slow")
  body = function() return ("x"):rep(1024 * 1024) end
  local out = run(parent, collect({ a, b }))
  status(out, "passed")
  assert.matches("xxxx", out)
  assert.is_true(out:find("## subagent", 1, true) <= straps.config.max_tool_result_bytes / 2 + 100)
  assert.matches("answer from " .. a, out)
  assert.matches("answer from " .. b, out)
end)

it("checks once after the last fanout file and keeps both sections on failure", function()
  jobs(false)
  body = function() error("fanout evidence", 0) end
  local out = run(parent, turn("fanout", { model = "fixture", check = "verify", check_input = { path = "lib" } }))
  status(out, "failed")
  assert.matches("fanout evidence.*## 1%..*## 2%.", out)
  assert.matches("2 finished", out)
  assert.same({ { buf = parent, input = { path = "lib" }, running = { parent } } }, calls)
end)

it("keeps the original spawn, wait and fanout output without a check", function()
  local child, out = spawn("fast")
  assert.matches("^subagent started — buffer " .. child .. ", transcript: .+\ncollect its answer with spawn_wait", out)
  out = run(parent, turn("spawn_wait", { buffers = { child } }))
  assert.matches("^## subagent %(buffer " .. child .. "%) — finished\ntask: fast\ntranscript: .+\n\nanswer from " .. child, out)
  jobs(false)
  out = run(parent, turn("fanout", { model = "fixture" }))
  assert.matches("^fanout: 2 entries on fixture: 2 finished, 0 timed out, 0 not started, 0 errors, 0 cancelled, 0 skipped", out)
  assert.matches("## 1%..-answer from %d+slow job.-## 2%..-answer from %d+fast job", out)
  assert.equals(0, #calls)
end)
