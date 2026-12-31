local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
require("straps").config.session_dir = vim.fn.tempname()
local registry = require("straps.registry")
require("straps.tools").register()
local process_group = require("straps.process_group")
local supported = process_group.open_descriptor(vim.system({ "true" }, { detach = true }).pid)
local tracks_groups = supported ~= nil
if supported then vim.uv.fs_close(supported) end

it("SIGKILL follows SIGTERM after 2 s and a held call ends 1 s after SIGKILL", function()
  assert.equals(2000, process_group.grace_ms)
  assert.equals(1000, process_group.held_ms)
end)

local function context()
  local ctx = { bufnr = 0, cancels = {} }
  ctx.await = function(start)
    local result
    start(function(...) result = result or { ... } end)
    assert(vim.wait(15000, function() return result ~= nil end, 5), "the tool never returned")
    return unpack(result)
  end
  ctx.on_cancel = function(fn)
    ctx.cancels[#ctx.cancels + 1] = fn
    return function() end
  end
  ctx.cancel = function() for _, fn in ipairs(ctx.cancels) do fn() end end
  return ctx
end

local function pid_file()
  local path = vim.fn.tempname()
  return path, function()
    local f = io.open(path)
    local pid = f and tonumber(f:read("*l"))
    if f then f:close() end
    return pid
  end
end

local function alive(pid)
  return pid ~= nil and vim.uv.kill(pid, 0) == 0
end

local function dies(pid, ms)
  return vim.wait(ms, function() return not alive(pid) end, 20)
end

local function ignores_term(path)
  return ("(trap '' TERM HUP; echo $BASHPID > %s; exec sleep 30) >/dev/null 2>&1 & while [ ! -s %s ]; do sleep 0.01; done; sleep 30")
    :format(path, path)
end

for _, tool in ipairs({ "bash", "run_quickfix", "run_in_terminal" }) do
  it(tool .. " kills a process that ignores SIGTERM after its shell exited", function()
    if not tracks_groups then pending("needs Linux 6.9 or later"); return end
    local path, read = pid_file()
    local ok, out = pcall(registry.call, "tool." .. tool, { command = ignores_term(path), timeout_ms = 500 }, context())
    assert.is_false(ok)
    assert.truthy(out:find("exceeded timeout of 500 ms", 1, true), out)
    local pid = read()
    assert.is_true(alive(pid))
    assert.is_true(dies(pid, process_group.grace_ms + 1000))
  end)
end

for _, tool in ipairs({ "bash", "run_quickfix" }) do
  it(tool .. " raises the output so far when a detached process holds it open", function()
    local path, read = pid_file()
    local command = ("echo started; setsid bash -c 'echo $$ > %s; exec sleep 30' & while [ ! -s %s ]; do sleep 0.01; done; exit 3")
      :format(path, path)
    local before = registry.subprocess_state().in_flight
    local started = vim.uv.hrtime()
    local ok, out = pcall(registry.call, "tool." .. tool, { command = command, timeout_ms = 300, errorformat = "%m" }, context())
    local elapsed = (vim.uv.hrtime() - started) / 1e6
    local pid = read()
    local survived = alive(pid)
    if survived then vim.uv.kill(pid, 9) end
    assert.is_false(ok, out)
    assert.is_true(survived)
    assert.is_true(elapsed < 300 + process_group.grace_ms + process_group.held_ms + 2000, "took " .. elapsed)
    assert.truthy(out:find("exit code: unknown (killed: exceeded timeout of 300 ms)", 1, true), out)
    assert.truthy(out:find("a detached process still holds the output open", 1, true), out)
    if tool == "bash" then assert.truthy(out:find("stdout:\nstarted", 1, true), out) end
    assert.equals(before, registry.subprocess_state().in_flight)
  end)
end

it("a pipeline command kills a process that ignores SIGTERM after its shell exited", function()
  if not tracks_groups then pending("needs Linux 6.9 or later"); return end
  local path, read = pid_file()
  local result = require("straps.pipeline").run_command(ignores_term(path), nil, context(), { cap = 1000, timeout_ms = 500, tool = "capture" })
  assert.is_true(result.timed_out)
  local pid = read()
  assert.is_true(alive(pid))
  assert.is_true(dies(pid, process_group.grace_ms + 1000))
end)

it("a pipeline command returns when a detached process holds its output open", function()
  local path, read = pid_file()
  local command = ("setsid bash -c 'echo $$ > %s; exec sleep 30' & while [ ! -s %s ]; do sleep 0.01; done"):format(path, path)
  local before = registry.subprocess_state().in_flight
  local started = vim.uv.hrtime()
  local ok, result = pcall(require("straps.pipeline").run_command, command, nil, context(), { cap = 1000, timeout_ms = 300, tool = "capture" })
  local elapsed = (vim.uv.hrtime() - started) / 1e6
  vim.uv.kill(read(), 9)
  assert.is_true(ok, result)
  assert.equals("unknown", result.code)
  assert.is_true(result.timed_out)
  assert.is_true(elapsed < 300 + process_group.grace_ms + process_group.held_ms + 2000, "took " .. elapsed)
  assert.equals(before, registry.subprocess_state().in_flight)
end)

it("cancelling run_in_terminal kills a process that ignores SIGTERM and SIGHUP", function()
  if not tracks_groups then pending("needs Linux 6.9 or later"); return end
  local path, read = pid_file()
  local ctx = context()
  vim.defer_fn(function()
    vim.wait(3000, function() return read() ~= nil end, 5)
    ctx.cancel()
  end, 50)
  local ok = pcall(registry.call, "tool.run_in_terminal", { command = ignores_term(path) }, ctx)
  assert.is_false(ok)
  local pid = read()
  assert.is_true(alive(pid))
  assert.is_true(dies(pid, process_group.grace_ms + 1000))
end)

it("a command that ends before its timeout leaves its background process alone", function()
  local path, read = pid_file()
  local command = ("(echo $BASHPID > %s; exec sleep 30) >/dev/null 2>&1 & while [ ! -s %s ]; do sleep 0.01; done"):format(path, path)
  registry.call("tool.bash", { command = command, timeout_ms = 1000 }, context())
  local pid = read()
  vim.wait(1000 + process_group.grace_ms + 300)
  local survived = alive(pid)
  if survived then vim.uv.kill(pid, 9) end
  assert.is_true(survived)
end)

it("no signal goes to a group number once the call no longer holds the group", function()
  local real_kill, real_open, sent = vim.uv.kill, process_group.open_descriptor, {}
  local finished = false
  process_group.open_descriptor = function() return nil end
  vim.uv.kill = function(pid, signal) sent[#sent + 1] = { pid, signal }; return 0 end
  local group = process_group.track(4242, function() return finished end)
  group.kill()
  finished = true
  group.kill()
  group.stop()
  vim.wait(process_group.grace_ms + 200)
  vim.uv.kill, process_group.open_descriptor = real_kill, real_open
  assert.same({ { -4242, 9 } }, sent)
end)

it("a tracked group is signalled through its descriptor, never by number", function()
  if not tracks_groups then pending("needs Linux 6.9 or later"); return end
  local real_kill, by_number, exited = vim.uv.kill, 0, false
  local proc = vim.system({ "sleep", "30" }, { detach = true }, function() exited = true end)
  local group = process_group.track(proc.pid, function() return false end)
  vim.uv.kill = function() by_number = by_number + 1; return 0 end
  group.kill()
  local died = vim.wait(1000, function() return exited end, 5)
  group.kill()
  vim.uv.kill = real_kill
  if not died then proc:kill(9) end
  assert.is_true(died)
  assert.equals(0, by_number)
end)

local function descriptors()
  local n = 0
  for _, fd in ipairs(vim.fn.readdir("/proc/self/fd")) do
    if (vim.uv.fs_readlink("/proc/self/fd/" .. fd) or ""):find("pidfd", 1, true) then n = n + 1 end
  end
  return n
end

it("finished calls leave no open process descriptor", function()
  if not tracks_groups then pending("needs Linux 6.9 or later"); return end
  vim.wait(process_group.grace_ms + 200)
  local before = descriptors()
  for _, tool in ipairs({ "bash", "run_quickfix", "run_in_terminal" }) do
    registry.call("tool." .. tool, { command = "true" }, context())
    assert.equals(before, descriptors(), tool)
  end
end)

local calls = {
  bash = function(command, ctx) registry.call("tool.bash", { command = command }, ctx) end,
  run_quickfix = function(command, ctx) registry.call("tool.run_quickfix", { command = command, errorformat = "%m" }, ctx) end,
  ["a pipeline command"] = function(command, ctx)
    require("straps.pipeline").run_command(command, nil, ctx, { cap = 1000, timeout_ms = 60000, tool = "capture" })
  end,
}

for name, run in pairs(calls) do
  it(name .. " that is cancelled closes its process descriptor while a detached process holds the output", function()
    if not tracks_groups then pending("needs Linux 6.9 or later"); return end
    vim.wait(process_group.grace_ms + 200)
    local path, read = pid_file()
    local before, during = descriptors(), nil
    local ctx = context()
    vim.defer_fn(function()
      vim.wait(3000, function() return read() ~= nil end, 5)
      during = descriptors()
      ctx.cancel()
    end, 50)
    local ok, err = pcall(run, ("setsid bash -c 'echo $$ > %s; exec sleep 30' & sleep 30"):format(path), ctx)
    local after = descriptors()
    local pid = read()
    local survived = alive(pid)
    if survived then vim.uv.kill(pid, 9) end
    assert.equals(name == "a pipeline command", ok, err)
    assert.is_true(survived)
    assert.equals(before + 1, during)
    assert.equals(before, after)
  end)
end

for name, run in pairs({
  bash = function(command) return registry.call("tool.bash", { command = command, timeout_ms = 8000 }, context()) end,
  ["a pipeline command"] = function(command)
    return require("straps.pipeline").run_command(command, nil, context(), { cap = 262144, timeout_ms = 8000, tool = "capture" })
  end,
}) do
  it(name .. " that prints too much finishes when a detached process holds its output open", function()
    local path, read = pid_file()
    local command = ("setsid bash -c 'echo $$ > %s; exec sleep 30' & while [ ! -s %s ]; do sleep 0.01; done; head -c 600000 /dev/zero | tr '\\0' x; sleep 30")
      :format(path, path)
    local before = registry.subprocess_state().in_flight
    local opened = tracks_groups and descriptors()
    local started = vim.uv.hrtime()
    local ok, result = pcall(run, command)
    local elapsed = (vim.uv.hrtime() - started) / 1e6
    local pid = read()
    local survived = alive(pid)
    if survived then vim.uv.kill(pid, 9) end
    assert.equals(name == "a pipeline command", ok)
    assert.is_true(survived)
    assert.is_true(elapsed < process_group.held_ms + 3000, "took " .. elapsed)
    if name == "bash" then
      assert.truthy(result:find("output truncated at 262144 bytes per stream", 1, true), result:sub(1, 300))
      assert.truthy(result:find("a detached process still holds the output open", 1, true), result:sub(1, 300))
      assert.is_nil(result:find("exceeded timeout", 1, true))
    else
      assert.is_true(result.overflow)
      assert.is_false(result.timed_out)
      assert.equals("unknown", result.code)
    end
    assert.equals(before, registry.subprocess_state().in_flight)
    if tracks_groups then assert.equals(opened, descriptors()) end
  end)
end
