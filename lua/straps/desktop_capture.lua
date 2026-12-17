local M = {}
local png = require("straps.png")
local uv = vim.uv
local timeout = 60000

local function in_session(buf)
  return vim.api.nvim_buf_is_loaded(buf) and vim.api.nvim_get_current_buf() == buf
end

local function can_launch(buf, valid)
  if not in_session(buf) then return false end
  local ok, current = pcall(valid)
  return ok and current == true
end

local function read_capture(path)
  local function bounded_file(stat)
    return stat and stat.type == "file" and stat.size > 0 and stat.size <= png.MAX_BYTES
  end
  local entry = uv.fs_lstat(path)
  if not bounded_file(entry) then return end
  local fd = uv.fs_open(path, bit.bor(uv.constants.O_RDONLY, uv.constants.O_NONBLOCK), 0)
  if not fd then return end
  local stat = uv.fs_fstat(fd)
  local bytes = bounded_file(stat) and stat.dev == entry.dev and stat.ino == entry.ino and uv.fs_read(fd, png.MAX_BYTES + 1, 0)
  uv.fs_close(fd)
  if bytes and #bytes == stat.size then return bytes end
end

local function mac_region(buf, done, valid)
  local tmp = uv.os_tmpdir()
  local dir = tmp and uv.fs_mkdtemp(tmp .. "/straps-region-XXXXXX")
  if not dir then return done(nil, "Cannot create private capture directory") end
  local path = dir .. "/region.png"
  local stopped, finished, proc, timer
  local function clean()
    local entry, err, code = uv.fs_lstat(dir)
    if entry then
      local ok, result = pcall(vim.fn.delete, dir, "rf")
      if ok and result == 0 then return true end
      err = ok and "recursive deletion failed" or result
    elseif code == "ENOENT" then
      return true
    end
    local message = ("straps: Cannot remove private capture directory %s (%s). Check and remove it manually.")
      :format(vim.fn.strtrans(dir), vim.fn.strtrans(err or "cannot inspect directory"))
    vim.api.nvim_echo({ { message, "WarningMsg" } }, true, {})
    return false
  end
  local function close_timer()
    if timer then timer:close(); timer = nil end
  end
  local function cancel()
    if stopped then return end
    stopped = true
    close_timer()
    if proc then pcall(proc.kill, proc, 9); proc = nil end
    if not finished then clean() end
  end
  local function finish(result)
    proc = nil
    close_timer()
    if finished then return end
    if stopped then clean(); return end
    finished = true
    local bytes = result.code == 0 and result.signal == 0 and can_launch(buf, valid) and read_capture(path)
    if not clean() then return done(nil, "Cannot remove private capture directory") end
    if not bytes or not png.inspect(bytes) then return done(nil, "No supported desktop region captured") end
    done(bytes, nil, function() return not stopped and in_session(buf) end, "macOS desktop region")
  end
  if not can_launch(buf, valid) then
    cancel()
    return done(nil, "Capture session changed")
  end
  local ok, handle = pcall(vim.system, { "/usr/sbin/screencapture", "-i", "-s", "-x", "-t", "png", path },
    { stdin = false, stdout = false, stderr = false }, vim.schedule_wrap(finish))
  if not ok then
    cancel()
    return done(nil, "Cannot launch macOS region capture")
  end
  proc = handle
  timer = vim.defer_fn(function()
    timer = nil
    if stopped or finished then return end
    cancel()
    done(nil, "Desktop region capture timed out")
  end, timeout)
  return cancel
end

local function bounded(argv, limit, done)
  local chunks, size, failed, proc = {}, 0, false, nil
  local ok, handle = pcall(vim.system, argv, { timeout = timeout, stdin = false, stderr = false,
    stdout = function(err, data)
      if failed then return end
      if err or data and size + #data > limit then
        failed, chunks = true, {}
        if proc then pcall(proc.kill, proc, 9) end
      elseif data then
        size = size + #data
        chunks[#chunks + 1] = data
      end
    end,
  }, vim.schedule_wrap(function(result)
    if failed or result.code ~= 0 then done(nil) else done(table.concat(chunks)) end
    chunks = {}
  end))
  if not ok then done(nil); return end
  proc = handle
  return function()
    failed, chunks = true, {}
    pcall(proc.kill, proc, 9)
  end
end

local function wayland_region(bufnr, done, valid)
  local slurp, grim = vim.fn.exepath("slurp"), vim.fn.exepath("grim")
  if not vim.env.WAYLAND_DISPLAY or slurp == "" or grim == "" then
    return done(nil, "Desktop region capture requires Wayland, slurp and grim")
  end
  if not can_launch(bufnr, valid) then return done(nil, "Capture session changed") end
  local stopped, cancel
  cancel = bounded({ slurp, "-f", "%x,%y %wx%h" }, 128, function(output)
    if stopped then return end
    local geom = output and output:match("^(%-?%d+,%-?%d+ %d+x%d+)\n?$")
    local w, h
    if geom then w, h = geom:match(" (%d+)x(%d+)$"); w, h = tonumber(w), tonumber(h) end
    if not geom or w < 1 or h < 1 or w > png.MAX_SIDE or h > png.MAX_SIDE or w * h > png.MAX_PIXELS then
      return done(nil, "No supported desktop region selected")
    end
    if not can_launch(bufnr, valid) then
      return done(nil, "Capture session changed")
    end
    cancel = bounded({ grim, "-s", "1", "-g", geom, "-t", "png", "-" }, png.MAX_BYTES, function(bytes)
      if stopped then return end
      local info = bytes and png.inspect(bytes)
      if not info or info.width ~= w or info.height ~= h then return done(nil, "Region capture failed") end
      done(bytes, nil, function() return not stopped and in_session(bufnr) end, geom)
    end)
  end)
  return function() stopped = true; if cancel then cancel() end end
end

local function capture(buf, done, valid)
  if uv.os_uname().sysname == "Darwin" then return mac_region(buf, done, valid) end
  return wayland_region(buf, done, valid)
end

function M.setup()
  require("straps.images").register_command("StrapsCaptureRegion", "region", capture)
end

return M
