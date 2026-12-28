local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.rtp:prepend(root)
local reasoning = require('straps.turn_reasoning')
local copy = vim.deepcopy

local function use(id)
  return { type = 'tool_use', id = id, name = 'read', input = { path = id } }
end

local function result(id)
  return { type = 'tool_result', tool_use_id = id, content = 'ok' }
end

describe('turn reasoning', function()
  local run, ctx, req, route, expected

  before_each(function()
    ctx = { bufnr = vim.api.nvim_create_buf(false, true), await = function() end }
    run, route = {}, { provider = 'test', model = 'one' }
    local initial = { messages = { { role = 'user', content = 'inspect' } } }
    local visible = { { type = 'text', text = '\nread ' }, { type = 'text', text = 'both\n' }, use('a'), use('b') }
    local native = { signature = 'first' }
    expected = { [2] = copy(native) }
    reasoning.bind(run, ctx, initial)
    reasoning.save(ctx, initial, route, visible, native)
    reasoning.release(initial)
    req = { messages = { copy(initial.messages[1]),
      { role = 'assistant', content = { { type = 'text', text = '\nread ' }, { type = 'text', text = 'both\n' }, use('a'), use('b') } },
      { role = 'user', content = { result('a'), result('b') } } } }
    initial.messages[1].content, visible[3].input.path, native.signature = 'changed', 'changed', 'changed'
    reasoning.bind(run, ctx, req)
  end)

  after_each(function() vim.api.nvim_buf_delete(ctx.bufnr, { force = true }) end)

  it('measures retained native replacements without binding a prepared request', function()
    reasoning.release(req)
    local prepared = { replay_route = route, body = req }
    local delta = #vim.json.encode(expected[2]) - #vim.json.encode(req.messages[2].content)
    assert.equals(delta, reasoning.replay_bytes(ctx.bufnr, run.reasoning, prepared, req.messages))
    assert.equals(0, reasoning.replay_bytes(ctx.bufnr, run.reasoning, { replay_route = { model = 'other' } }, req.messages))
    assert.same({}, reasoning.lookup(ctx, req, route))
  end)

  it('replays snapshots at their assistant message indices across tool rounds', function()
    local replay = reasoning.lookup(ctx, req, copy(route))
    assert.same(expected, replay)
    replay[2].signature = 'changed'
    local native = { signature = 'second' }
    reasoning.save(ctx, req, route, { use('c') }, native)
    reasoning.release(req)
    local messages = copy(req.messages)
    messages[4] = { role = 'assistant', content = { use('c') } }
    messages[5] = { role = 'user', content = { result('c') } }
    local next_request = { messages = messages }
    reasoning.bind(run, ctx, next_request)
    expected[4] = native
    assert.same(expected, reasoning.lookup(ctx, next_request, route))
  end)

  it('isolates identical requests in separate runs on the same buffer', function()
    local other = copy(req)
    reasoning.bind({}, ctx, other)
    assert.same({}, reasoning.lookup(ctx, other, route))
    assert.same(expected, reasoning.lookup(ctx, req, route))
  end)

  it('rejects a different owner and a released request', function()
    local other_ctx = { bufnr = ctx.bufnr, await = function() end }
    assert.same({}, reasoning.lookup(other_ctx, req, route))
    assert.same(expected, reasoning.lookup(ctx, req, route))
    reasoning.release(req)
    assert.same({}, reasoning.lookup(ctx, req, route))
  end)

  local function rejects(name, change)
    it('forgets saved reasoning after ' .. name, function()
      local changed = copy(req)
      change(changed.messages)
      reasoning.bind(run, ctx, changed)
      assert.same({}, reasoning.lookup(ctx, changed, route))
      assert.same({}, reasoning.lookup(ctx, req, route))
    end)
  end

  rejects('an edit to the prompt', function(messages) messages[1].content = 'edited' end)
  rejects('an edit to tool arguments', function(messages) messages[2].content[3].input.path = 'edited' end)
  rejects('steering after tool results', function(messages) messages[4] = { role = 'user', content = 'stop' } end)
  rejects('steering mixed with tool results', function(messages) messages[3].content[3] = { type = 'text', text = 'stop' } end)
  rejects('reordered results', function(messages) messages[3].content = { result('b'), result('a') } end)
  rejects('a missing result', function(messages) messages[3].content[2] = nil end)

  it('forgets saved reasoning after a system-only edit', function()
    reasoning.release(req)
    reasoning.bind(run, ctx, req, 'new system instruction')
    assert.same({}, reasoning.lookup(ctx, req, route))
    reasoning.release(req)
    reasoning.bind(run, ctx, req)
    assert.same({}, reasoning.lookup(ctx, req, route))
  end)

  it('forgets saved reasoning when the route changes, even if it switches back', function()
    route.model = 'two'
    assert.same({}, reasoning.lookup(ctx, req, route))
    route.model = 'one'
    assert.same({}, reasoning.lookup(ctx, req, route))
  end)

  it('keeps saved reasoning when the session is saved', function()
    local path = vim.fn.tempname()
    vim.bo[ctx.bufnr].buftype = ''
    vim.api.nvim_buf_set_name(ctx.bufnr, path)
    local tick = vim.api.nvim_buf_get_changedtick(ctx.bufnr)
    vim.bo[ctx.bufnr].modified = true
    vim.api.nvim_buf_call(ctx.bufnr, function() vim.cmd('silent write') end)
    assert.is_true(vim.api.nvim_buf_get_changedtick(ctx.bufnr) > tick)
    assert.same(expected, reasoning.lookup(ctx, req, route))
    vim.fn.delete(path)
  end)

  it('checks the text again when retrying the same bound request', function()
    assert.same(expected, reasoning.lookup(ctx, req, route))
    vim.api.nvim_buf_set_lines(ctx.bufnr, 0, -1, false, { 'edit during retry' })
    assert.same({}, reasoning.lookup(ctx, req, route))
    reasoning.release(req)
    reasoning.bind(run, ctx, req)
    assert.same({}, reasoning.lookup(ctx, req, route))
  end)
end)
