local uv = vim.uv
local M = {}

local function files(path)
  path = assert(uv.fs_realpath(path), "missing session transcript")
  assert(uv.fs_stat(path).type == "file", "not a session file")
  local dir = vim.fn.stdpath("state") .. "/straps/session-tools"
  return path .. ".tools.json", dir .. "/" .. vim.fn.sha256(path), dir
end

local function read(path)
  local st, err, code = uv.fs_lstat(path)
  if code == "ENOENT" then return nil end
  assert(st, err)
  assert(st.type == "file", "not a regular file: " .. path)
  local fd = assert(uv.fs_open(path, "r", 0))
  local bytes, why = uv.fs_read(fd, st.size + 1, 0)
  uv.fs_close(fd)
  return assert(bytes, why)
end

local function write(path, bytes)
  local fd, tmp = uv.fs_mkstemp(path .. ".XXXXXX")
  assert(fd, tmp)
  local ok, err = pcall(function()
    assert(uv.fs_write(fd, bytes, 0) == #bytes, "incomplete snapshot write")
    assert(uv.fs_fsync(fd))
    assert(uv.fs_close(fd)); fd = nil
    assert(uv.fs_rename(tmp, path))
  end)
  if fd then uv.fs_close(fd) end
  if not ok then uv.fs_unlink(tmp); error(err, 0) end
end

local function unlink(path)
  local ok, err, code = uv.fs_unlink(path)
  assert(ok or code == "ENOENT", err)
end

local function locked(path, fn)
  local side, record, dir = files(path)
  vim.fn.mkdir(dir, "p", 448)
  local ffi = require("ffi")
  ffi.cdef("int flock(int fd, int operation);")
  local fd = assert(uv.fs_open(record .. ".lock", "a", 384))
  if ffi.C.flock(fd, 6) ~= 0 then uv.fs_close(fd); error("session tools busy", 0) end
  local ok, result = pcall(fn, side, record)
  uv.fs_close(fd)
  if not ok then error(result, 0) end
  return result
end

local function validate(tools)
  assert(type(tools) == "table" and vim.islist(tools), "invalid tool list")
  local names = {}
  for _, s in ipairs(tools) do
    assert(type(s) == "table" and s.kind == "tool" and type(s.source) == "string" and type(s.name) == "string"
      and s.name:match("^tool%.[%w_%-]+$") and not names[s.name], "invalid tool definition")
    assert((s.doc == nil or type(s.doc) == "string") and (s.input_schema == nil or type(s.input_schema) == "table"), "invalid tool fields")
    local flag_error = require("straps.extension_policy").scheduling_error(s)
    assert(not flag_error, flag_error)
    for k in pairs(s) do
      assert(k == "name" or k == "source" or k == "kind" or k == "doc" or k == "input_schema" or k == "read" or k == "write", "unexpected tool field")
    end
    names[s.name] = true
  end
  return tools
end

local function snapshot(side, record)
  local bytes = read(side)
  if not bytes then return {tools = {}, trusted = false} end
  local data = vim.json.decode(bytes)
  assert(type(data) == "table" and data.version == 1 and type(data.nonce) == "string", "invalid session tool manifest")
  local revision = vim.fn.sha256(bytes)
  return {tools = validate(data.tools), revision = revision, trusted = read(record) == revision}
end

function M.rollover_record(path)
  local parent = assert(uv.fs_realpath(vim.fs.dirname(path)))
  local dir = vim.fn.stdpath("state") .. "/straps/session-tools"
  vim.fn.mkdir(dir, "p", 448)
  return dir .. "/" .. vim.fn.sha256(parent .. "/" .. vim.fs.basename(path))
end

function M.read(path)
  return snapshot(files(path))
end

function M.commit(path, revision, tools)
  return locked(path, function(side, record)
    local old = snapshot(side, record)
    assert(old.revision == revision and (not revision or old.trusted), "session tool snapshot changed or untrusted")
    local bytes = vim.json.encode({version = 1, nonce = (uv.random(16):gsub('.', function(c) return ('%02x'):format(c:byte()) end)), tools = validate(tools)})
    local digest = vim.fn.sha256(bytes)
    unlink(record)
    write(side, bytes)
    write(record, digest)
    return digest
  end)
end

function M.admit(path, revision, allow_untrusted, fn)
  return locked(path, function(side, record)
    local s = snapshot(side, record)
    assert(s.revision == revision and (s.trusted or allow_untrusted == true), "session tool approval is stale")
    if not s.trusted then write(record, revision) end
    return fn(s)
  end)
end

function M.delete(path, remove_transcript)
  return locked(path, function(side, record)
    unlink(record)
    unlink(side)
    if remove_transcript then return remove_transcript(path) end
  end)
end

return M
