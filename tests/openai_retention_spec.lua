local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.rtp:prepend(root)
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
local straps = require('straps')
local loop = require('straps.loop')
local state = require('straps.state')
local registry = require('straps.registry')
straps.setup({ provider = 'openai', openai_model = 'test', session_dir = vim.fn.tempname(), gzip = false, blank_nudge_limit = 0 })
local codex_request = registry.get('fn.openai_codex_request').source
local png = vim.base64.decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPoYPgPAAKbAYjX0i0PAAAAAElFTkSuQmCC')
require('straps.images').register_command('TestRetentionImage', 'capture', function(_, done) done(png, nil, function() return true end, 'pixel') end)
local system, confirm = vim.system, vim.fn.confirm
local native_key = registry.get('fn.openai_api_key').source
local output
local logger = registry.get('fn.log').source
local confirm_hook = registry.get('hook.confirm')
local management = require('straps.context_management')
local check = management.check
local buf, bodies, wire_sizes, after_dispatch, buffers

local function key(token, source, account)
  registry.define({ name = 'fn.openai_api_key', kind = 'fn', source = ('return function() return %q, %q, %q end'):format(token, source, account or '') })
end

local function new_session()
  local b = state.new_session()
  buffers[#buffers + 1] = b
  return b
end

local function items(n)
  return {
    { type = 'reasoning', id = 'rs_' .. n, encrypted_content = 'opaque/' .. n, summary = { { type = 'summary_text', text = 'private-summary/' .. n } } },
    { type = 'message', role = 'assistant', phase = 'final_answer', id = 'msg_' .. n, content = { { type = 'output_text', text = 'answer ' .. n } } },
  }
end

before_each(function()
  key('key', 'env')
  output = items
  buffers, bodies, wire_sizes, after_dispatch = {}, {}, {}, nil
  buf = new_session()
  vim.system = function(cmd, opts, finish)
    if vim.fn.fnamemodify(cmd[1], ':t') ~= 'curl' then return system(cmd, opts, finish) end
    wire_sizes[#wire_sizes + 1] = #opts.stdin
    bodies[#bodies + 1] = vim.json.decode(opts.stdin)
    local event = { type = 'response.completed', response = { status = 'completed', output = output(#bodies) } }
    vim.schedule(function()
      if after_dispatch then after_dispatch() end
      local events = bodies[#bodies].input and { event } or {
        { type = 'content_block_start', index = 0, content_block = { type = 'text', text = '' } },
        { type = 'content_block_delta', index = 0, delta = { type = 'text_delta', text = 'other reply' } },
        { type = 'content_block_stop', index = 0 }, { type = 'message_delta', delta = { stop_reason = 'end_turn' } }, { type = 'message_stop' },
      }
      for _, e in ipairs(events) do opts.stdout(nil, 'data: ' .. vim.json.encode(e) .. '\n\n') end
      if opts.stderr then opts.stderr(nil, '\nSTRAPS_HTTP_STATUS:200\n') end
      finish({ code = 0, stderr = 'STRAPS_HTTP_STATUS:200\n' })
    end)
    return { kill = function() end }
  end
end)

after_each(function()
  vim.system = system
  management.check = check
  registry.define({ name = 'fn.log', kind = 'fn', source = logger })
  _G.retention_log = nil
  straps.config.openai_base_url = nil
  vim.fn.confirm = confirm
  registry.define({ name = 'fn.openai_codex_request', kind = 'fn', source = codex_request })
  registry.define({ name = 'hook.confirm', kind = 'hook', source = confirm_hook.source, doc = confirm_hook.doc })
  for _, name in ipairs({ 'tool.plan_noop', 'tool.retention_ping' }) do pcall(registry.remove, name) end
  for _, b in ipairs(buffers) do if vim.api.nvim_buf_is_valid(b) then vim.api.nvim_buf_delete(b, { force = true }) end end
end)

local function run(question, requests)
  state.append_text(buf, question)
  local n = #bodies
  loop.start(buf)
  assert(vim.wait(3000, function() return not loop.running(buf) end))
  assert.equals(n + (requests or 1), #bodies, table.concat(state.transcript_lines(buf), '\n'))
  assert.equals('ok', vim.b[buf].straps_run_reason, table.concat(state.transcript_lines(buf), '\n'):sub(-2000))
  return bodies[#bodies]
end

local function private_ids(body)
  local ids = {}
  for _, item in ipairs(body.input) do if item.type == 'reasoning' then ids[#ids + 1] = item.id end end
  return ids
end

it('counts encrypted replay for pressure and refuses a completed mixed-text refusal handoff', function()
  local path = vim.api.nvim_buf_get_name(buf)
  local models = straps.config.openai_models
  local limit = 300000
  straps.config.openai_models = { { id = 'test', input_limit = limit } }
  output = function(n)
    local answer = items(n)
    if n == 1 then
      local target_bytes = math.floor(limit * 0.95 * 3 / 1.3)
      answer[1].encrypted_content = 'private-pressure/' .. ('x'):rep(target_bytes - wire_sizes[1])
      return answer
    end
    answer[2].content[2] = { type = 'refusal', refusal = 'refused handoff' }
    return { answer[2] }
  end
  local ok, err = pcall(function()
    for _, text in ipairs({ 'first submission', 'second submission' }) do
      require('straps.provenance').append(buf, text)
      loop.start(buf)
      assert(vim.wait(3000, function() return not loop.running(buf) end))
    end
    assert.equals(2, #bodies)
    local input = bodies[2].input
    assert.is_truthy(input[#input].content:find('Write a historical handoff', 1, true))
    assert.is_truthy(input[2].encrypted_content:find('private-pressure/', 1, true))
    assert.matches('rollover: incomplete summary', table.concat(state.transcript_lines(buf), '\n'), 1, true)
    assert.equals(path, vim.api.nvim_buf_get_name(buf))
  end)
  straps.config.openai_models = models
  assert(ok, err)
end)
for _, route in ipairs({ 'env', 'codex' }) do
  it('replays the complete opaque output once after a new user message on ' .. route, function()
    key('key', route, 'account')
    run('one')
    local second = run('two')
    assert.equals(bodies[1].instructions, second.instructions, vim.diff(bodies[1].instructions, second.instructions))
    local prior = items(1)
    assert.same({ { role = 'user', content = 'one' }, prior[1], { role = 'assistant', phase = 'final_answer', content = 'answer 1' },
      { role = 'user', content = 'two' } }, second.input)
    local saved = table.concat(vim.fn.readfile(vim.api.nvim_buf_get_name(buf)), '\n')
    assert.matches('answer 2', saved)
    for _, marker in ipairs({ 'opaque/', 'private-summary/', 'rs_1' }) do assert.is_nil(saved:find(marker, 1, true)) end
  end)
end

for _, change in ipairs({ 'credential', 'account', 'endpoint', 'model', 'effective instructions' }) do
  it('does not replay across a change in ' .. change, function()
    local codex = change == 'account' or change == 'effective instructions'
    key('key', codex and 'codex' or 'env', 'a')
    run('one')
    assert.same({ 'rs_1' }, private_ids(run('two')))
    if change == 'credential' then key('different', 'env', 'a')
    elseif change == 'account' then key('key', 'codex', 'b')
    elseif change == 'endpoint' then straps.config.openai_base_url = 'https://other.invalid'
    elseif change == 'model' then vim.b[buf].straps_openai_model = 'different'
    else
      registry.define({ name = 'fn.openai_codex_request', kind = 'fn', source = codex_request:gsub('body.store = false', 'body.instructions = "effective replacement"; body.store = false') })
    end
    local third = run('three')
    if change == 'effective instructions' then assert.equals('effective replacement', third.instructions) end
    assert.same({}, private_ids(third))
  end)
end

for _, operation in ipairs({ 'edit', 'excise', 'excise and undo' }) do
  it('retains only entries before a user block changed by ' .. operation, function()
    local middle = ('middle '):rep(80) .. 'end'
    run('one')
    if operation == 'edit' then
      run(middle)
    else
      state.append(buf, 'user', nil, '[straps] ' .. middle)
      loop.start(buf)
      assert(vim.wait(3000, function() return not loop.running(buf) end))
      middle = '[straps] ' .. middle
    end
    assert.same({ 'rs_1', 'rs_2' }, private_ids(run('three')))
    local before = state.transcript_lines(buf)
    if operation == 'edit' then
      local line = vim.fn.index(before, middle) + 1
      assert.is_true(line > 0)
      vim.api.nvim_buf_set_lines(buf, line - 1, line, false, { 'edited' })
    else
      vim.api.nvim_buf_call(buf, function() vim.cmd('let &l:undolevels = &l:undolevels') end)
      local index
      for i, block in ipairs(state.list_blocks(buf)) do if before[block.first_lnum] == middle then index = i end end
      assert(index)
      registry.call('tool.transcript_excise', { blocks = { index }, note = 'removed' }, { bufnr = buf })
      assert.is_false(vim.deep_equal(before, state.transcript_lines(buf)))
      if operation == 'excise and undo' then
        vim.api.nvim_buf_call(buf, function() vim.cmd('silent undo') end)
        assert.same(before, state.transcript_lines(buf))
      end
    end
    assert.same({ 'rs_1' }, private_ids(run('four')))
  end)
end

for _, operation in ipairs({ 'reload', 'copy' }) do
  it('does not replay in a different loaded transcript after ' .. operation, function()
    run('first')
    assert.same({ 'rs_1' }, private_ids(run('second')))
    if operation == 'copy' then
      local lines = state.transcript_lines(buf)
      buf = new_session()
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    else
      local path = vim.api.nvim_buf_get_name(buf)
      vim.api.nvim_buf_delete(buf, { force = true, unload = true })
      vim.fn.bufload(buf)
      assert.equals(path, vim.api.nvim_buf_get_name(buf))
    end
    local third = run('third')
    assert.same({}, private_ids(third))
    assert.matches('answer 2', vim.json.encode(third.input))
  end)
end

it('replays reasoning when an earlier tool call has no result', function()
  state.append_text(buf, 'old')
  state.append(buf, 'tool_use', { id = 't9', name = 'x' }, '{"a":1}')
  state.append(buf, 'user', nil, 'more')
  state.append(buf, 'assistant', nil, 'ok')
  state.append(buf, 'user', nil, '')
  run('one')
  assert.same({ 'rs_1' }, private_ids(run('two')))
  assert.same({ 'rs_1', 'rs_2' }, private_ids(run('three')))
end)

it('withholds an encrypted response when the transcript changes before rendering', function()
  run('one')
  after_dispatch = function()
    local lines = state.transcript_lines(buf)
    local i = vim.fn.index(lines, 'two')
    assert(i >= 0)
    vim.api.nvim_buf_set_lines(buf, i, i + 1, false, { 'two edited' })
  end
  assert.same({ 'rs_1' }, private_ids(run('two')))
  after_dispatch = nil
  assert.same({ 'rs_1' }, private_ids(run('three')))
end)

for _, mode in ipairs({ 'anthropic', 'context management' }) do
  it('omits retained private items on ' .. mode, function()
    run('first')
    assert.same({ 'rs_1' }, private_ids(run('second')))
    if mode == 'anthropic' then
      registry.define({ name = 'fn.anthropic_api_key', kind = 'fn', source = [[return function() return 'key', 'env' end]] })
      vim.b[buf].straps_provider = 'anthropic'
    else
      vim.b[buf].straps_context_management = { enabled = true, mode = 'mechanical', input_limit = 200000, reserve_tokens = 1000 }
    end
    local third = run('third')
    local history = vim.json.encode(mode == 'anthropic' and third.messages or third.input)
    assert.matches('answer 2', history)
    assert.is_nil(history:find('opaque/', 1, true))
    assert.is_nil(history:find('private-summary/', 1, true))
  end)
end

it('omits private text-run items on a PNG request and the image response on a later text request', function()
  vim.env.OPENAI_API_KEY = 'test-key'
  registry.define({ name = 'fn.openai_api_key', kind = 'fn', source = native_key })
  vim.b[buf].straps_openai_model = 'gpt-5'
  vim.api.nvim_set_current_buf(buf)
  run('first')
  assert.same({ 'rs_1' }, private_ids(run('second')))
  state.append_text(buf, 'inspect image')
  vim.fn.confirm = function() return 2 end
  vim.cmd.TestRetentionImage()
  assert(vim.wait(3000, function() return not loop.running(buf) end))
  assert.equals(3, #bodies, vim.fn.execute('messages') .. '\n' .. table.concat(state.transcript_lines(buf), '\n'):sub(-400))
  assert.matches('input_image', vim.json.encode(bodies[3].input))
  assert.same({}, private_ids(bodies[3]))
  local fourth = run('fourth')
  assert.same({}, private_ids(fourth))
  assert.matches('answer 3', vim.json.encode(fourth.input))
end)

it('invalidates an insertion at the end of a retained assistant block even after undo', function()
  run('first')
  assert.same({ 'rs_1' }, private_ids(run('second')))
  local before = state.transcript_lines(buf)
  local row = vim.fn.index(before, 'answer 2') + 1
  assert.is_true(row > 0)
  vim.api.nvim_buf_call(buf, function() vim.cmd('let &l:undolevels = &l:undolevels') end)
  vim.api.nvim_buf_set_lines(buf, row, row, false, { 'extension' })
  vim.api.nvim_buf_call(buf, function() vim.cmd('silent undo') end)
  assert.same(before, state.transcript_lines(buf))
  assert.same({ 'rs_1' }, private_ids(run('third')))
end)

for _, mode in ipairs({ 'in-place change', 'replacement' }) do
  it('excludes private input and output of a Codex tool round with an input ' .. mode, function()
    key('key', 'codex', 'a')
    run('first')
    assert.same({ 'rs_1' }, private_ids(run('second')))
    registry.define({ name = 'tool.retention_ping', kind = 'tool', capability = 'read', read = true, source = [[return function() return 'pong' end]] })
    registry.define({ name = 'hook.confirm', kind = 'hook', source = [[return function() return true end]] })
    local transform = mode == 'replacement' and 'body.input = vim.deepcopy(body.input); ' or ''
    local change = 'if body.input[#body.input].content == "third" then ' .. transform .. 'body.input[1].content = "changed" end; body.store = false'
    registry.define({ name = 'fn.openai_codex_request', kind = 'fn', source = codex_request:gsub('body.store = false', change) })
    output = function(n)
      if n ~= 3 then return items(n) end
      return { items(3)[1], { type = 'function_call', call_id = 'probe', name = 'retention_ping', arguments = '{}' } }
    end
    local followup = run('third', 2)
    assert.equals('changed', bodies[3].input[1].content)
    assert.same({}, private_ids(bodies[3]))
    assert.equals('function_call_output', followup.input[#followup.input].type)
    assert.is_false(vim.tbl_contains(private_ids(followup), 'rs_3'))
    assert.is_false(vim.tbl_contains(private_ids(run('fourth')), 'rs_3'))
  end)
end

it('checks the public request once and logs the dispatched private payload size', function()
  run('first')
  local checks, logs = {}, {}
  management.check = function(prepared, ctx)
    checks[#checks + 1] = private_ids(prepared.body)
    return check(prepared, ctx)
  end
  _G.retention_log = function(ev) if ev.ev == 'request' then logs[#logs + 1] = { ev.bytes, ev.wire_bytes } end end
  registry.define({ name = 'fn.log', kind = 'fn', source = [[return function(ev) _G.retention_log(ev) end]] })
  assert.same({ 'rs_1' }, private_ids(run('second')))
  assert.same({ {} }, checks)
  assert.same({ { wire_sizes[2], wire_sizes[2] } }, logs)
end)

for _, undo in ipairs({ false, true }) do
  it('aborts before dispatch when the request logger edits the protected prefix' .. (undo and ' and undoes it' or ''), function()
    run('first')
    local changed, restored = false, false
    _G.retention_log = function(ev)
      if ev.ev ~= 'request' or changed then return end
      local before = state.transcript_lines(buf)
      local row = vim.fn.index(before, 'first')
      vim.api.nvim_buf_call(buf, function() vim.cmd('let &l:undolevels = &l:undolevels') end)
      vim.api.nvim_buf_set_lines(buf, row, row + 1, false, { 'replacement' })
      changed = true
      if undo then vim.api.nvim_buf_call(buf, function() vim.cmd('silent undo') end) end
      restored = vim.deep_equal(before, state.transcript_lines(buf))
    end
    registry.define({ name = 'fn.log', kind = 'fn', source = [[return function(ev) _G.retention_log(ev) end]] })
    registry.define({ name = 'tool.retention_ping', kind = 'tool', capability = 'read', read = true, source = [[return function() return 'pong' end]] })
    registry.define({ name = 'hook.confirm', kind = 'hook', source = [[return function() return true end]] })
    output = function(n)
      if n ~= 2 then return items(n) end
      return { items(2)[1], { type = 'function_call', call_id = 'probe', name = 'retention_ping', arguments = '{}' } }
    end
    state.append_text(buf, 'second')
    loop.start(buf)
    assert(vim.wait(3000, function() return not loop.running(buf) end))
    assert.is_true(changed)
    assert.equals(undo, restored)
    assert.equals(1, #bodies)
    assert.matches('request invalidated before dispatch', table.concat(state.transcript_lines(buf), '\n'), 1, true)
  end)
end

for _, order in ipairs({ { 'reasoning', 'blank', 'call' }, { 'blank', 'reasoning', 'call' } }) do
  it('retains reasoning before its function call when the output order is ' .. table.concat(order, ', '), function()
    registry.define({ name = 'hook.confirm', kind = 'hook', source = 'return function() return true end' })
    registry.define({ name = 'tool.plan_noop', kind = 'tool', capability = 'agent_tool', doc = 'noop',
      source = [[return function() return 'ok' end]] })
    local item = {
      reasoning = { type = 'reasoning', id = 'rs_1', encrypted_content = 'opaque/1' },
      blank = { type = 'message', role = 'assistant', phase = 'commentary', id = 'msg_ws', content = { { type = 'output_text',
        text = ' ' } } },
      call = { type = 'function_call', id = 'fc_1', call_id = 'call_1', name = 'plan_noop', arguments = '{}' },
    }
    output = function(n)
      if n == 1 then return vim.tbl_map(function(name) return item[name] end, order) end
      return items(n)
    end
    run('one', 2)
    local third = run('two')
    local text = table.concat(state.transcript_lines(buf), '\n')
    assert.same({ 'rs_1', 'rs_2' }, private_ids(third), vim.inspect(third.input) .. '\n' .. text)
    assert.same({ 'reasoning', 'function_call' }, { third.input[2].type, third.input[3].type })
  end)
end

it('retains reasoning for an answer that ends with an evidence declaration', function()
  output = function(n)
    local turn = items(n)
    if n == 1 then turn[2].content[1].text = 'answer 1\n[[straps-evidence]] {"claim":"answer 1","quote":"x"}' end
    return turn
  end
  run('one')
  local second = run('two')
  assert.same({ 'rs_1' }, private_ids(second))
end)

it('retains reasoning after its function call when the output order is message, call, reasoning', function()
  registry.define({ name = 'hook.confirm', kind = 'hook', source = 'return function() return true end' })
  registry.define({ name = 'tool.plan_noop', kind = 'tool', capability = 'agent_tool', doc = 'noop',
    source = [[return function() return 'ok' end]] })
  output = function(n)
    if n == 1 then
      return {
        { type = 'message', role = 'assistant', phase = 'commentary', id = 'msg_c', content = { { type = 'output_text',
          text = 'Zq-note' } } },
        { type = 'function_call', id = 'fc_1', call_id = 'call_1', name = 'plan_noop', arguments = '{}' },
        { type = 'reasoning', id = 'rs_1', encrypted_content = 'opaque/1' },
      }
    end
    return items(n)
  end
  run('one', 2)
  local third = run('two')
  local types = vim.tbl_map(function(entry) return entry.type or entry.role end, third.input)
  assert.same({ 'rs_1', 'rs_2' }, private_ids(third))
  assert.same({ 'assistant', 'function_call', 'reasoning' }, { types[2], types[3], types[4] }, vim.inspect(types))
end)

for _, change in ipairs({ { 'keeps', 'saved', { 'rs_1' } }, { 'drops', 'edited', {} }, { 'drops', 'given another question', {} } }) do
  it(change[1] .. ' private reasoning when the session is ' .. change[2] .. ' during the key lookup', function()
    run('first')
    _G.retention_key = function()
      if change[2] == 'edited' then vim.api.nvim_buf_set_lines(buf, 0, 0, false, { 'EDITED' }) end
      if change[2] == 'given another question' then
        local last = state.transcript_end(buf) - 1
        assert.equals('second', vim.api.nvim_buf_get_lines(buf, last, last + 1, false)[1])
        vim.api.nvim_buf_set_lines(buf, last, last + 1, false, { 'other question' })
      end
      vim.bo[buf].modified = true
      vim.api.nvim_buf_call(buf, function() vim.cmd('silent write') end)
    end
    registry.define({ name = 'fn.openai_api_key', kind = 'fn', source = "return function() _G.retention_key(); return 'key', 'env', '' end" })
    state.ensure_trailing_user(buf)
    local body = run('second')
    _G.retention_key = nil
    assert.same(change[3], private_ids(body))
  end)
end
