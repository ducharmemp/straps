vim.opt.runtimepath:prepend(vim.fn.getcwd())
local capture
local uv = vim.uv
local system, exe, wayland = vim.system, vim.fn.exepath, vim.env.WAYLAND_DISPLAY
local uname, tmpdir, defer = uv.os_uname, uv.os_tmpdir, vim.defer_fn
local lstat, delete, echo = uv.fs_lstat, vim.fn.delete, vim.api.nvim_echo
local png = vim.base64.decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPoYPgPAAKbAYjX0i0PAAAAAElFTkSuQmCC')
local function valid() return true end
local previous = package.loaded['straps.images']
local n = 0
local function check(value, message)
  n = n + 1
  if tonumber(vim.env.STRAPS_BUFF_INVERT) == n then value, message = not value, 'COUNTERFACTUAL=' .. n .. ': ' .. message end
  assert(value, message)
end
teardown(function() print('ASSERTIONS=' .. n) end)
local function registered_capture(os)
  uv.os_uname = function() return { sysname = os } end
  package.loaded['straps.images'] = { register_command = function(name, source, f)
    check(name == 'StrapsCaptureRegion' and source == 'region', 'wrong command registration')
    capture = f
  end }
  require('straps.desktop_capture').setup()
  return vim.api.nvim_get_current_buf()
