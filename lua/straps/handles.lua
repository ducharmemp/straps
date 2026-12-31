local M = {}

M.limits = {
  capture_bytes = 16 * 1024 * 1024,
  session_bytes = 64 * 1024 * 1024,
  handles = 32,
  destinations = 8,
  diff_bytes = 4 * 1024 * 1024,
  diff_lines = 200000,
  timeout_ms = 120000,
}

M.source_bytes = 200

local stores = {}

function M.store(bufnr)
  local s = stores[bufnr]
  if s then return s end
  s = { handles = {}, used = 0, reserved = 0, count = 0, next = 0 }
  stores[bufnr] = s
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_create_autocmd({ "BufUnload", "BufWipeout", "BufDelete" }, {
      buffer = bufnr,
      once = true,
      callback = function() if stores[bufnr] == s then stores[bufnr] = nil end end,
    })
  end
  return s
end

function M.usage(bufnr)
  local s = stores[bufnr]
  if not s then return { bytes = 0, handles = 0, reserved = 0 } end
  return { bytes = s.used, handles = s.count, reserved = s.reserved }
end

function M.list(ctx)
  if type(ctx) ~= "table" or type(ctx.bufnr) ~= "number" or ctx.bufnr <= 0 then error("handles: requires a session", 0) end
  local s = stores[ctx.bufnr]
  local entries = {}
  for id, h in pairs(s and s.handles or {}) do
    local entry = { handle = id, source = h.source, temporary = h.ephemeral or false }
    for stream, data in pairs(h.streams) do entry[stream .. "_bytes"] = #data end
    entries[#entries + 1] = entry
  end
  local function number(entry) return tonumber(entry.handle:match("%d+$")) end
  table.sort(entries, function(a, b) return number(a) < number(b) end)
  return {
    handles = entries,
    bytes = s and s.used or 0,
    bytes_limit = M.limits.session_bytes,
    count = #entries,
    count_limit = M.limits.handles,
  }
end

function M.drop(s, id)
  local h = s.handles[id]
  if not h then return false end
  s.handles[id] = nil
  s.used = s.used - h.bytes
  s.count = s.count - 1
  return true
end

function M.limit_reached(tool)
  return ("capture limit reached (%d handles); release one with %s{release=...}"):format(M.limits.handles, tool or "capture")
end

function M.publish(s, name, streams, meta)
  local bytes = 0
  for _, data in pairs(streams) do bytes = bytes + #data end
  if bytes > M.limits.capture_bytes then return nil, ("capture exceeds the capture limit (%d bytes)"):format(M.limits.capture_bytes) end
  local evict, freed = {}, 0
  if meta.ephemeral then
    for id, h in pairs(s.handles) do
      if h.ephemeral then
        evict[#evict + 1] = id
        freed = freed + h.bytes
      end
    end
  end
  if s.count - #evict >= M.limits.handles then
    return nil, M.limit_reached(meta.tool)
  end
  if s.used - freed + s.reserved + bytes > M.limits.session_bytes then
    return nil, ("session capture quota exceeded (%d of %d bytes in use or reserved)"):format(s.used + s.reserved, M.limits.session_bytes)
  end
  for _, id in ipairs(evict) do M.drop(s, id) end
  s.next = s.next + 1
  local id = name .. ":" .. s.next
  s.handles[id] = { streams = streams, bytes = bytes, ephemeral = meta.ephemeral, source = require("straps.state").utf8_cut(meta.source, M.source_bytes) }
  s.used = s.used + bytes
  s.count = s.count + 1
  return id
end

function M.convert(s, id, name)
  local h = s.handles[id]
  s.next = s.next + 1
  local converted = name .. ":" .. s.next
  s.handles[id], s.handles[converted] = nil, h
  h.ephemeral = nil
  return converted
end

function M.lookup(bufnr, ref)
  if type(ref) ~= "string" then return nil, "from must be a handle string" end
  local id, stream = ref:match("^([^/]+)/(.+)$")
  id = id or ref
  local s = stores[bufnr]
  local h = s and s.handles[id]
  if not h then return nil, "no capture " .. id .. " in this session" end
  if not stream then
    for _, candidate in ipairs({ "stdout", "content", "result", "output", "error", "stderr" }) do
      if h.streams[candidate] then stream = candidate break end
    end
  end
  local data = stream and h.streams[stream]
  if not data then
    local names = vim.tbl_keys(h.streams)
    table.sort(names)
    local problem = stream and "has no stream " .. stream or "has no default stream"
    return nil, ("capture %s %s; its streams are %s"):format(id, problem, table.concat(names, ", "))
  end
  return data, id .. "/" .. stream, id, stream
end

function M.reserve(s, ctx, slot)
  if slot and s.count >= M.limits.handles then return nil, M.limit_reached() end
  local room = M.limits.session_bytes - s.used - s.reserved
  local cap = math.min(M.limits.capture_bytes, room)
  if cap <= 0 then return nil end
  s.reserved = s.reserved + cap
  if slot then s.count = s.count + 1 end
  local held = true
  local function free()
    if not held then return end
    s.reserved = s.reserved - cap
    if slot then s.count = s.count - 1 end
    held = false
  end
  local forget = ctx.on_cancel and ctx.on_cancel(free, true)
  return cap, function()
    if forget then forget() end
    free()
  end
end

function M.keep_diagnostic(s, streams, tool)
  local id = M.publish(s, "pipe", streams, { ephemeral = true, source = tool .. " diagnostics" })
  if not id then return "" end
  local parts = {}
  for name, data in pairs(streams) do
    parts[#parts + 1] = ("%s/%s (%d bytes)"):format(id, name, #data)
  end
  table.sort(parts)
  return "; diagnostics kept as " .. table.concat(parts, ", ")
end

function M.release(s, handle, tool)
  if handle == "all" then
    for id in pairs(s.handles) do M.drop(s, id) end
  elseif not M.drop(s, handle) then
    error(tool .. ": no capture " .. tostring(handle) .. " in this session", 0)
  end
  return { released = handle }
end

function M.handle_name(input, tool)
  local name = input.name or tool
  if type(name) ~= "string" or not name:match("^[%w_%-%.]+$") then error(tool .. ": name must match [A-Za-z0-9_.-]+", 0) end
  if name == "pipe" then error(tool .. ": the name pipe is reserved for pipe results and diagnostics", 0) end
  return name
end

return M
