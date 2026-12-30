local uv, api = vim.uv, vim.api
local M = {}
local memory, revisions = {}, setmetatable({}, { __mode = "k" })
local limit = 4 * 1024 * 1024
local ffi = require("ffi")
ffi.cdef("int flock(int fd, int operation);")

local function session(buf)
  local path = buf
  if type(buf) == "number" then
    assert(buf > 0 and api.nvim_buf_is_valid(buf))
    path = api.nvim_buf_get_name(buf)
    if vim.bo[buf].buftype ~= "" or path == "" or require("straps.state").has_uri_scheme(path) then return buf end
  end
  assert(path:sub(1, 1) == "/" and not path:find("\0", 1, true))
  local _, complete = require("straps.state").path_links(path)
  assert(complete)
  return vim.fn.sha256(require("straps.state").path_key(path))
end

local function stat(path)
  local st, _, code = uv.fs_lstat(path)
  assert(st or code == "ENOENT")
  return st
end

local function directory(path, create, private)
  local st = stat(path)
  if not st and not create then return end
  if not st then
    uv.fs_mkdir(path, 448)
    st = assert(stat(path))
  end
  assert(st.type == "directory" and st.uid == uv.getuid())
  assert(bit.band(st.mode, 511) == 448 or (not private and bit.band(st.mode, 18) == 0))
  return st
end

local function same(a, b)
  return a.dev == b.dev and a.ino == b.ino and a.mode == b.mode and a.uid == b.uid and a.nlink == b.nlink
end

local function opened(path, st, fn)
  local fd = assert(uv.fs_open(path, bit.bor(uv.constants.O_RDONLY, uv.constants.O_NONBLOCK, uv.constants.O_NOFOLLOW or 0), 0))
  local ok, result = pcall(function()
    assert(same(st, assert(uv.fs_fstat(fd))))
    return fn(fd)
  end)
  assert(uv.fs_close(fd))
  assert(ok)
  return result
end