end
it('passes only parsed selected geometry to grim and bounds its stdout', function()
  local buf = registered_capture('Linux')
  local selection, output, calls, killed, code
  vim.env.WAYLAND_DISPLAY = 'fixture'
  vim.fn.exepath = function(name) return "/bin/" .. name end
  vim.system = function(argv, opts, finish)
    calls[#calls + 1] = argv
    vim.schedule(function() opts.stdout(nil, argv[1] == '/bin/slurp' and selection or output); finish({code = code}) end)
    return { kill = function() killed = true end }
  end
  local function run(geometry, image, exit)
    selection, output, calls, killed, code = geometry, image, {}, false, exit or 0
    local result, finished
    capture(buf, function(bytes) result, finished = bytes, true end, valid)
    assert(vim.wait(2000, function() return finished end))
    return result
  end
  check(run('', png, 1) == nil and #calls == 1, 'cancel captured screen')
  check(run('0,0 1x1; id', png) == nil and #calls == 1, 'accepted non-geometry output')
  check(run('0,0 8192x8192', png) == nil and #calls == 1, 'accepted excessive region')
  local result = run('-1,2 1x1\n', png)
  check(vim.deep_equal(calls[2], {'/bin/grim','-s','1','-g','-1,2 1x1','-t','png','-'}), 'wrong capture argv')
  check(result == png, 'did not return selected PNG')
  check(run('0,0 2x2', png) == nil, 'accepted wrong image dimensions')
  check(run('0,0 1x1', ('x'):rep(4194305)) == nil and killed, 'failed to bound output')
  local received = false
  calls = {}
  local cancel = capture(buf, function() received = true end, valid)
  cancel()
  vim.wait(50)
  check(not received and killed and #calls == 1, 'cancel did not suppress capture')
  calls = {}
  selection, output, code = '0,0 1x1', png, 0
  local allowed = true
  capture(buf, function(bytes) received = bytes == nil end, function() return allowed end)
  allowed = false
  check(vim.wait(1000, function() return received end) and #calls == 1, 'grim launched after validity expired')
end)

local function mac_fixture()
  local root = assert(uv.fs_mkdtemp(uv.os_tmpdir() .. '/straps-test-XXXXXX'))
  finally(function() vim.fn.delete(root, 'rf') end)
  uv.os_tmpdir = function() return root end
  uv.os_uname = function() return { sysname = 'Darwin' } end
  vim.env.WAYLAND_DISPLAY = 'fixture'
  vim.fn.exepath = function(name) return "/bin/" .. name end
  local f = { count = 0 }
  vim.system = function(argv, opts, finish)
    f.count, f.argv, f.opts, f.finish = f.count + 1, argv, opts, finish
    f.path = argv[#argv]
    f.dir = vim.fs.dirname(f.path)
    f.mode = assert(uv.fs_lstat(f.dir)).mode
    if f.spawn_error then error('fixture spawn error') end
    return { kill = function(_, signal) f.killed = signal end }
  end
  return f, root
end

local function write(path, bytes)
  local fd = assert(uv.fs_open(path, 'wx', tonumber('600', 8)))
  assert(uv.fs_write(fd, bytes, 0) == #bytes)
  assert(uv.fs_close(fd))
end

it('captures on Darwin using a private directory and removes it before delivering the PNG', function()
  local buf = registered_capture('Darwin')
  local f, root = mac_fixture()
  local result, label, guard, removed
  capture(buf, function(bytes, _, check_target, target)
    result, guard, label, removed = bytes, check_target, target, not uv.fs_lstat(f.dir)
  end, valid)
  check(vim.deep_equal(f.argv, { '/usr/sbin/screencapture', '-i', '-s', '-x', '-t', 'png', f.dir .. '/region.png' }),
    'wrong macOS capture argv')
  check(vim.fs.dirname(f.dir) == root and bit.band(f.mode, 511) == tonumber('700', 8), 'capture directory is not private')
  check(f.opts.stdin == false and f.opts.stdout == false and f.opts.stderr == false, 'capture process streams are open')
  write(f.path, png)
  f.finish({ code = 0, signal = 0 })
  check(vim.wait(1000, function() return removed ~= nil end) and result == png and guard() and label == 'macOS desktop region',
    'did not return the captured region')
  check(removed, 'capture stayed on disk while returning bytes')
end)

it('rejects missing, failed, oversized and non-regular Darwin captures without fallback', function()
  local buf = registered_capture('Darwin')
  local f, root = mac_fixture()
  local other = root .. '/other.png'
  write(other, png)
  local function reject(make, code, description)
    local before, completed, result = f.count
    capture(buf, function(bytes) completed, result = true, bytes end, valid)
    if make then make(f.path) end
    f.finish({ code = code, signal = 0 })
    local done = vim.wait(1000, function() return completed end)
    check(done and result == nil and f.count == before + 1 and not uv.fs_lstat(f.dir), description)
  end
  reject(nil, 0, 'missing output accepted or left on disk')
  reject(function(path) write(path, '') end, 0, 'empty output accepted or left on disk')
  reject(function(path) write(path, 'not a PNG') end, 0, 'invalid PNG accepted or left on disk')
  reject(function(path) write(path, png) end, 1, 'failed subprocess output accepted or left on disk')
  reject(function(path)
    local fd = assert(uv.fs_open(path, 'wx', 384))
    assert(uv.fs_ftruncate(fd, require('straps.png').MAX_BYTES + 1))
    assert(uv.fs_close(fd))
  end, 0, 'oversized output accepted or left on disk')
  reject(function(path) assert(uv.fs_symlink(other, path)) end, 0, 'symlink accepted or left on disk')
  check(uv.fs_lstat(other) ~= nil, 'cleanup removed a symlink target')
  reject(function(path) assert(uv.fs_mkdir(path, 448)) end, 0, 'directory accepted or left on disk')
  local before, error_msg = f.count
  capture(buf, function(_, err) error_msg = err end, function() return false end)
  check(error_msg and f.count == before and vim.deep_equal(vim.fn.readdir(root), { 'other.png' }),
    'invalid session launched or left a capture directory')
  f.spawn_error = true
  error_msg = nil
  capture(buf, function(_, err) error_msg = err end, valid)
  check(error_msg and f.count == before + 1 and not uv.fs_lstat(f.dir), 'spawn failure left temporary data or fell back')
end)

it('kills and cleans a Darwin capture on cancel or timeout and handles late callbacks', function()
  local buf = registered_capture('Darwin')
  local f = mac_fixture()
  local duration
  vim.defer_fn = function(fn, ms)
    duration = ms
    return defer(fn, 10)
  end
  local received, reason = 0
  local function done(bytes, err)
    assert(bytes == nil)
    received, reason = received + 1, err
  end
  local function late_completion()
    assert(uv.fs_mkdir(f.dir, 448))
    write(f.path, png)
    f.finish({ code = 0, signal = 0 })
    assert(vim.wait(1000, function() return not uv.fs_lstat(f.dir) end))
  end
  local cancel = capture(buf, done, valid)
  write(f.path, png)
  cancel()
  check(f.killed == 9 and not uv.fs_lstat(f.dir), 'cancellation did not kill the child and remove its file')
  late_completion()
  check(received == 0, 'cancelled capture called done')
  f.killed = nil
  capture(buf, done, valid)
  write(f.path, png)
  check(vim.wait(1000, function() return received > 0 end) and duration == 60000 and reason:find('timed out', 1, true),
    'timeout did not report the cancellation')
  check(f.killed == 9 and not uv.fs_lstat(f.dir), 'timeout did not kill the child and remove its file')
  late_completion()
  check(received == 1, 'late callback after timeout called done again')
end)
it('distinguishes a missing Darwin capture directory from cleanup failures before review', function()
  local buf = registered_capture('Darwin')
  local f = mac_fixture()
  local warnings, completed, result, reason, guard
  vim.api.nvim_echo = function(chunks) warnings[#warnings + 1] = chunks[1][1] end
  local function run(stat_error, delete_error)
    warnings, completed, result, reason, guard = {}, false, nil, nil, nil
    capture(buf, function(bytes, err, check_target)
      result, reason, guard, completed = bytes, err, check_target, true
    end, valid)
    write(f.path, png)
    uv.fs_lstat = function(path)
      if path == f.dir and stat_error then
        if stat_error == 'ENOENT' then assert(delete(f.dir, 'rf') == 0) end
        return nil, stat_error .. ': fixture', stat_error
      end
      return lstat(path)
    end
    vim.fn.delete = function(path, flags)
      if path == f.dir and delete_error then return -1 end
      return delete(path, flags)
    end
    f.finish({ code = 0, signal = 0 })
    assert(vim.wait(1000, function() return completed end))
    uv.fs_lstat, vim.fn.delete = lstat, delete
  end
  run('ENOENT')
  check(result == png and guard and guard() and not reason and #warnings == 0, 'missing directory blocked review or warned')
  run('EACCES')
  check(result == nil and guard == nil and reason, 'lstat failure let a capture reach review')
  check(#warnings == 1 and warnings[1]:find('EACCES', 1, true) and warnings[1]:find(f.dir, 1, true),
    'lstat failure did not identify the cleanup error and directory')
  run(nil, true)
  check(result == nil and guard == nil and reason, 'delete failure let a capture reach review')
  check(#warnings == 1 and warnings[1]:find(f.dir, 1, true) and lstat(f.path), 'delete failure did not warn of the remaining file')
end)

it('discards stale Darwin captures without reading their PNG', function()
  local buf = registered_capture('Darwin')
  local f = mac_fixture()
  local allowed, accessed, completed, result, guard = true, false, false
  capture(buf, function(bytes, _, check_target)
    result, guard, completed = bytes, check_target, true
  end, function() return allowed end)
  write(f.path, png)
  uv.fs_lstat = function(path)
    if path == f.path then accessed = true end
    return lstat(path)
  end
  allowed = false
  f.finish({ code = 0, signal = 0 })
  assert(vim.wait(1000, function() return completed end))
  check(not accessed, 'stale same-buffer capture attempted to read the PNG')
  check(result == nil and guard == nil and not lstat(f.dir), 'stale capture reached review or left its directory')
end)

it('ignores a queued Darwin timeout during and after successful review', function()
  local buf = registered_capture('Darwin')
  local f = mac_fixture()
  local queued, closed, calls, approved, guard
  vim.defer_fn = function(fn)
    queued = fn
    return { close = function() closed = true end }
  end
  calls = 0
  capture(buf, function(bytes, _, check_target)
    calls = calls + 1
    if bytes then
      guard = check_target
      queued()
      approved = guard()
    end
  end, valid)
  write(f.path, png)
  f.finish({ code = 0, signal = 0 })
  assert(vim.wait(1000, function() return approved ~= nil end))
  check(closed and calls == 1, 'queued timeout completed capture again')
  check(approved and guard(), 'queued timeout invalidated successful capture approval')
end)

it('registers the selected region with the real core consent path', function()
  package.loaded['straps.images'] = previous
  local state = require('straps.state')
  local provider = require('straps.provider')
  local destination, confirm = provider.image_destination, vim.fn.confirm
  finally(function() provider.image_destination, vim.fn.confirm = destination, confirm end)
  require('straps.desktop_capture').setup()
  local buf = vim.api.nvim_get_current_buf()
  vim.b[buf].straps_session = true
  state.append(buf, 'user', nil, 'Review fixture')
  provider.image_destination = function() return {provider = 'fixture', route = 'fixture', model = 'fixture', endpoint = 'fixture'} end
  local prompt
  vim.fn.confirm = function(text) prompt = text; return 1 end
  uv.os_uname = function() return { sysname = 'Linux' } end
  vim.env.WAYLAND_DISPLAY = 'fixture'
  vim.fn.exepath = function(name) return "/bin/" .. name end
  vim.system = function(argv, opts, finish)
    vim.schedule(function() opts.stdout(nil, argv[1] == '/bin/slurp' and '-3,2 1x1' or png); finish({code = 0}) end)
    return {kill = function() end}
  end
  vim.cmd.StrapsCaptureRegion()
  vim.wait(1000, function() return prompt ~= nil end)
  check(prompt and prompt:find('-3,2 1x1', 1, true), 'core confirmation lacked selected geometry')
  check(state.last_user_text(buf) == 'Review fixture', 'cancelled consent changed request')
  local f = mac_fixture()
  prompt = nil
  vim.cmd.StrapsCaptureRegion()
  write(f.path, png)
  vim.api.nvim_exec_autocmds('VimLeavePre', { modeline = false })
  check(f.killed == 9 and not uv.fs_lstat(f.dir), 'shutdown did not cancel the pending capture')
  f.finish({ code = 0, signal = 0 })
  vim.wait(50, function() return prompt ~= nil end)
  check(prompt == nil and state.last_user_text(buf) == 'Review fixture', 'late shutdown callback reviewed or changed the request')

  local warnings = {}
  vim.api.nvim_echo = function(chunks) warnings[#warnings + 1] = chunks[1][1] end
  vim.fn.delete = function(path, flags)
    if path == f.dir then return -1 end
    return delete(path, flags)
  end
  f.killed = nil
  vim.cmd.StrapsCaptureRegion()
  write(f.path, png)
  vim.api.nvim_exec_autocmds('VimLeavePre', { modeline = false })
  check(f.killed == 9 and #warnings == 1 and warnings[1]:find(f.dir, 1, true) and lstat(f.path),
    'shutdown cleanup failure did not warn before exiting')
  f.finish({ code = 0, signal = 0 })
  check(vim.wait(1000, function() return #warnings == 2 end) and prompt == nil,
    'late callback after failed shutdown cleanup did not warn or opened a review')
  vim.fn.delete = delete
end)
after_each(function()
  vim.system, vim.fn.exepath, vim.env.WAYLAND_DISPLAY = system, exe, wayland
  uv.os_uname, uv.os_tmpdir, vim.defer_fn = uname, tmpdir, defer
  uv.fs_lstat, vim.fn.delete, vim.api.nvim_echo = lstat, delete, echo
  package.loaded['straps.images'] = previous
end)
