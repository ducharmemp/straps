local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.rtp:prepend(root)
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
require('straps').setup({ gzip = false })
local registry = require('straps.registry')
for _, provider in ipairs({ 'openai', 'anthropic' }) do
  registry.define({ name = 'fn.' .. provider .. '_api_key', kind = 'fn', source = [[return function() return 'key', 'env' end]] })
end
local function msg(phase, text)
  return { type = 'message', role = 'assistant', phase = phase, content = { { type = 'output_text', text = text } } }
end
local function call(id, args)
  return { type = 'function_call', id = id, call_id = id .. '-call', name = 'test', arguments = args }
end
local function done(items)
  return { type = 'response.completed', response = { status = 'completed', output = items } }
end
local function item(i, value)
  return { type = 'response.output_item.done', output_index = i, item = value }
end
local function delta(i, text)
  return { type = 'response.output_text.delta', output_index = i, content_index = 0, delta = text }
end
local function invoke(events, ctx, request, backend, run)
  local deltas, body = {}, nil
  ctx = ctx or {}
  ctx.emit = function(ev) deltas[#deltas + 1] = ev end
  ctx.on_cancel = function() end
  ctx.cancelled = function() return false end
  ctx.await = function(start)
    local response
    start(function(r) response = response or r end)
    assert(vim.wait(1000, function() return response ~= nil end))
    return response
  end
  if run then require('straps.turn_reasoning').bind(run, ctx, request) end
  local original = vim.system
  vim.system = function(_, opts, finish)
    body = vim.json.decode(opts.stdin)
    vim.schedule(function()
      for _, e in ipairs(events or {}) do opts.stdout(nil, 'data: ' .. vim.json.encode(e) .. '\n\n') end
      finish({ code = 0, stderr = 'STRAPS_HTTP_STATUS:200\n' })
    end)
    return { kill = function() end }
  end
  local ok, resp = pcall(registry.call, 'fn.provider_' .. (backend or 'openai'), request or { messages = {} }, ctx)
  vim.system = original
  return ok, resp, deltas, body
end

describe('Responses phase', function()
  it('orders text and calls, merges prefixes and repeated snapshots, emits live deltas', function()
    local first = msg('commentary', 'checking')
    local last = msg('final_answer', 'done')
    local tool = call('fc', '{"x":3}')
    local ok, res, emitted = invoke({ delta(2, 'do'), delta(0, 'check'), delta(0, 'ing'), item(0, first), item(1, tool), done({ first, tool, last }) })
    assert.is_true(ok)
    assert.same({ { type = 'text', text = 'checking', phase = 'commentary', output_index = 0 }, { type = 'tool_use', id = 'fc-call',
      name = 'test', input = { x = 3 } },
      { type = 'text', text = 'done', phase = 'final_answer', output_index = 2 } }, res.content)
    assert.same({ { type = 'text_delta', text = 'do', output_index = 2, content_index = 0 },
      { type = 'text_delta', text = 'check', output_index = 0, content_index = 0 },
      { type = 'text_delta', text = 'ing', output_index = 0, content_index = 0 } }, emitted)
    assert.is_nil(res.progress_only)
  end)

  it('emits the content index and defaults a missing index to zero', function()
    local a, b = delta(0, 'a'), delta(0, 'b')
    a.content_index, b.content_index = nil, 1
    local _, _, emitted = invoke({ a, b, done() })
    assert.same({ 0, 1 }, vim.tbl_map(function(e) return e.content_index end, emitted))
  end)
  it('retains explicit null, emits no phase for absent or unknown phase', function()
    local ok, res = invoke({ done({ msg(vim.NIL, 'a'), msg(nil, 'b'), msg('new-phase', 'c') }) })
    assert.is_true(ok)
    assert.same({ vim.NIL, 'absent', 'absent' }, vim.tbl_map(function(b) return b.phase or 'absent' end, res.content))
  end)

  for _, case in ipairs({
    { 'commentary', { done({ msg('commentary', ' checking\n') }) }, true },
    { 'unknown type', { done({ msg('commentary', 'text'), { type = 'new-item' } }) } },
    { 'unknown part', { done({ msg('commentary', 'text'), { type = 'message', phase = 'commentary', content = { { type = 'unknown' } } } }) } },
    { 'blank', { done({ msg('commentary', '\n ') }) } },
    { 'refusal', { done({ { type = 'message', phase = 'commentary', content = { { type = 'refusal', refusal = 'no' } } } }) } },
    { 'unphased', { done({ msg(nil, 'x') }) } },
    { 'null', { done({ msg(vim.NIL, 'x') }) } },
    { 'unknown phase', { done({ msg('planning', 'x') }) } },
    { 'incomplete', { item(0, msg('commentary', 'x')), { type = 'response.incomplete' } } },
    { 'missing output item', { item(1, msg('commentary', 'x')), done() } },
    { 'unclosed output item', { { type = 'response.output_item.added', output_index = 0, item = msg('commentary', 'x') }, done() } },
    { 'missing reasoning item', { item(0, msg('commentary', 'x')), { type = 'response.reasoning_summary_text.delta', output_index = 1 }, done() } },
  }) do
    it('sets continuation for ' .. case[1], function()
      local ok, res = invoke(case[2])
      assert.is_true(ok)
      assert.equals(case[3], res.progress_only)
    end)
  end

  for _, case in ipairs({
    { 'missing event type', { item(0, call('a', '{}')), {}, done() } },
    { 'non-string event type', { { type = 7 }, done({ call('a', '{}') }) } },
    { 'text', { delta(0, 'xyz'), done({ msg('commentary', 'abc'), call('fc', '{}') }) } },
    { 'identity', { item(0, call('a', '{}')), done({ call('b', '{}') }) } },
    { 'duplicate call', { done({ call('a', '{}'), call('a', '{}') }) } },
    { 'argument prefix', { item(0, call('a', '{"x":3}')), done({ call('a', '{"x":4}') }) } },
    { 'array arguments', { done({ call('a', '[]') }) } },
    { 'malformed JSON', { done({ call('a', '{x') }) } },
    { 'missing arguments', { done({ call('a') }) } },
    { 'missing call id', { done({ { type = 'function_call', id = 'fc', name = 'test', arguments = '{}' } }) } },
    { 'missing name', { done({ { type = 'function_call', id = 'fc', call_id = 'c', arguments = '{}' } }) } },
  }) do
    it('rejects ' .. case[1] .. ' before returning any calls', function()
      local ok, err = invoke(case[2])
      assert.is_false(ok)
      assert.matches('invalid Responses stream', err)
    end)
  end

  it('only exposes independently completed calls from an incomplete snapshot', function()
    local first, second, third = call('first', '{}'), call('second', '{}'), call('third', '{}')
    second.status = 'completed'
    local _, res = invoke({ item(0, first), { type = 'response.incomplete', response = { output = { first, second, third } } } })
    assert.same({ 'first-call', 'second-call' }, vim.tbl_map(function(b) return b.id end, res.content))
  end)

  for _, mode in ipairs({ 'guarded', 'no guard', 'restart', 'steering', 'edited prefix', 'credential change' }) do
    it('limits encrypted commentary replay: ' .. mode, function()
      local ctx, run = { bufnr = vim.api.nvim_create_buf(false, true) }, {}
      local user = { role = 'user', content = 'inspect' }
      local secret, comment, tool = { type = 'reasoning', encrypted_content = 'ciphertext' }, msg('commentary', 'working'), call('fc', '{}')
      local _, res = invoke({ done({ secret, comment }) }, ctx, { messages = { user } }, nil, run)
      local parsed = vim.tbl_map(function(part) return { type = part.type, text = part.text, phase = part.phase } end, res.content)
      local messages = { user, { role = 'assistant', content = parsed } }
      if mode ~= 'no guard' then ctx.continue_guard = function(route) return vim.deep_equal(route, res.continue_route) end end
      if mode == 'restart' then run = {} end
      if mode == 'steering' then messages[3] = { role = 'user', content = 'change direction' } end
      if mode == 'edited prefix' then user.content = 'edited' end
      local key = registry.get('fn.openai_api_key')
      if mode == 'credential change' then
        registry.define({ name = 'fn.openai_api_key', kind = 'fn', source = [[return function() return 'other', 'env' end]] })
      end
      local ok, second, _, body = invoke({ done({ tool }) }, ctx, { messages = messages }, nil, run)
      if mode == 'credential change' then
        registry.define({ name = 'fn.openai_api_key', kind = 'fn', source = key.source })
        assert.is_false(ok)
        assert.is_nil(body)
      elseif mode == 'guarded' then
        assert.same({ user, secret, comment }, body.input)
        ctx.continue_guard = nil
        messages[2].content = { parsed[1], second.content[1] }
        messages[3] = { role = 'user', content = { { type = 'tool_result', tool_use_id = 'fc-call', content = 'ok' } } }
        local _, _, _, third = invoke({ done({ msg('final_answer', 'finished') }) }, ctx, { messages = messages }, nil, run)
        assert.same({ user, secret, comment, tool, { type = 'function_call_output', call_id = 'fc-call', output = 'ok' } }, third.input)
      else
        assert.is_true(ok)
        assert.is_nil(vim.json.encode(body.input):find('ciphertext', 1, true))
      end
      vim.api.nvim_buf_delete(ctx.bufnr, { force = true })
    end)
  end
  it('replays commentary followed by private tool output in the merged assistant message', function()
    local ctx, run = { bufnr = vim.api.nvim_create_buf(false, true) }, {}
    local user = { role = 'user', content = 'inspect' }
    local comment = { type = 'text', phase = 'commentary', text = 'working' }
    local secret, tool = { type = 'reasoning', encrypted_content = 'ciphertext' }, call('fc', '{}')
    local request = { messages = { user, { role = 'assistant', content = { comment } } } }
    local _, res = invoke({ done({ secret, tool }) }, ctx, request, nil, run)
    local next_request = { messages = { user, { role = 'assistant', content = { comment, res.content[1] } },
      { role = 'user', content = { { type = 'tool_result', tool_use_id = 'fc-call', content = 'ok' } } } } }
    local _, _, _, body = invoke({ done({ msg('final_answer', 'finished') }) }, ctx, next_request, nil, run)
    vim.api.nvim_buf_delete(ctx.bufnr, { force = true })
    assert.same({ { role = 'user', content = 'inspect' }, { role = 'assistant', content = 'working', phase = 'commentary' }, secret, tool,
      { type = 'function_call_output', call_id = 'fc-call', output = 'ok' } }, body.input)
  end)
  it('preserves phase on separate assistant items and strips it on other routes', function()
    local req = { messages = { { role = 'user', content = { { type = 'text', text = 'u', phase = 'commentary' } } },
      { role = 'assistant', content = { { type = 'text', phase = 'commentary', text = 'a' }, { type = 'text', phase = vim.NIL, text = 'b' } } } } }
    local _, openai = invoke(nil, { context_prepare = true }, req)
    assert.same({ { role = 'user', content = 'u' }, { role = 'assistant', phase = 'commentary', content = 'a' },
      { role = 'assistant', phase = vim.NIL, content = 'b' } }, openai.body.input)
    local _, anthropic = invoke(nil, { context_prepare = true }, req, 'anthropic')
    assert.is_nil(anthropic.body.messages[2].content[1].phase)
    assert.equals('commentary', req.messages[2].content[1].phase)
  end)

  it('checks a progress continuation route before sending', function()
    local _, first = invoke({ done({ msg('commentary', 'still working') }) })
    local checked
    local ok, _, _, body = invoke({}, { continue_guard = function(route) checked = route; return false end })
    assert.is_false(ok)
    assert.same(first.continue_route, checked)
    assert.is_nil(body)
  end)
end)
describe('provider-neutral output', function()
  it('drops a blank message item and indexes insertions by produced blocks', function()
    local out = require('straps.openai_output').new()
    local r1 = { type = 'reasoning', id = 'r1', encrypted_content = 'c1' }
    local r2 = { type = 'reasoning', id = 'r2', encrypted_content = 'c2' }
    local items = { msg('commentary', 'Zq-first'), r1, msg('commentary', ' '), r2, call('fc', '{}') }
    for i, entry in ipairs(items) do out:event(item(i - 1, entry)) end
    local res = out:finish('end_turn', true, items)
    assert.same({ 'text', 'tool_use' }, vim.tbl_map(function(b) return b.type end, res.content))
    assert.equals('Zq-first', res.content[1].text)
    assert.same({ 2, 2 }, vim.tbl_map(function(x) return x.before end, res.insertions))
    assert.equals('tool_use', res.content[res.insertions[2].before].type)
  end)

  it('emits two items without an inserted separator', function()
    local ok, _, emitted = invoke({ delta(0, 'Zq-a'), delta(1, 'Zq-b'), done({ msg('commentary', 'Zq-a'), msg('final_answer', 'Zq-b') }) })
    assert.is_true(ok)
    assert.same({ 'Zq-a', 'Zq-b' }, vim.tbl_map(function(e) return e.text end, emitted))
  end)

  it('marks an Anthropic refusal', function()
    local events = {
      { type = 'message_start', message = { usage = { input_tokens = 1 } } },
      { type = 'content_block_start', index = 0, content_block = { type = 'text', text = '' } },
      { type = 'content_block_delta', index = 0, delta = { type = 'text_delta', text = 'no' } },
      { type = 'content_block_stop', index = 0 },
      { type = 'message_delta', delta = { stop_reason = 'refusal' } },
      { type = 'message_stop' },
    }
    local ok, res = invoke(events, nil, { messages = { { role = 'user', content = 'x' } } }, 'anthropic')
    assert.is_true(ok, tostring(res))
    assert.equals('refusal', res.stop_reason)
    assert.is_true(res.refused)
  end)
end)

describe('Anthropic stream indexes', function()
  it('emits the content block index as the output index', function()
    local events = {
      { type = 'message_start', message = { usage = { input_tokens = 1 } } },
      { type = 'content_block_start', index = 0, content_block = { type = 'text', text = '' } },
      { type = 'content_block_delta', index = 0, delta = { type = 'text_delta', text = 'one' } },
      { type = 'content_block_stop', index = 0 },
      { type = 'content_block_start', index = 1, content_block = { type = 'text', text = '' } },
      { type = 'content_block_delta', index = 1, delta = { type = 'text_delta', text = 'two' } },
      { type = 'content_block_stop', index = 1 },
      { type = 'message_delta', delta = { stop_reason = 'end_turn' } },
      { type = 'message_stop' },
    }
    local ok, res, emitted = invoke(events, nil, { messages = { { role = 'user', content = 'x' } } }, 'anthropic')
    assert.is_true(ok, tostring(res))
    assert.same({ { 0, 0 }, { 1, 0 } }, vim.tbl_map(function(e) return { e.output_index, e.content_index } end, emitted))
  end)
end)

describe('progress continuation guard', function()
  it('checks the Anthropic route before sending', function()
    local checked
    local ok, err, _, body = invoke({}, { continue_guard = function(route) checked = route; return false end },
      { messages = { { role = 'user', content = 'x' } } }, 'anthropic')
    assert.is_false(ok)
    assert.matches('progress continuation route changed', tostring(err), 1, true)
    assert.equals('anthropic', checked.provider)
    assert.is_nil(body)
  end)
end)

describe('a retryable stream error', function()
  local function requests(events, backend)
    local count, deltas = 0, {}
    local ctx = { emit = function(ev) deltas[#deltas + 1] = ev end, on_cancel = function() end, cancelled = function() return false end }
    ctx.await = function(start)
      local response
      start(function(r) response = response or { r } end)
      assert(vim.wait(3000, function() return response ~= nil end))
      return response[1]
    end
    local original = vim.system
    vim.system = function(_, opts, finish)
      count = count + 1
      vim.schedule(function()
        for _, e in ipairs(count == 1 and events or {}) do opts.stdout(nil,
          'event: ' .. e.type .. '\ndata: ' .. vim.json.encode(e) .. '\n\n') end
        finish({ code = 0, stderr = 'STRAPS_HTTP_STATUS:200\n' })
      end)
      return { kill = function() end }
    end
    local ok = pcall(registry.call, 'fn.provider_' .. backend, { messages = { { role = 'user', content = 'x' } } }, ctx)
    vim.system = original
    return count, ok, deltas
  end
  local overloaded = { type = 'error', error = { type = 'overloaded_error', message = 'Overloaded' } }
  local start = { type = 'message_start', message = { usage = { input_tokens = 1 } } }

  it('is not retried after text that an Anthropic content_block_start carried', function()
    local count, ok, deltas = requests({ start, { type = 'content_block_start', index = 0, content_block = { type = 'text',
      text = 'Carried' } }, overloaded }, 'anthropic')
    assert.is_false(ok)
    assert.equals(1, count)
    assert.same({ { type = 'text_delta', text = 'Carried', output_index = 0, content_index = 0 } }, deltas)
  end)

  it('is not retried after Anthropic text that followed a tool_use and was not emitted', function()
    local count, ok, deltas = requests({ start,
      { type = 'content_block_start', index = 0, content_block = { type = 'tool_use', id = 't', name = 'test', input = {} } },
      { type = 'content_block_stop', index = 0 },
      { type = 'content_block_start', index = 1, content_block = { type = 'text', text = '' } },
      { type = 'content_block_delta', index = 1, delta = { type = 'text_delta', text = 'after' } }, overloaded }, 'anthropic')
    assert.is_false(ok)
    assert.equals(1, count)
    assert.same({}, deltas)
  end)

  it('is not retried after OpenAI text that followed a function_call and was not emitted', function()
    local count, ok, deltas = requests({
      { type = 'response.output_item.added', output_index = 0, item = { type = 'function_call', id = 'fc', call_id = 'fc-call',
        name = 'test', arguments = '' } },
      delta(1, 'after'), { type = 'error', error = { code = 'server_error', message = 'failed' } } }, 'openai')
    assert.is_false(ok)
    assert.equals(1, count)
    assert.same({}, deltas)
  end)

  it('is retried when no text arrived', function()
    assert.equals(2, (requests({ start, overloaded }, 'anthropic')))
    assert.equals(2, (requests({ { type = 'error', error = { code = 'server_error', message = 'failed' } } }, 'openai')))
  end)
end)

describe('Responses content', function()
  it('leaves progress_only unset when a whitespace-only commentary item comes with a visible one', function()
    local ok, res = invoke({ done({ msg('commentary', ' \n'), msg('commentary', 'working') }) })
    assert.is_true(ok)
    assert.same({ { type = 'text', text = 'working', phase = 'commentary', output_index = 1 } }, res.content)
    assert.is_nil(res.progress_only)
    local _, visible = invoke({ done({ msg('commentary', 'working') }) })
    assert.is_true(visible.progress_only)
  end)
end)

describe('Anthropic content', function()
  it('emits two blocks that share a wire index under their positions and returns those positions', function()
    local events = { { type = 'message_start', message = { usage = { input_tokens = 1 } } } }
    for _, value in ipairs({ 'Alpha', 'Beta' }) do
      events[#events + 1] = { type = 'content_block_start', index = 1, content_block = { type = 'text', text = '' } }
      events[#events + 1] = { type = 'content_block_delta', index = 1, delta = { type = 'text_delta', text = value } }
      events[#events + 1] = { type = 'content_block_stop', index = 1 }
    end
    events[#events + 1] = { type = 'message_delta', delta = { stop_reason = 'end_turn' } }
    events[#events + 1] = { type = 'message_stop' }
    local ok, res, emitted = invoke(events, nil, { messages = { { role = 'user', content = 'x' } } }, 'anthropic')
    assert.is_true(ok, tostring(res))
    assert.same({ { type = 'text', text = 'Alpha', output_index = 0 }, { type = 'text', text = 'Beta', output_index = 1 } }, res.content)
    assert.same({ { type = 'text_delta', text = 'Alpha', output_index = 0, content_index = 0 }, { type = 'text_delta', text = 'Beta',
      output_index = 1, content_index = 0 } }, emitted)
  end)

  it('omits empty and whitespace-only text blocks', function()
    local events = { { type = 'message_start', message = { usage = { input_tokens = 1 } } } }
    for i, value in ipairs({ '', '\n\n', 'kept' }) do
      events[#events + 1] = { type = 'content_block_start', index = i - 1, content_block = { type = 'text', text = '' } }
      if value ~= '' then events[#events + 1] = { type = 'content_block_delta', index = i - 1, delta = { type = 'text_delta',
        text = value } } end
      events[#events + 1] = { type = 'content_block_stop', index = i - 1 }
    end
    events[#events + 1] = { type = 'message_delta', delta = { stop_reason = 'end_turn' } }
    events[#events + 1] = { type = 'message_stop' }
    local ok, res = invoke(events, nil, { messages = { { role = 'user', content = 'x' } } }, 'anthropic')
    assert.is_true(ok, tostring(res))
    assert.same({ { type = 'text', text = 'kept', output_index = 2 } }, res.content)
  end)
end)

local function streamed_texts(emitted)
  local order, texts = {}, {}
  for _, e in ipairs(emitted) do
    if not texts[e.output_index] then order[#order + 1] = e.output_index end
    texts[e.output_index] = (texts[e.output_index] or '') .. e.text
  end
  return vim.tbl_map(function(i) return texts[i] end, order), order
end
local function visible(texts)
  return vim.tbl_filter(function(t) return t:find('%S') ~= nil end, texts)
end
local sample = { '\n\n  Zq-lead \n', ' \n\t', 'Zq-two\n\n', '  Zq-after\n' }
local function pieces(text)
  local cut = math.floor(#text / 2)
  return { text:sub(1, cut), text:sub(cut + 1) }
end

describe('Responses text deltas', function()
  local function added(i, value)
    return { type = 'response.output_item.added', output_index = i, item = vim.tbl_extend('force', value, { content = {} }) }
  end
  local function stream()
    local items = { msg('commentary', sample[1]), msg('commentary', sample[2]), msg('final_answer', sample[3]), call('fc', '{}'),
      msg('final_answer', sample[4]) }
    local events = {}
    for n, entry in ipairs(items) do
      if entry.type == 'message' then
        events[#events + 1] = added(n - 1, entry)
        for _, piece in ipairs(pieces(entry.content[1].text)) do events[#events + 1] = delta(n - 1, piece) end
      end
      events[#events + 1] = item(n - 1, entry)
    end
    events[#events + 1] = done(items)
    return invoke(events)
  end

  it('streams each item with the bytes of its content block', function()
    local ok, res, emitted = stream()
    assert.is_true(ok, tostring(res))
    local texts = streamed_texts(emitted)
    assert.same({ sample[1], sample[2], sample[3] }, texts)
    assert.same({ 'text', 'text', 'tool_use', 'text' }, vim.tbl_map(function(b) return b.type end, res.content))
    assert.same(visible(texts), { res.content[1].text, res.content[2].text })
  end)

  it('emits no delta for a message item that starts after a function call', function()
    local ok, res, emitted = stream()
    assert.is_true(ok, tostring(res))
    local _, order = streamed_texts(emitted)
    assert.same({ 0, 1, 2 }, order)
    assert.equals(sample[4], res.content[4].text)
  end)

  it('emits no delta for a message item that starts after function call arguments', function()
    local tool = call('fc', '{}')
    local ok, res, emitted = invoke({ { type = 'response.function_call_arguments.delta', output_index = 0, delta = '{}' }, delta(1,
      'Zq-late'),
      done({ tool, msg('final_answer', 'Zq-late') }) })
    assert.is_true(ok, tostring(res))
    assert.same({}, emitted)
    assert.equals('Zq-late', res.content[2].text)
  end)

  it('keeps emitting an item that started before a function call', function()
    local first, tool = msg('commentary', 'Zq-early'), call('fc', '{}')
    local ok, res, emitted = invoke({ added(0, first), delta(0, 'Zq-'), added(1, tool), delta(0, 'early'), done({ first, tool }) })
    assert.is_true(ok, tostring(res))
    assert.same({ 'Zq-early' }, (streamed_texts(emitted)))
  end)

  it('puts the item phase on each delta', function()
    local _, _, emitted = stream()
    assert.same({ 'commentary', 'commentary', 'commentary', 'commentary', 'final_answer', 'final_answer' },
      vim.tbl_map(function(e) return e.phase end, emitted))
  end)

  it('emits a delta without a phase when no earlier event carried the item', function()
    local explicit, unknown = msg(vim.NIL, 'Zq-null'), msg('planning', 'Zq-unknown')
    local ok, res, emitted = invoke({ delta(0, 'Zq-first'), added(1, explicit), delta(1, 'Zq-null'), added(2, unknown), delta(2,
      'Zq-unknown'),
      done({ msg('final_answer', 'Zq-first'), explicit, unknown }) })
    assert.is_true(ok, tostring(res))
    assert.same({ 'absent', vim.NIL, 'absent' }, vim.tbl_map(function(e) return e.phase or 'absent' end, emitted))
    assert.equals('final_answer', res.content[1].phase)
  end)
end)

describe('Anthropic text deltas', function()
  local function block(events, i, start)
    events[#events + 1] = { type = 'content_block_start', index = i, content_block = start }
    return function(d)
      if d then events[#events + 1] = { type = 'content_block_delta', index = i, delta = d }
      else events[#events + 1] = { type = 'content_block_stop', index = i } end
    end
  end
  local function run(build, stop)
    local events = { { type = 'message_start', message = { usage = { input_tokens = 1 } } } }
    build(events)
    events[#events + 1] = { type = 'message_delta', delta = { stop_reason = stop } }
    events[#events + 1] = { type = 'message_stop' }
    return invoke(events, nil, { messages = { { role = 'user', content = 'x' } } }, 'anthropic')
  end
  local function text_block(events, i, text)
    local push = block(events, i, { type = 'text', text = '' })
    for _, piece in ipairs(pieces(text)) do push({ type = 'text_delta', text = piece }) end
    push()
  end
  local function tool_block(events, i)
    local push = block(events, i, { type = 'tool_use', id = 'tu', name = 'test' })
    push({ type = 'input_json_delta', partial_json = '{}' })
    push()
  end
  local function stream()
    return run(function(events)
      for i = 1, 3 do text_block(events, i - 1, sample[i]) end
      tool_block(events, 3)
      text_block(events, 4, sample[4])
    end, 'tool_use')
  end

  it('streams each block with the bytes of its content block', function()
    local ok, res, emitted = stream()
    assert.is_true(ok, tostring(res))
    local texts = streamed_texts(emitted)
    assert.same({ sample[1], sample[2], sample[3] }, texts)
    assert.same({ 'text', 'text', 'tool_use', 'text' }, vim.tbl_map(function(b) return b.type end, res.content))
    assert.same(visible(texts), { res.content[1].text, res.content[2].text })
  end)

  it('emits no delta for a text block that starts after a tool_use block', function()
    local ok, res, emitted = stream()
    assert.is_true(ok, tostring(res))
    local _, order = streamed_texts(emitted)
    assert.same({ 0, 1, 2 }, order)
    assert.same({ 0 }, vim.fn.uniq(vim.tbl_map(function(e) return e.content_index end, emitted)))
    assert.equals(sample[4], res.content[4].text)
  end)

  it('keeps emitting a text block that started before a tool_use block', function()
    local ok, res, emitted = run(function(events)
      local push = block(events, 0, { type = 'text', text = '' })
      push({ type = 'text_delta', text = 'Zq-' })
      tool_block(events, 1)
      push({ type = 'text_delta', text = 'early' })
      push()
    end, 'tool_use')
    assert.is_true(ok, tostring(res))
    assert.same({ 'Zq-early' }, (streamed_texts(emitted)))
    assert.equals('Zq-early', res.content[1].text)
  end)

  it('emits the text a content_block_start carries', function()
    local ok, res, emitted = run(function(events)
      local push = block(events, 0, { type = 'text', text = '\nZq-head' })
      push({ type = 'text_delta', text = '-tail' })
      push()
      tool_block(events, 1)
      block(events, 2, { type = 'text', text = 'Zq-after' })()
    end, 'tool_use')
    assert.is_true(ok, tostring(res))
    assert.same({ '\nZq-head-tail' }, (streamed_texts(emitted)))
    assert.same({ '\nZq-head-tail', 'Zq-after' }, { res.content[1].text, res.content[3].text })
  end)
end)
