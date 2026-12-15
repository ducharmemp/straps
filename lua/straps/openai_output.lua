local M = {}
local state = require('straps.state')
local Stream = {}
Stream.__index = Stream

function M.phase(value)
  if value == 'commentary' or value == 'final_answer' or value == vim.NIL then return value end
end

function M.new()
  return setmetatable({ items = {}, ids = {}, calls = {} }, Stream)
end

local function index(value)
  assert(type(value) == 'number' and value >= 0 and value % 1 == 0)
  return value
end

local function identify(slot, key, value)
  if value == nil then return end
  assert(slot[key] == nil or slot[key] == value)
  slot[key] = value
end

function Stream:slot(i, id, kind)
  i = index(i)
  local slot = self.items[i] or { parts = {}, before_calls = not self.call_started }
  self.items[i] = slot
  if kind == 'function_call' then self.call_started = true end
  if id ~= nil then
    assert(type(id) == 'string' and id ~= '')
    identify(self.ids, id, i)
    identify(slot, 'id', id)
  end
  identify(slot, 'type', kind)
  return slot
end

local function update(slot, value, delta, done)
  if value == nil then return end
  assert(type(value) == 'string')
  local previous = slot.value or ''
  local next_value = delta and previous .. value or value
  assert(next_value:sub(1, #previous) == previous and (not slot.closed or previous == next_value))
  slot.value, slot.closed = next_value, done or slot.closed
end

local function part(slot, i, kind)
  i = index(i)
  local p = slot.parts[i] or {}
  slot.parts[i] = p
  identify(p, 'type', kind)
  return p
end

local function read_part(slot, i, p, done)
  assert(type(p) == 'table' and type(p.type) == 'string')
  local entry = part(slot, i, p.type)
  if p.type == 'output_text' then update(entry, p.text, false, done)
  elseif p.type == 'refusal' then update(entry, p.refusal, false, done) end
end

function Stream:item(i, item, done)
  assert(type(item) == 'table' and type(item.type) == 'string')
  local s = self:slot(i, item.id, item.type)
  if done then
    s.snapshot = item
    if item.status ~= nil and item.status ~= 'completed' then s.incomplete = true end
    s.done = not s.incomplete
  end
  if item.type == 'function_call' then
    identify(s, 'call_id', item.call_id)
    if item.call_id ~= nil then identify(self.calls, item.call_id, i) end
    identify(s, 'name', item.name)
    update(s, item.arguments, false, done)
  elseif item.type == 'message' then
    identify(s, 'phase', item.phase)
    identify(s, 'role', item.role)
    if item.content ~= nil then
      assert(type(item.content) == 'table' and vim.islist(item.content))
      for j, p in ipairs(item.content) do read_part(s, j - 1, p, done) end
      if done then for j in pairs(s.parts) do assert(j < #item.content) end end
    end
  end
end

function Stream:event(ev)
  local t = ev.type
  assert(type(t) == 'string')
  local i = ev.output_index
  if i == nil then i = (ev.item_id and self.ids[ev.item_id]) or 0 end
  if t == 'response.output_item.added' or t == 'response.output_item.done' then
    self:slot(i, ev.item_id)
    self:item(i, ev.item, t == 'response.output_item.done')
  elseif t == 'response.function_call_arguments.delta' or t == 'response.function_call_arguments.done' then
    local s = self:slot(i, ev.item_id, 'function_call')
    identify(s, 'name', ev.name)
    identify(s, 'call_id', ev.call_id)
    local delta = t == 'response.function_call_arguments.delta'
    update(s, delta and ev.delta or ev.arguments, delta, not delta)
  elseif t == 'response.content_part.added' or t == 'response.content_part.done' then
    read_part(self:slot(i, ev.item_id, 'message'), ev.content_index or 0, ev.part, t == 'response.content_part.done')
  elseif t == 'response.output_text.delta' or t == 'response.output_text.done' or t == 'response.refusal.delta' or t == 'response.refusal.done' then
    local s = self:slot(i, ev.item_id, 'message')
    local delta, kind = t:match('%.delta$') ~= nil, t:match('^response%.([^.]+)%.')
    local value = delta and ev.delta or kind == 'output_text' and ev.text or ev.refusal
    assert(type(value) == 'string')
    update(part(s, ev.content_index or 0, kind), value, delta, not delta)
    if delta then return value, i, M.phase(s.phase), s.before_calls end
  elseif t:match('^response%.reasoning_') or t == 'response.output_text.annotation.added' then
    self:slot(i, ev.item_id, t == 'response.output_text.annotation.added' and 'message' or 'reasoning')
  elseif not (t == 'response.created' or t == 'response.queued' or t == 'response.in_progress'
    or t == 'response.completed' or t == 'response.done' or t == 'response.incomplete') then self.unknown = true end
end

local function ordered(map)
  local keys = vim.tbl_keys(map)
  table.sort(keys)
  return keys
end

function Stream:visible()
  local blocks, safe, encrypted, tools, complete = {}, not self.unknown, false, 0, true
  local snapshots, replay, calls, produced = {}, not self.unknown, {}, {}
  for n, i in ipairs(ordered(self.items)) do
    local s = self.items[i]
    local recorded = i == n - 1 and s.done and s.snapshot ~= nil
    replay, safe = replay and recorded, safe and recorded
    snapshots[n] = s.snapshot
    if s.incomplete then complete = false end
    if s.type == 'function_call' then
      safe = false
      if not s.done then complete = false
      else
        assert(type(s.call_id) == 'string' and s.call_id:find('%S') and not calls[s.call_id])
        assert(type(s.name) == 'string' and s.name:find('%S') and type(s.value) == 'string' and s.value:match('^%s*{'))
        local args = vim.json.decode(s.value)
        assert(type(args) == 'table' and not vim.islist(args))
        calls[s.call_id], tools = true, tools + 1
        blocks[#blocks + 1] = { type = 'tool_use', id = s.call_id, name = s.name, input = args }
        produced[n] = true
        replay = replay and s.snapshot.call_id == s.call_id and s.snapshot.name == s.name and s.snapshot.arguments == s.value
      end
    elseif s.type == 'message' then
      local texts = {}
      safe = safe and s.phase == 'commentary' and (s.role == nil or s.role == 'assistant') and type(s.snapshot.content) == 'table'
      replay = replay and s.snapshot.role == 'assistant' and s.snapshot.phase == s.phase and type(s.snapshot.content) == 'table'
      for _, j in ipairs(ordered(s.parts)) do
        local p = s.parts[j]
        if p.type == 'refusal' then self.refused = true end
        if p.type ~= 'output_text' then safe = false end
        if (p.type == 'output_text' or p.type == 'refusal') and type(p.value) == 'string' then
          texts[#texts + 1] = p.value
          local native = replay and s.snapshot.content[j + 1]
          replay = replay and native and (native.text or native.refusal) == p.value
        else replay, safe = false, false end
      end
      local text = table.concat(texts)
      if state.has_visible_text(text) then
        blocks[#blocks + 1] = { type = 'text', phase = M.phase(s.phase), text = text, output_index = i }
        produced[n] = true
      else
        safe = false
      end
      replay = replay and #texts > 0 and (s.phase == nil or M.phase(s.phase) ~= nil)
    elseif s.type == 'reasoning' then
      replay = replay and type(s.snapshot.encrypted_content) == 'string' and s.snapshot.encrypted_content ~= ''
      encrypted = true
    else safe, replay = false, false end
  end
  return blocks, safe and #blocks > 0, tools, complete, replay and snapshots, encrypted, produced
end

function Stream:finish(reason, complete, output, private_request)
  if output ~= nil then
    assert(type(output) == 'table' and vim.islist(output))
    for n, item in ipairs(output) do
      local previous = self.items[n - 1]
      self:item(n - 1, item, complete or item.status ~= nil or (previous and previous.done))
    end
    for i in pairs(self.items) do assert(i < #output) end
  end
  local blocks, safe, tools, closed, snapshots, encrypted, produced = self:visible()
  complete = complete == true and closed
  local insertions
  if complete and snapshots and encrypted and #blocks > 0 then
    insertions = {}
    local before = 1
    for n, item in ipairs(snapshots) do
      if item.type == 'reasoning' then insertions[#insertions + 1] = { before = before, item = item }
      elseif produced[n] then before = before + 1 end
    end
  end
  return { ok = true, content = blocks, stop_reason = tools > 0 and 'tool_use' or reason, complete = complete, refused = self.refused, insertions = insertions,
    progress_only = complete and safe or nil, native = complete and (tools > 0 or safe) and (encrypted or private_request) and snapshots
      or nil }
end

return M
