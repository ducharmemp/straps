local M = {}
local uv = vim.uv
local state = require("straps.state")
local limit = 64 * 1024 * 1024
local invalid = "invalid or unsupported Straps ZIP"

local crc_table = {}
for i = 0, 255 do
  local n = i
  for _ = 1, 8 do
    n = bit.bxor(bit.rshift(n, 1), bit.band(n, 1) == 1 and 0xedb88320 or 0)
  end
  crc_table[i] = n
end

local function crc32(data)
  local n = -1
  for i = 1, #data do
    n = bit.bxor(bit.rshift(n, 8), crc_table[bit.band(bit.bxor(n, data:byte(i)), 255)])
  end
  return bit.bnot(n)
end

local function short(n)
  return string.char(n % 256, math.floor(n / 256) % 256)
end

local function long(n)
  return short(n) .. short(math.floor(n / 65536))
end

local function zip(files)
  local parts, directory, offset = {}, {}, 0
  for _, file in ipairs(files) do
    local size = long(#file.data)
    local fields = short(20) .. short(2048) .. short(0) .. short(0) .. short(33) .. long(crc32(file.data))
      .. size .. size .. short(#file.name) .. short(0)
    local header = "PK\003\004" .. fields .. file.name
    parts[#parts + 1] = header
    parts[#parts + 1] = file.data
    directory[#directory + 1] = "PK\001\002" .. short(20) .. fields .. string.rep("\0", 10) .. long(offset) .. file.name
    offset = offset + #header + #file.data
  end
  local index = table.concat(directory)
  parts[#parts + 1] = index
  parts[#parts + 1] = "PK\005\006" .. long(0) .. short(#files) .. short(#files) .. long(#index) .. long(offset) .. short(0)
  return table.concat(parts)
end

local function basename(name)
  assert(#name <= 220 and name:match("^[%w_-][%w_. -]*%.straps$"), "invalid session filename")
  return name:sub(1, -8)
end

local function unzip(data)
  local files, pos = {}, 1
  while data:sub(pos, pos + 3) == "PK\003\004" do
    assert(#files < 2 and pos + 29 <= #data, invalid)
    local a, b, c, d = data:byte(pos + 18, pos + 21)
    local size = a + 256 * (b + 256 * (c + 256 * d))
    local lo, hi = data:byte(pos + 26, pos + 27)
    local start = pos + 30 + lo + 256 * hi
    assert(start + size <= #data, invalid)
    local name = data:sub(pos + 30, start - 1)
    if #files == 0 then basename(name) else assert(name == files[1].name .. ".meta", invalid) end
    files[#files + 1] = { name = name, data = data:sub(start, start + size - 1) }
    pos = start + size
  end
  assert(files[1] and zip(files) == data, invalid)
  return files
end

local function read(path, optional)
  local stat, err, code = uv.fs_lstat(path)
  if optional and code == "ENOENT" then return end
  assert(stat, err)
  assert(stat.type == "file" and stat.size <= limit, "expected a regular file up to 64 MiB: " .. path)
  local fd = assert(uv.fs_open(path, "r", 0))
  local data, why = uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  assert(data and #data == stat.size, why or "short read: " .. path)
  return data
end

local function create(path, bytes)
  local fd = assert(uv.fs_open(path, "wx", 384))
  local count, err = uv.fs_write(fd, bytes, 0)
  local closed, why = uv.fs_close(fd)
  if count ~= #bytes or not closed then
    uv.fs_unlink(path)
    error(err or why or "short write: " .. path)
  end
end

local function available(base, extension)
  for i = 0, 9999 do
    local suffix = (i == 0 and "" or "-" .. i) .. extension
    local excess = math.max(0, #vim.fn.fnamemodify(base, ":t") + #suffix - 220)
    local path = base:sub(1, #base - excess) .. suffix
    local free = true
    for _, suffix in ipairs(extension == ".zip" and { "" } or { "", ".meta", ".tools.json" }) do
      if uv.fs_lstat(path .. suffix) or vim.fn.bufnr(path .. suffix) ~= -1 then free = false; break end
    end
    if free then return path end
  end
  error("no free filename for " .. base)
end

function M.export(buf, path)
  local source = vim.api.nvim_buf_get_name(buf)
  assert(vim.b[buf].straps_session and vim.bo[buf].buftype == "", "export requires a saved session")
  local name = vim.fn.fnamemodify(source, ":t")
  basename(name)
  local files = { { name = name, data = read(source) } }
  local raw = read(state.session_meta_path(source), true)
  if raw then
    local ok, meta = pcall(vim.json.decode, raw)
    assert(ok and type(meta) == "table" and not vim.islist(meta), "invalid session metadata")
    if meta.codex_session_id ~= nil then
      meta.codex_session_id = nil
      raw = next(meta) and vim.json.encode(meta) or "{}"
    end
    files[2] = { name = name .. ".meta", data = raw }
  end
  local data = zip(files)
  assert(#data <= limit, "ZIP exceeds 64 MiB")
  if not path or path == "" then
    path = available(vim.fn.getcwd() .. os.date("/straps-%Y%m%d-%H%M%S"), ".zip")
  end
  create(path, data)
  return path
end

function M.import(path)
  local files = unzip(read(path))
  local dir = assert(state.session_dir(), "session directory unavailable")
  local dest = available(dir .. "/" .. basename(files[1].name), ".straps")
  create(dest, files[1].data)
  if files[2] then
    local ok, err = pcall(create, dest .. ".meta", files[2].data)
    if not ok then uv.fs_unlink(dest); error(err) end
  end
  return dest
end

M._zip = zip
return M
