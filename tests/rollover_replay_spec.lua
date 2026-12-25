local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.rtp:prepend(root)
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
require('straps').setup({ provider = 'openai', openai_model = 'test', session_dir = vim.fn.tempname(), max_tokens = 4096,
  openai_models = { { id = 'test', context = 36096 } } })
local registry, state, loop = require('straps.registry'), require('straps.state'), require('straps.loop')
registry.define({ name = 'fn.openai_api_key', kind = 'fn', source = [[return function() return 'key', 'codex', 'A' end]] })
registry.define({ name = 'fn.system_prompt', kind = 'fn', source = [[return function() return 'fixture' end]] })
registry.define({ name = 'fn.build_tools', kind = 'fn', source = [[return function() return {} end]] })
local function check(label, actual, expected)
  if vim.env.STRAPS_REPLAY_BREAK == label then expected = 'counterfactual' end
  assert(vim.deep_equal(actual, expected), label .. ': ' .. vim.inspect(actual):sub(1, 300))
end
local system = vim.system
after_each(function() vim.system = system end)

it('keeps Codex cache identity and retained reasoning for the summary alone', function()
  local buf, requests = state.new_session(), {}
  require('straps.ui').show_session(buf, 'none')
  local private = { type = 'reasoning', encrypted_content = 'opaque-private' }
  vim.system = function(cmd, opts, done)
    if cmd[1] ~= vim.fn.exepath('curl') then return system(cmd, opts, done) end
    requests[#requests + 1] = vim.json.decode(opts.stdin)
    local n = #requests
    local output = { { type = 'message', phase = 'final_answer', role = 'assistant', content = {
      { type = 'output_text', text = n == 1 and 'answer' or 'done' } } } }
    if n == 1 then table.insert(output, 1, private) end
    local event = { type = 'response.completed', response = { status = 'completed', output = output, usage = { input_tokens = 29000, output_tokens = 10 } } }
    vim.schedule(function()
      opts.stdout(nil, 'data: ' .. vim.json.encode(event) .. '\n\n')
      done({ code = 0, stderr = 'STRAPS_HTTP_STATUS:200\n' })
    end)
    return { kill = function() end }
  end
  for _, question in ipairs({ 'one', 'two' }) do
    vim.api.nvim_buf_set_lines(buf, state.draft_row(buf) + 1, -1, false, { question })
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'mx', false)
    check(question, vim.wait(4000, function() return not loop.running(buf) end), true)
  end
  check('count', #requests, 3)
  local first, summary, successor = unpack(requests)
  check('key', type(first.prompt_cache_key), 'string')
  check('same', summary.prompt_cache_key, first.prompt_cache_key)
  check('prefix', summary.input[1], first.input[1])
  check('reasoning', summary.input[2], private)
  check('last', summary.input[#summary.input - 1].content, 'two')
  check('instruction', summary.input[#summary.input].content:find('Write a historical handoff', 1, true), 1)
  local key = successor.prompt_cache_key
  check('fresh', type(key) == 'string' and key ~= '' and key ~= first.prompt_cache_key, true)
  check('private', vim.json.encode(successor):find('opaque-private', 1, true), nil)
end)

it('uses the tool continuation before appending the summary instruction', function()
  local reasoning = require('straps.turn_reasoning')
  local route = { provider = 'anthropic', model = 'test' }
  local prefix = { { role = 'assistant', content = { { type = 'tool_use', id = 'call' } } } }
  local messages = { prefix[1], { role = 'user', content = { { type = 'tool_result', tool_use_id = 'call' } } } }
  local s = { prefix = prefix, native = { { { type = 'thinking', signature = 'original' } } }, route = route }
  local replay = reasoning.snapshot(0, s, route, messages)
  messages[3] = { role = 'user', content = 'write a summary' }
  local ctx = { context_summary = true, rollover_replay = replay }
  local native = reasoning.lookup(ctx, { messages = messages }, route)
  check('native', native[1][1].signature, 'original')
  replay.native[1][1].signature = 'changed'
  check('source', s.native[1][1].signature, 'original')
  check('route', pcall(reasoning.lookup, ctx, {}, { provider = 'other' }), false)
  check('unrelated', next(reasoning.snapshot(0, s, route, messages).native), nil)
end)

local function reduced_summary(change_key)
  local buf, requests = state.new_session(), {}
  local store = require('straps.rollover_store')
  local capture, call = store.capture, registry.call
  finally(function() store.capture, registry.call = capture, call end)
  store.capture = function(b) return { path = vim.api.nvim_buf_get_name(b), lines = state.transcript_lines(b) } end
  local req = { messages = { { role = 'user', content = { { type = 'text', text = 'start' } } } } }
  for i, result in ipairs({ ('a'):rep(100000), 'recent' }) do
    local id = tostring(i)
    table.insert(req.messages, { role = 'assistant', content = { { type = 'tool_use', name = 'read_file', id = id, input = {} } } })
    table.insert(req.messages, { role = 'user', content = { { type = 'tool_result', tool_use_id = id, content = result } } })
  end
  local key = 'key'
  registry.call = function(name, input, ctx, ...)
    if name == 'fn.openai_api_key' then return key, 'codex', 'A' end
    if name == 'fn.provider' and ctx.context_summary and not ctx.context_prepare and change_key then key = 'new' end
    return call(name, input, ctx, ...)
  end
  vim.system = function(cmd, opts, done)
    if cmd[1] ~= vim.fn.exepath('curl') then return system(cmd, opts, done) end
    table.insert(requests, vim.json.decode(opts.stdin))
    error('captured summary')
  end
  local ctx = { bufnr = buf, cancelled = function() return false end, await = function(start) start(function() end) end }
  local function snapshot(route)
    local item = { type = 'reasoning', encrypted_content = 'private' }
    return { route = route, native = { [4] = { item } }, retained = { [2] = { { before = 1, item = item } } } }
  end
  local _, err = pcall(require('straps.rollover').prepare, buf, ctx, req, function() return true end, nil, nil, snapshot)
  return requests, tostring(err)
end

it('omits native and retained reasoning when Codex summarizes reduced tool output', function()
  local requests, err = reduced_summary(false)
  check('dispatch', requests[1] and #requests or err, 1)
  local input = requests[1].input
  check('omission', input[3].output, '[straps] Tool output omitted for rollover.')
  check('no-replay', vim.json.encode(input):find('private', 1, true), nil)
end)

it('rejects a new Codex credential for the same account after preparing a reduced summary', function()
  local requests, err = reduced_summary(true)
  check('no-curl', #requests, 0)
  check('credential', err:find('rollover: reasoning route changed', 1, true) ~= nil, true)
end)

it('rejects a credential change before a progress summary', function()
  local buf, requests = state.new_session(), 0
  require('straps.ui').show_session(buf, 'none')
  local store = require('straps.rollover_store')
  local capture = store.capture
  finally(function() store.capture = capture end)
  store.capture = function(b) return { path = vim.api.nvim_buf_get_name(b), lines = state.transcript_lines(b) } end
  vim.system = function(cmd, opts, done)
    if cmd[1] ~= vim.fn.exepath('curl') then return system(cmd, opts, done) end
    requests = requests + 1
    local event = { type = 'response.completed', response = { status = 'completed', usage = { input_tokens = 29000 }, output = {
      { type = 'message', role = 'assistant', phase = 'commentary', content = { { type = 'output_text', text = 'progress' } } },
    } } }
    vim.schedule(function()
      registry.define({ name = 'fn.openai_api_key', kind = 'fn', source = [[return function() return 'new', 'codex', 'A' end]] })
      opts.stdout(nil, 'data: ' .. vim.json.encode(event) .. '\n\n')
      done({ code = 0, stderr = 'STRAPS_HTTP_STATUS:200\n' })
    end)
    return { kill = function() end }
  end
  vim.api.nvim_buf_set_lines(buf, state.draft_row(buf) + 1, -1, false, { 'start' })
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'mx', false)
  check('stop', vim.wait(4000, function() return not loop.running(buf) end), true)
  check('blocked', requests, 1)
  local text = table.concat(state.transcript_lines(buf), '\n')
  check('guard', text:find('rollover: continuation route changed', 1, true) ~= nil, true)
end)
