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
    assert.same({ { type = 'text', text = 'checking', phase = 'commentary' }, { type = 'tool_use', id = 'fc-call', name = 'test', input = { x = 3 } },
      { type = 'text', text = 'done', phase = 'final_answer' } }, res.content)
    assert.same({ { type = 'text_delta', text = 'do', item_start = true, output_index = 2, content_index = 0 },
      { type = 'text_delta', text = '\n\ncheck', item_start = true, output_index = 0, content_index = 0 },
      { type = 'text_delta', text = 'ing', item_start = false, output_index = 0, content_index = 0 } }, emitted)
    assert.is_nil(res.commentary_only)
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
      assert.equals(case[3], res.commentary_only)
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
      local messages = { user, { role = 'assistant', content = res.content } }
      if mode ~= 'no guard' then ctx.phase_guard = function(route) return vim.deep_equal(route, res.phase_route) end end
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
        ctx.phase_guard = nil
        messages[2].content = { res.content[1], second.content[1] }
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

  it('checks a commentary route before sending', function()
    local _, first = invoke({ done({ msg('commentary', 'still working') }) })
    local checked
    local ok, _, _, body = invoke({}, { phase_guard = function(route) checked = route; return false end })
    assert.is_false(ok)
    assert.same(first.phase_route, checked)
    assert.is_nil(body)
  end)
end)