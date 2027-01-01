local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.rtp:prepend(root)
package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
require('straps').setup({ session_dir = vim.fn.tempname(), provider = 'claudecode', claudecode_model = 'fixture',
  claudecode_models = { { id = 'fixture', context = 32000 } }, gzip = false })
local registry, state, loop = require('straps.registry'), require('straps.state'), require('straps.loop')
local delegation, management = require('straps.delegation'), require('straps.context_management')
local buf, ctx, backend, requests
local function check(label, actual, expected)
  assert(vim.deep_equal(actual, expected), label .. ': ' .. vim.inspect(actual))
end

before_each(function()
  buf = state.new_session()
  state.append_text(buf, 'Run the fixture')
  ctx = { bufnr = buf, cancelled = function() return false end }
  backend, requests = package.loaded['straps.claudecode'], {}
  package.loaded['straps.claudecode'] = { request = function(req, context)
    requests[#requests + 1] = { messages = req.messages, prepare = context.context_prepare, observe = context.rollover_observe }
    if #requests == 1 then
      return { complete = true, stop_reason = 'tool_use', content = { { type = 'tool_use', name = 'fixture', id = 'a', input = {} } } }
    end
    return { complete = true, stop_reason = 'end_turn', content = { { type = 'text', text = 'finished' } } }
  end }
end)

after_each(function()
  package.loaded['straps.claudecode'] = backend
  vim.api.nvim_buf_delete(buf, { force = true })
end)

it('rejects a claudecode child before resolving the parent', function()
  local route, calls = delegation.resolve_route, 0
  delegation.resolve_route = function() calls = calls + 1 end
  local facts, why = delegation.targets('spawn', buf, { provider = 'claudecode' })
  delegation.resolve_route = route
  check('override', { facts, why, calls }, { nil, 'spawn: claudecode does not support delegation', 0 })
  for _, tool in ipairs({ 'spawn', 'fanout' }) do
    local names = registry.get('tool.' .. tool).input_schema.properties.provider.enum
    check(tool, names, { 'anthropic', 'openai', 'llamacpp' })
  end
end)

it('rejects a claudecode parent even with an HTTP child', function()
  local facts, why = delegation.targets('spawn', buf, { provider = 'openai' })
  check('parent', { facts, why }, { nil, 'spawn: claudecode does not support delegation' })
end)

it('rejects explicit and inferred claudecode auxiliary requests', function()
  local requests_api = require('straps.model_request')
  local previous = registry.set_active_scope(buf)
  finally(function() registry.set_active_scope(previous) end)
  for _, opts in ipairs({ { provider = 'claudecode' }, {} }) do
    local expected = 'Model request unavailable: failed check: claudecode does not support auxiliary requests'
    local ok, why = pcall(requests_api.infer_route, ctx, opts)
    check('infer ' .. tostring(opts.provider), { ok, why }, { false, expected })
    ok, why = pcall(requests_api.prepare, ctx, function() return opts end)
    check('review ' .. tostring(opts.provider), { ok, why }, { false, expected })
  end
end)

it('refuses context management before preparing a request or changing the transcript', function()
  vim.b[buf].straps_context_management = { enabled = true, input_limit = 32000 }
  local before = vim.api.nvim_buf_get_changedtick(buf)
  for _, name in ipairs({ 'preview', 'apply', 'boundary', 'capture_recovery' }) do
    local ok, why = pcall(management[name], buf, ctx)
    check(name, { ok, tostring(why):match('claudecode.*') }, { false, 'claudecode does not support context management' })
  end
  check('unchanged', vim.api.nvim_buf_get_changedtick(buf), before)
  loop.start(buf)
  vim.wait(2000, function() return not loop.running(buf) end)
  check('no requests', #requests, 0)
end)

it('runs a named session with a context limit through a tool reply without rollover', function()
  registry.define({ name = 'tool.fixture', kind = 'tool', capability = 'agent_tool', source = "return function() return 'fixture output' end" })
  registry.define({ name = 'hook.confirm', kind = 'hook', source = 'return function() return true end' })
  check('named', vim.api.nvim_buf_get_name(buf) ~= '' and vim.bo[buf].buftype == '', true)
  check('eligible', not not require('straps.rollover').eligible(buf), false)
  loop.start(buf)
  check('finished', vim.wait(2000, function() return not loop.running(buf) end), true)
  check('requests', #requests, 2)
  for i, req in ipairs(requests) do check('rollover ' .. i, { req.prepare, req.observe }, {}) end
  local messages = requests[2].messages
  local reply = messages[#messages].content[1]
  check('tool reply', { reply.type, reply.tool_use_id, reply.content }, { 'tool_result', 'a', 'fixture output' })
end)
