local M = {}
local api, uv = vim.api, vim.uv
local sessions = {}
local limit = require("straps.png").MAX_BYTES

local function file_worker(path, store, maximum, expected)
  local uv, ffi = vim.uv, require("ffi")
  ffi.cdef("int openat(int dirfd, const char *path, int flags, ...);")
  local function identity(st)
    return ("%.0f:%.0f"):format(st.dev, st.ino)
  end
  local function version(st)
    assert(st.type == "file" and st.nlink == 1 and st.size > 0 and st.size <= maximum)
    return table.concat({ identity(st), st.size, st.mtime.sec, st.mtime.nsec, st.ctime.sec, st.ctime.nsec }, ":")
  end
  local fd
  local function read()
    local flags = ({ Linux = { 131072, 65536, 524288 }, OSX = { 256, 1048576, 16777216 } })[ffi.os]
    local nofollow = bit.bor(flags[1], flags[3], uv.constants.O_NONBLOCK, uv.constants.O_RDONLY)
    local original = version(assert(uv.fs_lstat(path)))
    local private, _, code = uv.fs_stat(store)
    assert(private or code == "ENOENT")
    local function walk()
      fd = assert(uv.fs_open("/", "r", 0))
      for part, slash in path:gmatch("([^/]+)(/?)") do
        local child = ffi.C.openat(fd, part, slash == "/" and bit.bor(nofollow, flags[2]) or nofollow)
        uv.fs_close(fd)
        fd = nil
        assert(child >= 0)
        fd = child
        if private then assert(identity(uv.fs_fstat(fd)) ~= identity(private)) end
      end
      return version(uv.fs_fstat(fd))
    end
    local stamp = walk()
    assert(original == stamp)
    if not expected then return stamp end
    assert(stamp == expected)
    local size = uv.fs_fstat(fd).size
    local raw = assert(uv.fs_read(fd, math.min(size, maximum) + 1, 0))
    assert(#raw == size and version(uv.fs_fstat(fd)) == stamp)
    uv.fs_close(fd)
    fd = nil
    assert(walk() == stamp)
    return raw
  end
  local ok, result = pcall(read)
  if fd then uv.fs_close(fd) end
  if ok then return result end
  return false
end

local function session(ctx)
  local buf = ctx.bufnr
  assert(buf > 0 and api.nvim_buf_is_loaded(buf) and not ctx.cancelled(), "Image request stopped")
  if not sessions[buf] then
    sessions[buf] = {}
    api.nvim_create_autocmd("BufUnload", { buffer = buf, once = true, callback = function() sessions[buf] = nil end })
  end
  return sessions[buf]
end

local function file(ctx, path, stamp)
  local store = vim.fn.stdpath("data") .. "/straps/attachments"
  local result = ctx.await(function(done)
    local work = uv.new_work(file_worker, done)
    assert(work:queue(path, store, limit, stamp))
  end)
  assert(result, "Image file changed or failed safety checks")
  return result
end

local function label(text)
  assert(type(text) == "string" and text ~= "" and #text <= 4096 and not text:find("%z"), "Invalid image label")
  return (text:gsub("[\\%c\128-\255]", function(c) return ("\\x%02X"):format(c:byte()) end))
end

local function consent(ctx, dest, source, directory)
  local spec = require("straps.relay").spec("Attach image", "", "Cancel", "Attach")
  local lines = {
    ("Session #%d. File sessions save a private copy on disk. Scratch sessions keep it in memory."):format(ctx.bufnr),
    "Straps can send the image with each request until you release it.",
    ("Destination: %s / %s / %s (%s)"):format(label(dest.provider), label(dest.model), label(dest.route), label(dest.endpoint)),
    "Account fingerprint: " .. label(dest.account_identity):sub(1, 12), source,
  }
  if directory then
    lines[#lines + 1] = "File allows future versions of this path without asking until the session buffer unloads."
    lines[#lines + 1] = "Directory extends that permission to all files directly in " .. label(directory)
    spec.choices[3] = { index = 3, key = "f", label = "File" }
    spec.choices[4] = { index = 4, key = "d", label = "Directory" }
  end
  spec.preview = table.concat(lines, "\n")
  local function present()
    local buttons = directory and "&Cancel\n&Attach\n&File\n&Directory" or "&Cancel\n&Attach"
    return require("straps.attention").prompt(ctx, "permission", vim.fn.confirm, spec.preview, buttons, 1)
  end
  local choice = require("straps.dock").confirm(ctx, present, spec)
  assert(choice == 2 or (directory and (choice == 3 or choice == 4)), "Image permission denied")
  return choice
end

local function absolute(path)
  label(path)
  if path:sub(1, 2) == "~/" then path = uv.os_homedir() .. path:sub(2) end
  if path:sub(1, 1) ~= "/" then path = vim.fn.getcwd(-1, -1) .. "/" .. path end
  assert(#path <= 4096 and not path:find("/%.%./") and not path:find("/%.%.$") and not path:find("/$"), "Invalid image path")
  return vim.fs.normalize(path, { expand_env = false })
end

function M.acquire(ctx, source, dest)
  local grants, target = session(ctx), vim.deepcopy(dest)
  local function check()
    assert(session(ctx) == grants and vim.deep_equal(dest, target), "Image request changed")
  end
  if source.path == nil then
    local raw, name = source.bytes, source.filename
    assert(type(raw) == "string" and #raw > 0 and #raw <= limit, "Invalid image size")
    consent(ctx, target, ("Producer image: %s (%d bytes)"):format(label(name), #raw))
    check()
    return raw, name
  end
  assert(source.bytes == nil, "Ambiguous image source")
  local path = absolute(source.path)
  local directory = vim.fs.dirname(path)
  local stamp = file(ctx, path)
  check()
  local choice
  if not vim.deep_equal(grants[path], target) and not vim.deep_equal(grants[directory .. "/"], target) then
    choice = consent(ctx, target, "File: " .. label(path), directory)
    check()
  end
  local raw = file(ctx, path, stamp)
  check()
  local function remember()
    check()
    if choice == 3 then grants[path] = target end
    if choice == 4 then grants[directory .. "/"] = target end
  end
  return raw, vim.fs.basename(path), remember
end

function M.renew(ctx, record, dest)
  local grants, target = session(ctx), vim.deepcopy(dest)
  consent(ctx, target, "Saved image: " .. label(record.filename) .. "\nReceipt: " .. label(record.receipt))
  assert(session(ctx) == grants and vim.deep_equal(dest, target), "Image request changed")
  return true
end

return M
