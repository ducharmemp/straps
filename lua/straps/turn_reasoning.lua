local M = {}
local requests = setmetatable({}, { __mode = "k" })

function M.bind(run, ctx, req, transcript_system)
  local state = run.reasoning or { native = {} }
  run.reasoning = state
  requests[req] = { run = run, state = state, owner = ctx.await, system = transcript_system, tick = vim.api.nvim_buf_get_changedtick(ctx.bufnr) }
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

local function continues(prefix, messages)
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

function M.lookup(ctx, req, route)
  local b = binding(ctx, req)
  if not b then return {} end
  local s = b.state
  if s.prefix and (s.system ~= b.system or not vim.deep_equal(route, s.route) or not continues(s.prefix, req.messages)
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

function M.save(ctx, req, route, visible, native)
  local b = binding(ctx, req)
  if not b then return end
  local s = b.state
  s.prefix = vim.deepcopy(req.messages)
  s.prefix[#s.prefix + 1] = { role = 'assistant', content = transcript_content(visible) }
  s.native[#s.prefix] = vim.deepcopy(native)
  s.route, s.system = vim.deepcopy(route), b.system
end

return M
