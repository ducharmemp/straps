local M = {}
local buffers = {}
local state = require('straps.state')

local function truncate(s, keep)
  for i = #s.records, keep + 1, -1 do s.records[i] = nil end
  s.version = s.version + 1
end

function M.clear(buf)
  local s = buffers[buf]
  if s then
    truncate(s, 0)
    s.route, s.rows = nil, 0
  end
end

function M.watch(buf)
  if buffers[buf] then return buffers[buf] end
  local s = { records = {}, rows = 0, version = 0 }
  if not vim.api.nvim_buf_attach(buf, false, {
    on_lines = function(_, _, _, first)
      if first > s.rows + 1 then return end
      local keep = #s.records
      while keep > 0 do
        local rows = s.records[keep].rows
        if first > rows + 1 then break end
        if first >= rows then
          local tail = vim.api.nvim_buf_get_lines(buf, rows, rows + 2, false)
          if not tail[1] or tail[1] == '%%[straps:draft]%%' or (tail[1] == '' and tail[2] and state.match_marker(tail[2])) then break end
        end
        keep = keep - 1
      end
      if keep < #s.records or first < s.rows then
        truncate(s, keep)
        s.rows = math.max(first, keep > 0 and s.records[keep].rows or 0)
      end
    end,
    on_reload = function() M.clear(buf) end,
    on_detach = function() M.clear(buf); buffers[buf] = nil end,
  }) then return end
  buffers[buf] = s
  return s
end

local function encode(v)
  if type(v) ~= 'table' then return vim.json.encode(v) end
  local parts = {}
  if vim.islist(v) then
    for i, item in ipairs(v) do parts[i] = encode(item) end
    return '[' .. table.concat(parts, ',') .. ']'
  end
  local keys = vim.tbl_keys(v)
  table.sort(keys)
  for i, key in ipairs(keys) do parts[i] = vim.json.encode(key) .. ':' .. encode(v[key]) end
  return '{' .. table.concat(parts, ',') .. '}'
end

M.encode = encode

local function digests(messages, visit)
  local digest = ''
  for i, message in ipairs(messages) do
    digest = vim.fn.sha256(digest .. encode(message.role))
    for j, part in ipairs(message.content) do
      digest = vim.fn.sha256(digest .. encode(part))
      visit(i, j, digest)
    end
  end
  return digest
end

function M.prepare(s, route, req, rows)
  if s.route and not vim.deep_equal(route, s.route) then truncate(s, 0) end
  local entries, keep = {}, 0
  if #s.records > 0 then
    digests(req.messages, function(i, j, digest)
      local r = s.records[keep + 1]
      if r and r.index == i and r.count == j and r.digest == digest then
        entries[i] = entries[i] or {}
        vim.list_extend(entries[i], r.insertions)
        keep = keep + 1
      end
    end)
    if keep < #s.records then truncate(s, keep) end
  end
  s.route, s.rows = route, rows
  return entries, s.version
end

function M.snapshot(buf, route, messages)
  local s = buffers[buf]
  if not s or not vim.deep_equal(s.route, route) then return {}, false end
  local copy = vim.deepcopy(s)
  local entries, version = M.prepare(copy, route, { messages = messages }, s.rows)
  return entries, version == s.version
end
function M.replay_bytes(buf, route, replacements)
  local s = buffers[buf]
  local total = 0
  if s and vim.deep_equal(s.route, route) then
    for _, record in ipairs(s.records) do
      if not replacements[record.index] then total = total + record.bytes end
    end
  end
  return total
end

function M.commit(s, version, buf, req, visible, insertions)
  if buffers[buf] ~= s or s.version ~= version then return end
  local rows = state.transcript_end(buf)
  if not insertions then s.rows = rows; return end
  local live = state.parse(buf).messages
  local newest = table.remove(live)
  state.pair_tool_uses(live)
  live[#live + 1] = newest
  local n = #req.messages
  local merged = req.messages[n] and req.messages[n].role == 'assistant'
  local target = merged and n or n + 1
  local offset = merged and #req.messages[n].content or 0
  if #live ~= target or live[target].role ~= 'assistant' or #live[target].content ~= offset + #visible then return end
  for i = 1, target - 1 do if not vim.deep_equal(live[i], req.messages[i]) then return end end
  for i = 1, offset do if not vim.deep_equal(live[n].content[i], req.messages[n].content[i]) then return end end
  for i, part in ipairs(visible) do if not vim.deep_equal(live[target].content[offset + i], part) then return end end
  for _, insertion in ipairs(insertions) do insertion.before = offset + insertion.before end
  local bytes = 0
  for _, insertion in ipairs(insertions) do bytes = bytes + #vim.json.encode(insertion.item) + 1 end
  s.records[#s.records + 1] = { index = target, count = #live[target].content, rows = rows, bytes = bytes,
    digest = digests(live, function() end), insertions = insertions }
  s.rows = rows
end

return M