local function read(path, max)
  local st = stat(path)
  if not st then return end
  assert(st.type == "file" and st.uid == uv.getuid() and st.nlink == 1 and bit.band(st.mode, 511) == 384 and st.size <= max)
  return opened(path, st, function(fd)
    local bytes = assert(uv.fs_read(fd, st.size + 1, 0))
    assert(#bytes == st.size and vim.deep_equal(st.ctime, assert(uv.fs_fstat(fd)).ctime) and same(st, stat(path)))
    return bytes
  end)
end

local function write(path, bytes, before_commit)
  local fd, tmp = uv.fs_mkstemp(path .. ".XXXXXX")
  assert(fd)
  local ok = pcall(function()
    assert(uv.fs_fchmod(fd, 384))
    assert(uv.fs_write(fd, bytes, 0) == #bytes)
    assert(uv.fs_fsync(fd))
    assert(uv.fs_close(fd))
    fd = nil
    if before_commit then
      before_commit()
      assert(uv.fs_rename(tmp, path))
    else
      assert(uv.fs_link(tmp, path))
      assert(uv.fs_unlink(tmp))
    end
  end)
  if fd then uv.fs_close(fd) end
  if not ok then uv.fs_unlink(tmp); error("snapshot write failed") end
end

local function hex(value, length)
  return type(value) == "string" and #value == length and value:match("^[0-9a-f]+$")
end

local fields = { id = true, digest = true, bytes = true, width = true, height = true, media_type = true, receipt = true,
  origin = true, call_id = true, dest = true, retired = true, filename = true, block = true, excised = true }

local function validate(records)
  assert(vim.islist(records))
  local by_id = {}
  for _, r in ipairs(records) do
    for field in pairs(r) do assert(fields[field]) end
    assert(hex(r.id, 32) and not by_id[r.id] and hex(r.digest, 64))
    assert(r.bytes > 0 and r.bytes <= limit and r.bytes % 1 == 0)
    assert(r.width > 0 and r.height > 0 and (r.media_type == "image/png" or r.media_type == "image/jpeg" or r.media_type == "image/webp"))
    assert(type(r.receipt) == "string" and type(r.origin) == "string" and type(r.dest) == "table")
    assert(r.origin == "user" or r.origin == "tool")
    assert(r.block == nil or (r.block > 0 and r.block % 1 == 0))
    assert(r.excised == nil or type(r.excised) == "boolean")
    assert(r.filename == nil or type(r.filename) == "string")
    assert(r.call_id == nil or type(r.call_id) == "string")
    assert(r.retired == nil or type(r.retired) == "boolean")
    by_id[r.id] = r
  end
  return by_id
end

local function load(key, dir)
  local db = { key = key, dir = dir, records = {}, blobs = {} }
  if dir then
    db.path = dir .. "/index.json"
    db.version = read(db.path, limit)
    if db.version then db.records = vim.json.decode(db.version) end
  elseif memory[key] then
    db = vim.deepcopy(memory[key])
  end
  db.by_id = validate(db.records)
  return db
end

local function access(buf, create, fn, purge)
  local key = session(buf)
  if type(key) == "number" then return fn(load(key)) end
  local data = vim.fn.stdpath("data")
  if create then vim.fn.mkdir(data, "p", 448) end
  local parent, root = data .. "/straps", data .. "/straps/attachments"
  if not directory(parent, create) then return fn(load(key)) end
  local st = directory(root, create, true)
  if not st then return fn(load(key)) end
  return opened(root, st, function(fd)
    assert(ffi.C.flock(fd, 6) == 0 and same(st, stat(root)))
    local dir = root .. "/" .. key
    local path = directory(dir, create, true) and dir or nil
    if purge then return fn({ key = key, dir = path }) end
    return fn(load(key, path))
  end)
end

local function operation(create, fn, purge)
  return function(buf, ...)
    local args = { ... }
    local ok, value = pcall(access, buf, create, function(db) return fn(db, unpack(args)) end, purge)
    if not ok then error("attachment store changed or unavailable", 0) end
    return value
  end
end

local function save(db, records)
  validate(records)
  if db.dir then
    local bytes = vim.json.encode(records)
    assert(#bytes <= limit)
    write(db.path, bytes, function() assert(read(db.path, limit) == db.version) end)
    db.version = bytes
  else
    assert(type(db.key) == "number")
    if not memory[db.key] then
      local key = db.key
      api.nvim_create_autocmd("BufWipeout", { buffer = key, once = true, callback = function() memory[key] = nil end })
    end
    db.version = (db.version or 0) + 1
    memory[db.key] = { key = db.key, records = vim.deepcopy(records), blobs = db.blobs, version = db.version }
  end
end

M.list = operation(false, function(db)
  revisions[db.records] = { key = db.key, version = db.version }
  return db.records
end)

local function check_revision(db, records)
  local observed = assert(revisions[records])
  assert(observed.key == db.key and observed.version == db.version)
  return observed
end

local function add(db, record, raw)
  validate({ record })
  assert(not db.by_id[record.id])
  if record.retired and not raw then
    table.insert(db.records, record)
    return save(db, db.records)
  end
  assert(#raw == record.bytes)
  local digest, created = record.digest
  if db.dir then
    local path = db.dir .. "/" .. digest
    local existing = read(path, limit)
    if existing then assert(existing == raw) else write(path, raw); created = path end
  else
    assert(not db.blobs[digest] or db.blobs[digest] == raw)
    db.blobs[digest] = raw
  end
  table.insert(db.records, record)
  local ok, err = pcall(save, db, db.records)
  if not ok then
    if created then assert(uv.fs_unlink(created)) end
    error(err, 0)
  end
end

M.add = operation(true, add)

M.copy = operation(true, function(db, destination, record, raw)
  local observed = check_revision(db, destination)
  add(db, record, raw)
  observed.version = db.version
end)

M.read = operation(false, function(db, record)
  local current = assert(db.by_id[record.id])
  assert(current.digest == record.digest and current.bytes == record.bytes and current.receipt == record.receipt)
  assert(current.retired == record.retired and current.origin == record.origin)
  local bytes = db.dir and read(db.dir .. "/" .. current.digest, current.bytes) or db.blobs[current.digest]
  assert(#bytes == current.bytes)
  return bytes
end)

M.replace = operation(false, function(db, records)
  check_revision(db, records)
  for _, record in ipairs(records) do
    local old = assert(db.by_id[record.id])
    assert(old.digest == record.digest and old.bytes == record.bytes)
  end
  save(db, records)
end)

local function purge(db)
  if not db.dir then
    if type(db.key) ~= "number" then return end
    db.blobs = {}
    save(db, {})
    return
  end
  local names = {}
  for name in vim.fs.dir(db.dir) do
    assert(stat(db.dir .. "/" .. name).type == "file")
    table.insert(names, name)
  end
  for _, name in ipairs(names) do assert(uv.fs_unlink(db.dir .. "/" .. name)) end
  assert(uv.fs_rmdir(db.dir))
end

M.purge = operation(false, purge, true)

M.rollback = operation(false, function(db, destination)
  check_revision(db, destination)
  purge(db)
end)

return M
