local M = {}

local SIGKILL, SIGTERM = 9, 15
local PIDFD_SEND_SIGNAL, PIDFD_OPEN, PIDFD_SIGNAL_PROCESS_GROUP = 424, 434, 4
local ESRCH = 3

M.grace_ms = 2000
M.held_ms = 1000

local live, listener = {}, nil

local function changed()
  if not listener then return end
  vim.schedule(function()
    if listener then pcall(listener) end
  end)
end

function M.roots()
  local list = {}
  for _, root in pairs(live) do list[#list + 1] = { pid = root.pid, bufnr = root.bufnr } end
  table.sort(list, function(a, b) return a.pid < b.pid end)
  return list
end

function M.on_roots_changed(callback)
  listener = callback
end

local syscall

local function load_syscall()
  if syscall ~= nil then return syscall end
  syscall = false
  local ok, ffi = pcall(require, "ffi")
  if not ok or ffi.os ~= "Linux" or (ffi.arch ~= "x64" and ffi.arch ~= "arm64") then return syscall end
  if not pcall(ffi.cdef, [[long straps_syscall(long number, ...) __asm__("syscall");]]) then return syscall end
  local function long(value) return ffi.cast("long", value) end
  syscall = function(number, a, b, c)
    local result = tonumber(ffi.C.straps_syscall(number, long(a), long(b), ffi.cast("void *", nil), long(c)))
    return result, result < 0 and ffi.errno() or nil
  end
  return syscall
end

local function send(descriptor, signal)
  local result, errno = syscall(PIDFD_SEND_SIGNAL, descriptor, signal, PIDFD_SIGNAL_PROCESS_GROUP)
  return result == 0, errno
end

function M.open_descriptor(pid)
  if type(pid) ~= "number" or pid <= 1 or not load_syscall() then return nil end
  local descriptor = syscall(PIDFD_OPEN, pid, 0, 0)
  if descriptor < 0 then return nil end
  local ok, errno = send(descriptor, 0)
  if ok or errno == ESRCH then return descriptor end
  vim.uv.fs_close(descriptor)
  return nil
end

function M.track(pid, finished, signal_leader, bufnr)
  local group = {}
  if type(pid) == "number" and type(bufnr) == "number" and bufnr > 0 and not finished() then
    live[group] = { pid = pid, bufnr = bufnr }
    changed()
  end
  local descriptor = M.open_descriptor(pid)
  local closed, stopping = false, false

  local function signal_group(signal)
    if closed then return end
    if descriptor then
      send(descriptor, signal)
      return
    end
    if finished() then return end
    local ok = type(pid) == "number" and pid > 1 and vim.uv.kill(-pid, signal)
    if not ok and signal_leader then pcall(signal_leader, signal) end
  end

  function group.close()
    if closed then return end
    closed = true
    if descriptor then vim.uv.fs_close(descriptor) end
    if live[group] then
      live[group] = nil
      changed()
    end
  end

  function group.kill()
    signal_group(SIGKILL)
  end

  function group.stop(after_kill)
    if closed or stopping then return end
    stopping = true
    signal_group(SIGTERM)
    vim.defer_fn(function()
      signal_group(SIGKILL)
      group.close()
      if after_kill then after_kill() end
    end, M.grace_ms)
  end

  function group.leader_exited()
    if not stopping then group.close() end
  end

  return group
end

function M.command(ctx, timeout_ms, release)
  local run = { finished = false }
  local group
  local timed_out, killed = false, false
  local end_if_held

  function run.kill()
    if killed or not group then return end
    killed = true
    group.kill()
    end_if_held()
  end

  function run.start(argv, options, resolve)
    local function finish(result)
      if run.finished then return end
      run.finished = true
      release()
      result.timed_out = timed_out
      resolve(result)
    end
    end_if_held = function()
      vim.defer_fn(function()
        group.close()
        finish({ code = "unknown", held = true })
      end, M.held_ms)
    end
    options.detach = true
    local ok, proc = pcall(vim.system, argv, options, function(result)
      if group then group.leader_exited() end
      finish(result)
    end)
    if not ok then finish({ code = -1, spawn_error = tostring(proc) }) end
    if run.finished then return end
    group = M.track(proc.pid, function() return run.finished end, function(signal) proc:kill(signal) end, ctx.bufnr)
    if ctx.on_cancel then
      ctx.on_cancel(function()
        group.kill()
        end_if_held()
      end)
    end
    vim.defer_fn(function()
      if run.finished then return end
      timed_out = true
      group.stop(end_if_held)
    end, timeout_ms)
  end

  return run
end

return M
