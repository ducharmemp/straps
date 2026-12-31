local uv = vim.uv
local ffi = require("ffi")
ffi.cdef("int flock(int fd, int operation);")
local M = {}
local Journal, Ticket = {}, {}
Journal.__index, Ticket.__index = Journal, Ticket

local function sorted(t)
  local keys = vim.tbl_keys(t)
  table.sort(keys)
  return keys
end

local function encode(value)
  if type(value) == "number" then return string.format("%.17g", value) end
  if type(value) ~= "table" then return vim.json.encode(value) end
  local parts = {}
  if vim.islist(value) then
    for i, item in ipairs(value) do parts[i] = encode(item) end
    return "[" .. table.concat(parts, ",") .. "]"
  end
  for _, key in ipairs(sorted(value)) do parts[#parts + 1] = vim.json.encode(key) .. ":" .. encode(value[key]) end
  return "{" .. table.concat(parts, ",") .. "}"
end

function M.hash(value)
  return vim.fn.sha256(encode(value))
end

function M.key(leaf, extra)
  return M.hash({ scope = leaf.scope, name = leaf.name, kind = leaf.kind, input = leaf.input, extra = extra })
end

local function full_name(leaf)
  return encode({ leaf.scope, leaf.name })
end

local function file_hash(path)
  local state = require("straps.state")
  local buf = state.find_buf(path)
  if buf and vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified then return vim.fn.sha256(state.live_bytes(buf)) end
  local stat, err, code = uv.fs_stat(path)
  if code == "ENOENT" then return "missing" end
  assert(stat, err)
  if stat.type ~= "file" then return stat.type end
  local file = assert(io.open(path, "rb"))
  local bytes, why = file:read("*a")
  file:close()
  assert(bytes, why)
  return vim.fn.sha256(bytes)
end

local function append(j, row)
  assert(j.fd and not j.broken, "workflow journal unavailable")
  local bytes = vim.json.encode(row) .. "\n"
  j.broken = true
  assert(uv.fs_write(j.fd, bytes, -1) == #bytes, "incomplete workflow journal write")
  assert(uv.fs_fsync(j.fd))
  j.broken = false
end

local function observe(j, row)
  if row.status == "invalidate" then
    for _, prior in pairs(j.latest) do
      for path in pairs(prior.files) do
        if row.paths[path] then prior.done = nil end
      end
    end
    return
  end
  local name = full_name(row)
  if row.status == "started" then
    j.latest[name] = { start = row, files = {} }
    j.serial = row.attempt
  end
  local prior = assert(j.latest[name], "missing workflow step start")
  assert(prior.start.attempt == row.attempt, "invalid workflow attempt")
  if row.status == "file" then
    prior.files[row.path] = true
    j.hashes[row.path] = row.hash
    if row.write then
      j.writes[name] = j.writes[name] or {}
      j.writes[name][row.path] = true
    end
  elseif row.status == "done" then
    prior.done = row
  end
  j.tokens = j.tokens + (row.tokens or 0)
end

local function load_journal(j)
  local size = assert(uv.fs_fstat(j.fd)).size
  if size == 0 then return end
  local data = assert(uv.fs_read(j.fd, size, 0))
  assert(#data == size, "incomplete workflow journal read")
  local offset = 0
  while offset < size do
    local newline = data:find("\n", offset + 1, true)
    if not newline then break end
    observe(j, vim.json.decode(data:sub(offset + 1, newline - 1)))
    offset = newline
  end
  if offset < size then assert(uv.fs_ftruncate(j.fd, offset)) end
end

local function check_files(j)
  local changed = {}
  for path, hash in pairs(j.hashes) do
    if file_hash(path) ~= hash then changed[path] = true end
  end
  if not next(changed) then return end
  local question = "Files changed since the workflow recorded them:\n" .. table.concat(sorted(changed), "\n")
  local choice = j.ask(question, { "Continue", "Rerun from the first step that used a changed file", "Cancel" })
  if choice == 1 then return end
  if choice ~= 2 then error("workflow cancelled", 0) end
  local row = { status = "invalidate", paths = changed }
  append(j, row)
  observe(j, row)
end

local function private_file(path, flags)
  local stat = uv.fs_lstat(path)
  assert(not stat or (stat.type == "file" and stat.nlink == 1), "expected a private file: " .. path)
  return assert(uv.fs_open(path, flags, 384))
end

local function lock(j, dir)
  j.lock = private_file(dir .. "/lock", "a+")
  if ffi.C.flock(j.lock, 6) ~= 0 then error("workflow already running: " .. j.id, 0) end
  local stat = table.concat(vim.fn.readfile("/proc/self/stat"), "\n")
  local fields = vim.split(assert(stat:match("^.*%) (.*)")), " ", { plain = true })
  local owner = vim.json.encode({ pid = uv.os_getpid(), start = assert(tonumber(fields[20])) }) .. "\n"
  assert(uv.fs_ftruncate(j.lock, 0))
  assert(uv.fs_write(j.lock, owner, 0) == #owner, "incomplete workflow lock write")
  assert(uv.fs_fsync(j.lock))
end

function Journal:close()
  if self.fd then uv.fs_close(self.fd); self.fd = nil end
  if self.lock then uv.fs_close(self.lock); self.lock = nil end
end

function M.open(resume, ask, on_open)
  local id = resume or vim.fn.sha256(uv.random(32))
  assert(type(id) == "string" and id:match("^[a-f0-9]+$") and #id == 64, "invalid workflow id")
  local root = vim.fn.stdpath("state") .. "/straps/workflows"
  local dir = root .. "/" .. id
  if not resume then
    vim.fn.mkdir(root, "p", 448)
    assert(uv.fs_mkdir(dir, 448))
  end
  local stat = uv.fs_lstat(dir)
  assert(stat and stat.type == "directory", "unknown workflow id: " .. id)
  local j = setmetatable({
    id = id, path = dir .. "/journal.jsonl", ask = ask, tokens = 0, serial = 0, latest = {}, writes = {}, hashes = {},
    seen = {}, chains = { ["[]"] = "" }, groups = {},
  }, Journal)
  local ok, err = pcall(function()
    lock(j, dir)
    if resume then assert(uv.fs_lstat(j.path), "missing workflow journal") end
    j.fd = private_file(j.path, "a+")
    if on_open then on_open(j) end
    load_journal(j)
    check_files(j)
  end)
  if not ok then j:close(); error(err, 0) end
  return j
end

local function claim(j, leaf)
  local name = full_name(leaf)
  if j.seen[name] then error("duplicate step name: " .. name, 0) end
  j.seen[name] = true
  return name
end

local function start(j, leaf, name, key, before, can_write)
  local prior = j.latest[name]
  if prior and prior.done and prior.start.key == key and prior.start.before == before then
    return setmetatable({ reused = true, value = prior.done.value, attempt = prior.start.attempt }, Ticket)
  end
  if j.before_start then j.before_start() end
  if prior and can_write then
    local paths = sorted(j.writes[name] or {})
    local files = #paths == 0 and "No writes recorded." or "Files written through Straps:\n" .. table.concat(paths, "\n")
    if j.ask("Rerun " .. name .. "?\n" .. files, { "Rerun", "Cancel" }) ~= 1 then error("workflow cancelled", 0) end
  end
  j.serial = j.serial + 1
  local t = setmetatable({ journal = j, reused = false, attempt = j.serial, name = leaf.name, scope = leaf.scope }, Ticket)
  t:record("started", { key = key, before = before, kind = leaf.kind })
  return t
end

function Journal:begin(leaf, can_write, extra)
  local scope = encode(leaf.scope)
  local before = assert(self.chains[scope], "unknown workflow scope")
  local t = start(self, leaf, claim(self, leaf), M.key(leaf, extra), before, can_write)
  self.chains[scope] = M.hash({ before, t.attempt })
  return t
end

function Journal:barrier(leaf)
  local scope, name = encode(leaf.scope), full_name(leaf)
  if leaf.kind == "begin" then
    claim(self, leaf)
    local before = assert(self.chains[scope], "unknown workflow scope")
    local items = {}
    for _, id in ipairs(leaf.input.ids) do
      local child = vim.list_extend(vim.list_slice(leaf.scope), { { name = leaf.name, id = id } })
      local path = encode(child)
      assert(not items[id], "duplicate workflow item id")
      items[id], self.chains[path] = path, before
    end
    local t = start(self, leaf, name, M.hash({ name, sorted(items) }), before, false)
    self.groups[name] = { ticket = t, items = items }
    return
  end
  local group = assert(self.groups[name], "missing step.each start")
  local results = {}
  for _, id in ipairs(sorted(group.items)) do
    local path = group.items[id]
    results[#results + 1] = { id, self.chains[path] }
    self.chains[path] = nil
  end
  local t = group.ticket
  if not t.reused then t:finish(nil, false, 0) end
  self.chains[scope] = M.hash({ self.chains[scope], t.attempt, results })
  self.groups[name] = nil
end

function Ticket:record(status, row)
  row.status, row.attempt, row.scope, row.name = status, self.attempt, self.scope, self.name
  append(self.journal, row)
  self.journal.tokens = self.journal.tokens + (row.tokens or 0)
end

function Ticket:file(path, write)
  path = vim.fn.fnamemodify(path, ":p")
  self:record("file", { path = path, write = write, hash = file_hash(path) })
end

function Ticket:timeout()
  if self.timed_out then return end
  self:record("failed", { reason = "timeout" })
  self.timed_out = true
end

function Ticket:finish(value, failed, tokens)
  local status = self.timed_out and "settled" or failed and "failed" or "done"
  self:record(status, { value = value, tokens = tokens })
end

return M
