local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.rtp:prepend(root)
package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
local straps = require('straps').setup({ provider = 'claudecode', max_tokens = 2048 })
local registry = require('straps.registry')
local providers = require('straps.provider')
local system, exepath = vim.system, vim.fn.exepath
local ctx, req, cancel, output, launch, killed, response, status
local answer = { type = 'result', complete = true, stop_reason = 'end_turn', content = { { type = 'text', text = 'yes', output_index = 0 } } }
local line = vim.json.encode(answer) .. '\n'
local function request() return registry.call('fn.provider', req, ctx) end

describe('Claude Code provider', function()
  before_each(function()
    output, launch, killed, status = {}, nil, nil, 0
    response = '{"type":"text_delta","output_index":0,"text":"yes"}\n' .. line
    req = { system = 'test prompt', messages = { { role = 'user', content = 'question' } }, tools = {} }
    ctx = { bufnr = vim.api.nvim_create_buf(false, true), cancelled = function() return false end,
      emit = function(ev) output[#output+1] = ev end, on_cancel = function(cb) cancel = cb end,
      await = function(start)
        local result
        start(function(value) result = value end)
        assert(vim.wait(1000, function() return result ~= nil end, 5))
        return result
      end }
    vim.b[ctx.bufnr].straps_session = true
    vim.fn.exepath = function(name) return '/bin/' .. name end
    vim.system = function(argv, opts, done)
      launch = { argv = argv, opts = opts }
      vim.schedule(function()
        if response == 'cancel' then return cancel() end
        if response == 'timeout' then return end
        opts.stdout(nil, response:sub(1, 4))
        opts.stdout(nil, response:sub(5))
        done({ code = status, signal = 0 })
      end)
      return { kill = function(_, signal) killed = signal end }
    end
  end)
  after_each(function()
    vim.system, vim.fn.exepath = system, exepath
    vim.api.nvim_buf_delete(ctx.bufnr, { force = true })
  end)
  it('passes the system prompt on stdin, streams split frames and pins the model', function()
    assert.same(answer, request())
    assert.same({ { type = 'text_delta', text = 'yes', output_index = 0 } }, output)
    assert.same({ '/bin/python3', '-I', root .. '/lua/straps/claudecode.py', '/bin/claude' }, launch.argv)
    assert.is_true(launch.opts.clear_env)
    local body = vim.json.decode(launch.opts.stdin)
    assert.same({ model = 'claude-sonnet-4-6', max_tokens = 2048, effort = 'off', system = req.system,
      messages = req.messages, tools = {} }, body)
    assert.equals('claudecode', vim.b[ctx.bufnr].straps_provider)
    assert.equals(body.model, vim.b[ctx.bufnr].straps_claudecode_model)
  end)
  it('does not forward API credentials or routing variables', function()
    local old = vim.env.ANTHROPIC_API_KEY
    vim.env.ANTHROPIC_API_KEY = 'secret'
    local ok, err = pcall(request)
    vim.env.ANTHROPIC_API_KEY = old
    assert(ok, err)
    assert.is_nil(launch.opts.env.ANTHROPIC_API_KEY)
  end)
  it('refuses credential and discovery operations without a subprocess', function()
    assert.has_error(function() registry.call('fn.api_key_store', 'claudecode', 'secret') end, 'straps: Claude Code manages authentication')
    assert.is_nil(providers.base_url('claudecode'))
    assert.is_nil(registry.call('fn.list_models', 'claudecode'))
    assert.is_nil(launch)
  end)
  it('rejects child sessions without an approval record', function()
    vim.b[ctx.bufnr].straps_parent = 42
    assert.has_error(request, 'straps claudecode: child sessions are unsupported')
    assert.is_nil(launch)
  end)
  it('normalizes assistant strings and scrubs invalid tool output', function()
    req.messages[2] = { role = 'assistant', content = 'answer' }
    req.messages[3] = { role = 'user', content = { { type = 'tool_result', content = string.char(255) } } }
    request()
    local messages = vim.json.decode(launch.opts.stdin).messages
    assert.same({ { type = 'text', text = 'answer' } }, messages[2].content)
    assert.equals('�', messages[3].content[1].content)
  end)
  it('rejects images before launching', function()
    req.messages[1].content = { { type = 'image' } }
    assert.has_error(request, 'straps claudecode: only text and tool blocks are supported')
    assert.is_nil(launch)
  end)
  it('accepts a tool with an empty input object', function()
    local block = { type = 'tool_use', name = 'tool', id = 'id', input = vim.empty_dict() }
    response = vim.json.encode({ type = 'result', complete = true, content = { block }, stop_reason = 'tool_use' }) .. '\n'
    assert.same(block, request().content[1])
  end)
  it('rejects malformed, repeated, partial and unsuccessful output', function()
    for _, value in ipairs({ 'bad\n', line .. line, line:sub(1,-2), '{}\n', '',
      '{"type":"result","complete":true,"stop_reason":"end_turn","content":[]}\n',
      '{"type":"result","complete":true,"stop_reason":"end_turn","content":[false]}\n' }) do
      response = value
      assert.has_error(request)
    end
    for _, fields in ipairs({ { '', 'id', vim.empty_dict() }, { 'tool', '', vim.empty_dict() }, { 'tool', 'id', {} } }) do
      local block = { type = 'tool_use', name = fields[1], id = fields[2], input = fields[3] }
      response = vim.json.encode({ type = 'result', complete = true, content = { block }, stop_reason = 'tool_use' }) .. '\n'
      assert.has_error(request)
    end
    response, status = line, 1
    assert.has_error(request)
    assert.is_nil(vim.b[ctx.bufnr].straps_provider)
  end)
  it('terminates the helper on cancellation without a pin', function()
    response = 'cancel'
    assert.equals('cancelled', request().stop_reason)
    assert.equals(15, killed)
    assert.is_nil(vim.b[ctx.bufnr].straps_provider)
  end)
  it('terminates a stalled request', function()
    local old = straps.config.request_timeout_ms
    straps.config.request_timeout_ms, response = 10, 'timeout'
    local ok, err = pcall(request)
    straps.config.request_timeout_ms = old
    assert.is_false(ok)
    assert.matches('request timed out', err)
    assert.equals(15, killed)
  end)
end)
