local M = {}
local api = vim.api
local callbacks = { header = {}, fold = {} }
local generations = setmetatable({}, { __mode = "v" })
local running = false

function M.add_decorator(spec)
  local entry = { header = spec.header, fold = spec.fold }
  for name, fn in pairs(entry) do
    assert(type(fn) == "function", name .. " must be a function")
  end
  for name in pairs(entry) do
    table.insert(callbacks[name], entry)
  end
  return function()
    for name in pairs(entry) do
      for i, item in ipairs(callbacks[name]) do
        if item == entry then table.remove(callbacks[name], i); break end
      end
    end
  end
end

local function list(t)
  return type(t) == "table" and getmetatable(t) == nil and vim.islist(t)
end

local function replacement(fn, info, chunks, ...)
  local result = fn(vim.deepcopy(info), vim.deepcopy(chunks), ...)
  if not list(result) or #result == 0 then return end
  local copy = {}
  for i, chunk in ipairs(result) do
    if not list(chunk) or #chunk > 2 then return end
    local text, hl = chunk[1], chunk[2]
    if type(text) ~= "string" or text:find("[%z\r\n]") then return end
    if hl ~= nil and (type(hl) ~= "string" or #hl > 200 or not hl:match("^[%w_@.%-]+$")) then return end
    copy[i] = { text, hl }
  end
  return copy
end

local function apply(name, info, chunks, ...)
  running = true
  for _, entry in ipairs(vim.list_slice(callbacks[name])) do
    local ok, result = pcall(replacement, entry[name], info, chunks, ...)
    if ok and result then chunks = result end
  end
  running = false
  return chunks
end

function M.fold(buf, blk, width, chunks)
  if running or not blk or #callbacks.fold == 0 then return chunks end
  return apply("fold", { buf = buf, row = blk.marker_lnum - 1, kind = blk.kind, attrs = blk.attrs or {}, width = width }, chunks)
end

function M.invalidate(buf)
  generations[buf] = nil
end

function M.header(buf, ns, row, blk, role, opts)
  opts.undo_restore = false
  if running or #callbacks.header == 0 then
    api.nvim_buf_set_extmark(buf, ns, row, 0, opts)
    return
  end
  local generation = generations[buf] or {}
  generations[buf] = generation
  local tick = api.nvim_buf_get_changedtick(buf)
  local info = { buf = buf, row = row, kind = blk and blk.kind or "draft", attrs = blk and blk.attrs or {}, role = role }
  local original, handle, snapshot = opts.virt_text, {}, nil
  local function details()
    return api.nvim_buf_get_extmark_by_id(buf, ns, opts.id, { details = true })
  end
  local function current()
    return generations[buf] == generation and api.nvim_buf_is_loaded(buf) and api.nvim_buf_get_changedtick(buf) == tick
      and (not opts.id or vim.deep_equal(snapshot, details()))
  end
  local function draw()
    if not current() then return false end
    opts.virt_text = apply("header", info, original, handle)
    if not current() then return false end
    opts.id = api.nvim_buf_set_extmark(buf, ns, row, 0, opts)
    snapshot = details()
    return true
  end
  function handle:redraw()
    if running or not snapshot then return false end
    local ok, drawn = pcall(draw)
    if not ok or not drawn then snapshot = nil; return false end
    return true
  end
  draw()
end

return M
