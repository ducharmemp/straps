local M = {}
local requests = setmetatable({}, { __mode = "k" })
local memory = require('straps.buffer_reasoning')

function M.bind(run, ctx, req, transcript_system, rows)
  local state = run.reasoning or { native = {} }
  run.reasoning = state
  requests[req] = { run = run, state = state, owner = ctx.await, system = transcript_system, rows = rows, tick = vim.api.nvim_buf_get_changedtick(ctx.bufnr) }
end

function M.release(req)
  requests[req] = nil
end

local function binding(ctx, req)
  local b = requests[req]
  if b and ctx and ctx.await == b.owner and not b.run.cancelled and not b.run.done
    and not ctx.context_isolated and not ctx.context_prepare and not ctx.context_summary then return b end
end

local function forget(s)
  s.native, s.prefix, s.route = {}, nil, nil
end

local function continues(prefix, messages, commentary, guard)
  if commentary then return type(guard) == 'function' and vim.deep_equal(prefix, messages) end
  if #messages ~= #prefix + 1 then return false end
  for i, m in ipairs(prefix) do
    if not vim.deep_equal(m, messages[i]) then return false end
  end
  local assistant, results = prefix[#prefix], messages[#messages]
  if results.role ~= 'user' or type(results.content) ~= 'table' then return false end
  local ids = {}
  for _, part in ipairs(assistant.content) do
    if part.type == 'tool_use' then ids[#ids + 1] = part.id end
  end
  if #ids == 0 or #results.content ~= #ids then return false end
  local seen = {}
  for i, part in ipairs(results.content) do
    if part.type ~= 'tool_result' or part.tool_use_id ~= ids[i] or seen[ids[i]] then return false end
    seen[ids[i]] = true
  end
  return true
end

function M.replay_bytes(buf, s, prepared, messages, system, commentary)
  local route = prepared.replay_route
  local replacements = {}
  if s and s.prefix and s.system == system and vim.deep_equal(s.route, route)
    and (not s.memory or s.memory.version == s.version) and continues(s.prefix, messages, s.commentary, commentary) then
    replacements = s.native
  end
  local bytes = memory.replay_bytes(buf, route, replacements)
  for i, native in pairs(replacements) do
    local starts = prepared.input_starts
    local ordinary = starts and vim.list_slice(prepared.body.input, starts[i], (starts[i + 1] or (#prepared.body.input + 1)) - 1)
      or prepared.body.messages[i].content
    bytes = bytes + #vim.json.encode(native) - #vim.json.encode(ordinary)
  end
  return bytes
end

function M.retained(ctx, req, route)
  local b = binding(ctx, req)
  if not b or not b.rows then return {} end
  if b.tick ~= vim.api.nvim_buf_get_changedtick(ctx.bufnr) then
    b.memory, b.version = nil, nil
    return {}
  end
  local s = memory.watch(ctx.bufnr)
  if not s then return {} end
  local entries, version = memory.prepare(s, route, req, b.rows)
  b.memory, b.version = s, version
  if b.state.memory and (b.state.memory ~= s or b.state.version ~= version) then forget(b.state) end
  return entries
end

function M.exclude_buffer(ctx, req)
  local b = binding(ctx, req)
  if b and b.rows then
    memory.clear(ctx.bufnr)
    if b.state.route and b.state.route.provider == 'openai' then forget(b.state) end
  end
end

function M.exclude(ctx, req)
  local b = binding(ctx, req)
  if b then
    memory.clear(ctx.bufnr)
    forget(b.state)
    b.memory, b.version = nil, nil
  end
end

function M.stage(ctx, req, visible, insertions)
  local b = binding(ctx, req)
  if b and b.memory then
    b.run.reasoning_commit = function()
      memory.commit(b.memory, b.version, ctx.bufnr, req, visible, insertions)
    end
  end
end

function M.lookup(ctx, req, route)
  local b = binding(ctx, req)
  if not b then return {} end
  local s = b.state
  if s.prefix and (s.system ~= b.system or not vim.deep_equal(route, s.route) or not continues(s.prefix, req.messages, s.commentary, ctx.phase_guard)
    or b.tick ~= vim.api.nvim_buf_get_changedtick(ctx.bufnr)) then forget(s) end
  return vim.deepcopy(s.native)
end

local function transcript_content(visible)
  local texts, blocks = {}, {}
  for _, part in ipairs(visible) do
    if part.type == 'text' then texts[#texts + 1] = part.text end
    if part.type == 'tool_use' then
      blocks[#blocks + 1] = { type = part.type, id = part.id, name = part.name, input = vim.deepcopy(part.input) }
    end
  end
  local lines = vim.split(table.concat(texts), '\n', { plain = true })
  local first, last = 1, #lines
  while first <= last and lines[first]:match('^%s*$') do first = first + 1 end
  while last >= first and lines[last]:match('^%s*$') do last = last - 1 end
  if last >= first then table.insert(blocks, 1, { type = 'text', text = table.concat(lines, '\n', first, last) }) end
  return blocks
end

function M.save(ctx, req, route, visible, native, assistant_prefix, commentary)
  local b = binding(ctx, req)
  if not b or (route.provider == 'openai' and b.rows and (not b.memory or b.memory.version ~= b.version)) then return end
  local s = b.state
  s.prefix = vim.deepcopy(req.messages)
  if assistant_prefix then
    local last = s.prefix[#s.prefix]
    if type(last.content) ~= 'table' then last.content = { { type = 'text', text = last.content } } end
    vim.list_extend(last.content, vim.deepcopy(visible))
    native = vim.list_extend(assistant_prefix, native)
  else
    s.prefix[#s.prefix + 1] = { role = 'assistant', content = route.provider == 'openai' and vim.deepcopy(visible) or transcript_content(visible) }
  end
  s.native[#s.prefix] = vim.deepcopy(native)
  s.route, s.system, s.commentary = vim.deepcopy(route), b.system, commentary
  s.memory, s.version = b.memory, b.version
end

return M
