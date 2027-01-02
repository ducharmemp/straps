local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.rtp:prepend(root)
package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
local straps = require('straps').setup({ provider = 'claudecode', max_tokens = 2048 })
local registry = require('straps.registry')
local providers = require('straps.provider')
local claudecode = require('straps.claudecode')
local system, exepath, kill, new_timer = vim.system, vim.fn.exepath, vim.uv.kill, vim.uv.new_timer
local defaults = { login = claudecode.login_timeout_ms, grace = claudecode.grace_ms }
local PID = 4242

local ctx, req, output, cancel, cancelled, cancel_now, nil_await, awaits, activity
local launches, writes, kills, closed, stdin_closed, timers
local login, scenario

local function request() return registry.call('fn.provider', req, ctx) end

local function later(fn)
  local timer = new_timer()
  timer:start(0, 0, function()
    timer:close()
    fn()
  end)
end

local function event(e) return { type = 'stream_event', event = e } end

local function text_frames(text, index)
  index = index or 0
  return {
    { type = 'system', subtype = 'init' },
    event({ type = 'message_start' }),
    event({ type = 'content_block_start', index = index, content_block = { type = 'text', text = '' } }),
    event({ type = 'content_block_delta', index = index, delta = { type = 'text_delta', text = text } }),
    event({ type = 'content_block_stop', index = index }),
    event({ type = 'message_delta', delta = { stop_reason = 'end_turn' } }),
    event({ type = 'message_stop' }),
    { type = 'result', subtype = 'success', stop_reason = 'end_turn', is_error = false, usage = { output_tokens = 3 } },
  }
end

local function tool_frames(input, deltas, denial_input)
  local frames = {
    event({ type = 'message_start' }),
    event({ type = 'content_block_start', index = 0, content_block = { type = 'tool_use', id = 'toolu_1', name = 'mcp__straps__read', input = vim.empty_dict() } }),
  }
  for _, d in ipairs(deltas) do
    frames[#frames + 1] = event({ type = 'content_block_delta', index = 0, delta = { type = 'input_json_delta', partial_json = d } })
  end
  vim.list_extend(frames, {
    event({ type = 'content_block_stop', index = 0 }),
    event({ type = 'message_delta', delta = { stop_reason = 'tool_use' } }),
    event({ type = 'message_stop' }),
    { type = 'result', subtype = 'error_max_turns', stop_reason = 'tool_use', is_error = true, usage = { output_tokens = 9 },
      permission_denials = { { tool_name = 'mcp__straps__read', tool_use_id = 'toolu_1', tool_input = denial_input or input } } },
  })
  return frames
end

local function encode(frame)
  return type(frame) == 'string' and frame or vim.json.encode(frame) .. '\n'
end

local function sent()
  local frames = {}
  for _, line in ipairs(writes) do frames[#frames + 1] = vim.json.decode(line) end
  return frames
end

local function fake_system(argv, opts, on_exit)
  local auth = vim.tbl_contains(argv, 'auth')
  local launch = { argv = argv, opts = opts, auth = auth }
  launches[#launches + 1] = launch
  local proc = { pid = PID + #launches }
  local function out(data) later(function() opts.stdout(nil, data) end) end
  local function err(data) later(function() opts.stderr(nil, data) end) end
  local exited = false
  local function exit(code, signal) later(function() exited = true on_exit({ code = code, signal = signal or 0 }) end) end
  function proc.is_closing() return exited end
  local api = { out = function(frame) out(encode(frame)) end, raw = out, err = err,
    eof = function() out(nil) end, exit = exit, proc = proc, launch = launch, mark_exited = function() exited = true end }
  function proc.write(_, data)
    if data == nil then
      stdin_closed = true
      if scenario.on_close then scenario.on_close(api) end
      return
    end
    assert(not stdin_closed, 'write after stdin closed')
    assert(not exited, 'write after exit')
    writes[#writes + 1] = data
    if scenario.on_write then scenario.on_write(vim.json.decode(data), api) end
  end
  if not scenario.no_close then
    function proc.close()
      closed = closed + 1
      if opts.stdout then opts.stdout(nil, nil) end
    end
  end
  if auth then
    if login == 'throw' then error('spawn failed') end
    if login ~= 'hang' then
      if login.stderr then err(login.stderr) end
      out(login.stdout)
      out(nil)
      err(nil)
      exit(login.code or 0)
    end
    return proc
  end
  if scenario.throw then error('no such file') end
  stdin_closed = false
  launch.system = table.concat(vim.fn.readfile(opts.cwd .. '/system.txt', 'b'), '\n')
  if scenario.on_start then scenario.on_start(api) end
  return proc
end

local function respond(frames, code)
  return function(frame, api)
    if frame.type == 'user' and frame.shouldQuery then
      for _, f in ipairs(frames) do api.out(f) end
      local last = frames[#frames]
      if type(last) ~= 'table' or last.type ~= 'result' then
        api.eof()
        api.exit(1)
      end
    elseif frame.type == 'user' then
      api.out({ type = 'result', subtype = 'success', num_turns = 0, is_error = false })
    end
  end, function(api)
    api.eof()
    api.exit(code or 0)
  end
end

local function use(frames, code)
  scenario.on_write, scenario.on_close = respond(frames, code)
end

local function logged_in()
  return { stdout = vim.json.encode({ loggedIn = true, authMethod = 'claude.ai', apiProvider = 'firstParty' }), code = 0 }
end

local function main_launch()
  for _, l in ipairs(launches) do if not l.auth then return l end end
end

local function arg(launch, flag)
  for i, a in ipairs(launch.argv) do if a == flag then return launch.argv[i + 1] end end
end

local function group_killed(n)
  for _, k in ipairs(kills) do
    if k.pid == -(PID + (n or 2)) and k.signal == 'sigkill' then return true end
  end
  return false
end

local function err_of(fn)
  local ok, err = pcall(fn)
  assert(not ok, 'expected an error')
  return err
end

describe('Claude Code provider', function()
  before_each(function()
    output, launches, writes, kills, closed, stdin_closed, timers = {}, {}, {}, {}, 0, false, 0
    cancelled, cancel_now, nil_await, awaits, cancel, activity = false, false, nil, 0, nil, 0
    login, scenario = logged_in(), {}
    use(text_frames('yes'))
    req = { system = 'test prompt', messages = { { role = 'user', content = 'question' } }, tools = {} }
    ctx = { bufnr = vim.api.nvim_create_buf(false, true), cancelled = function() return cancelled end,
      emit = function(ev) output[#output + 1] = ev end,
      activity = function() activity = activity + 1 end,
      on_cancel = function(cb) if cancel_now or cancelled then cb() else cancel = cb end end,
      await = function(start)
        awaits = awaits + 1
        if nil_await == awaits then
          start(function() end)
          return nil
        end
        local done, result = false, nil
        start(function(value)
          if done then return end
          done, result = true, value
        end)
        assert(vim.wait(2000, function() return done end, 5), 'await did not resolve')
        return result
      end }
    vim.b[ctx.bufnr].straps_session = true
    vim.fn.exepath = function(name) return '/bin/' .. name end
    vim.system = fake_system
    vim.uv.kill = function(pid, signal) kills[#kills + 1] = { pid = pid, signal = signal } return 0 end
    vim.uv.new_timer = function()
      timers = timers + 1
      return new_timer()
    end
    claudecode.login_timeout_ms, claudecode.grace_ms = defaults.login, defaults.grace
  end)
  after_each(function()
    vim.system, vim.fn.exepath, vim.uv.kill, vim.uv.new_timer = system, exepath, kill, new_timer
    claudecode.login_timeout_ms, claudecode.grace_ms = defaults.login, defaults.grace
    vim.api.nvim_buf_delete(ctx.bufnr, { force = true })
  end)

  it('runs claude with the system prompt file, streams text and pins the model', function()
    local result = request()
    assert.same({ type = 'result', complete = true, stop_reason = 'end_turn', usage = { output_tokens = 3 },
      content = { { type = 'text', text = 'yes', output_index = 0 } } }, result)
    assert.same({ { type = 'text_delta', text = 'yes', output_index = 0 } }, output)
    assert.equals(8, activity)
    local auth, main = launches[1], launches[2]
    assert.same({ '/bin/claude', '--setting-sources', '', 'auth', 'status' }, auth.argv)
    assert.same({ '/bin/claude', '-p', '--model', 'sonnet', '--input-format', 'stream-json', '--output-format', 'stream-json',
      '--verbose', '--include-partial-messages', '--tools', '', '--setting-sources', '', '--strict-mcp-config',
      '--disable-slash-commands', '--max-turns', '1', '--permission-mode', 'dontAsk', '--no-session-persistence',
      '--mcp-config', '{"mcpServers":{}}', '--system-prompt-file', main.opts.cwd .. '/system.txt' }, main.argv)
    assert.equals('test prompt', main.system)
    for _, l in ipairs(launches) do
      assert.is_true(l.opts.clear_env)
      assert.is_true(l.opts.detach)
      assert.equals(main.opts.cwd, l.opts.cwd)
    end
    assert.equals('2048', main.opts.env.CLAUDE_CODE_MAX_OUTPUT_TOKENS)
    assert.equals('0', main.opts.env.MAX_THINKING_TOKENS)
    assert.equals('0', main.opts.env.CLAUDE_CODE_MAX_RETRIES)
    assert.same({ { type = 'user', message = { role = 'user', content = 'question' }, parent_tool_use_id = vim.NIL,
      text_not_typed = true, shouldQuery = true } }, sent())
    assert.truthy(writes[1]:find('"parent_tool_use_id":null', 1, true))
    assert.is_true(stdin_closed)
    assert.equals('claudecode', vim.b[ctx.bufnr].straps_provider)
    assert.equals('sonnet', vim.b[ctx.bufnr].straps_claudecode_model)
    assert.equals(0, vim.fn.isdirectory(main.opts.cwd))
  end)

  it('does not forward API credentials or routing variables', function()
    local saved = { vim.env.ANTHROPIC_API_KEY, vim.env.ANTHROPIC_BASE_URL, vim.env.STRAPS_UNRELATED, vim.env.HOME, vim.env.PATH }
    vim.env.ANTHROPIC_API_KEY, vim.env.ANTHROPIC_BASE_URL, vim.env.STRAPS_UNRELATED = 'secret', 'http://x', '1'
    vim.env.HOME, vim.env.PATH = '/home/u', '/bin'
    local ok, err = pcall(request)
    vim.env.ANTHROPIC_API_KEY, vim.env.ANTHROPIC_BASE_URL, vim.env.STRAPS_UNRELATED, vim.env.HOME, vim.env.PATH = unpack(saved, 1, 5)
    assert(ok, err)
    local allowed = { PATH = true, HOME = true, USER = true, LANG = true, LC_ALL = true, TMPDIR = true, CLAUDE_CONFIG_DIR = true,
      XDG_CONFIG_HOME = true, XDG_RUNTIME_DIR = true, DBUS_SESSION_BUS_ADDRESS = true, SSL_CERT_FILE = true, SSL_CERT_DIR = true,
      NODE_EXTRA_CA_CERTS = true, CLAUDE_CODE_DISABLE_AUTO_MEMORY = true, CLAUDE_CODE_DISABLE_CLAUDE_MDS = true,
      CLAUDE_CODE_MAX_RETRIES = true, ENABLE_TOOL_SEARCH = true, CLAUDE_CODE_MAX_OUTPUT_TOKENS = true, MAX_THINKING_TOKENS = true }
    for _, l in ipairs(launches) do
      for key in pairs(l.opts.env) do assert(allowed[key], key) end
      assert.same({ '/home/u', '/bin', '1', '1', 'false' }, { l.opts.env.HOME, l.opts.env.PATH, l.opts.env.CLAUDE_CODE_DISABLE_AUTO_MEMORY,
        l.opts.env.CLAUDE_CODE_DISABLE_CLAUDE_MDS, l.opts.env.ENABLE_TOOL_SEARCH })
    end
  end)

  it('passes the effort level to adaptive models and the thinking budget to budget models', function()
    local config = straps.config
    local saved = { config.effort, config.max_tokens, config.claudecode_models }
    config.effort = 'high'
    local ok, err = pcall(request)
    assert(ok, err)
    assert.equals('high', arg(main_launch(), '--effort'))
    assert.is_nil(main_launch().opts.env.MAX_THINKING_TOKENS)
    config.claudecode_models = vim.list_extend(vim.deepcopy(saved[3]), { { id = 'budgety', thinking = 'budget' } })
    vim.b[ctx.bufnr].straps_claudecode_model = 'budgety'
    launches = {}
    local ok_small, err_small = pcall(request)
    config.max_tokens = 30000
    launches = {}
    local ok_big, err_big = pcall(request)
    config.effort, config.max_tokens, config.claudecode_models = unpack(saved, 1, 3)
    assert.is_false(ok_small)
    assert.equals('straps claudecode: thinking budget must be below max_tokens', err_small)
    assert(ok_big, err_big)
    local main = main_launch()
    assert.is_nil(arg(main, '--effort'))
    assert.equals('budgety', arg(main, '--model'))
    assert.same({ '24000', '1', '30000' }, { main.opts.env.MAX_THINKING_TOKENS, main.opts.env.CLAUDE_CODE_DISABLE_ADAPTIVE_THINKING,
      main.opts.env.CLAUDE_CODE_MAX_OUTPUT_TOKENS })
  end)

  it('parses frames split across chunks and several frames in one chunk', function()
    local frames = text_frames('héllo wörld')
    local size
    scenario.on_write = function(frame, api)
      if frame.type ~= 'user' then return end
      local all = table.concat(vim.tbl_map(encode, frames))
      for i = 1, #all, size do api.raw(all:sub(i, i + size - 1)) end
    end
    for _, n in ipairs({ 7, 100000 }) do
      size = n
      assert.equals('héllo wörld', request().content[1].text)
    end
  end)

  it('keeps text after a tool call out of the stream and returns both tool calls in order', function()
    req.tools = { { name = 'read', description = 'Read', input_schema = { type = 'object' } } }
    local function two(order)
      local frames = tool_frames({ x = 1 }, { '{"x":1}' })
      table.insert(frames, 5, event({ type = 'content_block_start', index = 1, content_block = { type = 'tool_use', id = 'toolu_2', name = 'mcp__straps__read', input = vim.empty_dict() } }))
      table.insert(frames, 6, event({ type = 'content_block_delta', index = 1, delta = { type = 'input_json_delta', partial_json = '{"x":2}' } }))
      table.insert(frames, 7, event({ type = 'content_block_stop', index = 1 }))
      local denials = { { tool_name = 'mcp__straps__read', tool_use_id = 'toolu_1', tool_input = { x = 1 } },
        { tool_name = 'mcp__straps__read', tool_use_id = 'toolu_2', tool_input = { x = 2 } } }
      if order == 'reversed' then denials = { denials[2], denials[1] } end
      frames[#frames].permission_denials = denials
      return frames
    end
    use(two(), 1)
    assert.same({ 'toolu_1', 'toolu_2' }, vim.tbl_map(function(b) return b.id end, request().content))
    use(two('reversed'), 1)
    assert.has_error(request, 'straps claudecode: Claude Code did not deny the requested tools')
  end)

  it('drops thinking blocks from the result', function()
    local frames = text_frames('answer', 1)
    table.insert(frames, 3, event({ type = 'content_block_start', index = 0, content_block = { type = 'thinking', thinking = '' } }))
    table.insert(frames, 4, event({ type = 'content_block_delta', index = 0, delta = { type = 'thinking_delta', thinking = 'hmm' } }))
    table.insert(frames, 5, event({ type = 'content_block_delta', index = 0, delta = { type = 'signature_delta', signature = 'sig' } }))
    table.insert(frames, 6, event({ type = 'content_block_stop', index = 0 }))
    use(frames)
    assert.same({ { type = 'text', text = 'answer', output_index = 1 } }, request().content)
    assert.same({ { type = 'text_delta', text = 'answer', output_index = 1 } }, output)
  end)

  it('refuses credential and discovery operations without a subprocess', function()
    assert.has_error(function() registry.call('fn.api_key_store', 'claudecode', 'secret') end, 'straps: Claude Code manages authentication')
    assert.is_nil(providers.base_url('claudecode'))
    assert.is_nil(registry.call('fn.list_models', 'claudecode'))
    assert.same({}, launches)
  end)

  it('rejects child sessions without an approval record', function()
    vim.b[ctx.bufnr].straps_parent = 42
    assert.has_error(request, 'straps claudecode: child sessions are unsupported')
    assert.same({}, launches)
  end)

  it('rejects images before launching', function()
    req.messages[1].content = { { type = 'image' } }
    assert.has_error(request, 'straps claudecode: only text and tool blocks are supported')
    assert.same({}, launches)
  end)

  it('scrubs invalid UTF-8 in the system prompt, frames and stderr', function()
    req.system = 'bad ' .. string.char(255)
    req.messages[1].content = 'question ' .. string.char(255)
    scenario.on_start = function(api) api.err('oops ' .. string.char(254) .. '\27[31m') end
    scenario.on_close = function(api) api.eof() api.exit(3) end
    local err = err_of(request)
    assert.equals('bad �', main_launch().system)
    assert.equals('question �', sent()[1].message.content)
    assert.matches('stderr: oops �$', err)
  end)

  it('replays history with prefixed tool names and waits for each acknowledgement', function()
    req.tools = { { name = 'read', description = 'Read', input_schema = { type = 'object' } } }
    req.messages = {
      { role = 'user', content = 'first' },
      { role = 'assistant', content = { { type = 'tool_use', id = 'toolu_0', name = 'read', input = { path = 'a' } } } },
      { role = 'user', content = { { type = 'tool_result', tool_use_id = 'toolu_0', content = 'ok ' .. string.char(255) } } },
      { role = 'assistant', content = 'answer' },
      { role = 'user', content = 'last' },
    }
    local seen = {}
    scenario.on_write = function(frame, api)
      seen[#seen + 1] = #writes
      if frame.type == 'user' and frame.shouldQuery == false then
        api.out({ type = 'control_request', request_id = 'r' .. #writes, request = { subtype = 'mcp_message', server_name = 'straps',
          message = { jsonrpc = '2.0', id = #writes, method = 'tools/list' } } })
        api.out({ type = 'rate_limit_event' })
        later(function() seen[#seen + 1] = 'ack' api.out({ type = 'result', subtype = 'success', num_turns = 0 }) end)
      elseif frame.type == 'user' then
        for _, f in ipairs(text_frames('done')) do api.out(f) end
      end
    end
    assert.equals('done', request().content[1].text)
    local frames = vim.tbl_filter(function(f) return f.type ~= 'control_response' end, sent())
    assert.same({ 'user', 'assistant', 'user', 'assistant', 'user' }, vim.tbl_map(function(f) return f.type end, frames))
    assert.same({ false, true, false, true, true }, { frames[1].shouldQuery, frames[1].text_not_typed, frames[3].shouldQuery,
      frames[5].text_not_typed, frames[5].shouldQuery })
    assert.is_nil(frames[2].shouldQuery)
    assert.equals('mcp__straps__read', frames[2].message.content[1].name)
    assert.same({ { type = 'text', text = 'answer' } }, frames[4].message.content)
    assert.equals('ok �', frames[3].message.content[1].content)
    assert.same({ 1, 2, 'ack' }, vim.list_slice(seen, 1, 3))
  end)

  it('fails when claude ends output before acknowledging history, with the stderr tail', function()
    req.messages = { { role = 'user', content = 'a' }, { role = 'assistant', content = 'b' }, { role = 'user', content = 'c' } }
    scenario.on_write = function(_, api)
      api.err(string.rep('x', 3000) .. 'boom')
      api.eof()
      api.exit(2)
    end
    local err = err_of(request)
    assert.matches('^straps claudecode: Claude Code did not acknowledge history %(exit code 2, signal 0%); stderr: x+boom$', err)
    assert.is_true(#err < 2300)
    assert.equals(1, #writes)
  end)

  it('writes nothing after claude has exited', function()
    req.messages = { { role = 'user', content = 'a' }, { role = 'assistant', content = 'b' }, { role = 'user', content = 'c' } }
    scenario.on_write = function(_, api)
      api.mark_exited()
      api.out({ type = 'result', subtype = 'success', num_turns = 0 })
      api.eof()
      api.exit(1)
    end
    assert.has_error(request, 'straps claudecode: Claude Code returned an incomplete response (exit code 1, signal 0)')
  end)

  it('rejects history that claude does not accept', function()
    req.messages = { { role = 'user', content = 'a' }, { role = 'assistant', content = 'b' }, { role = 'user', content = 'c' } }
    scenario.on_write = function(_, api)
      api.out({ type = 'result', subtype = 'success', num_turns = 1, result = 'no' })
    end
    assert.has_error(request, 'straps claudecode: Claude Code rejected conversation history: no')
    assert.is_true(group_killed())
  end)

  it('answers MCP requests on stdin and keeps stdin open until the result', function()
    req.tools = { { name = 'read', description = 'Read a file', input_schema = { type = 'object', properties = vim.empty_dict() } } }
    local open_at_result
    scenario.on_write = function(frame, api)
      if frame.type ~= 'user' then return end
      api.out({ type = 'control_request', request_id = 'a', request = { subtype = 'mcp_message', server_name = 'straps',
        message = { jsonrpc = '2.0', id = 0, method = 'initialize', params = { protocolVersion = '2025-11-25' } } } })
      api.out({ type = 'control_request', request_id = 'b', request = { subtype = 'mcp_message', server_name = 'straps',
        message = { jsonrpc = '2.0', method = 'notifications/initialized' } } })
      api.out({ type = 'control_request', request_id = 'c', request = { subtype = 'mcp_message', server_name = 'straps',
        message = { jsonrpc = '2.0', id = 'x1', method = 'tools/list' } } })
      api.out({ type = 'control_request', request_id = 'd', request = { subtype = 'mcp_message', server_name = 'straps',
        message = { jsonrpc = '2.0', id = 2, method = 'tools/call', params = { name = 'read' } } } })
      api.out({ type = 'control_request', request_id = 'e', request = { subtype = 'mcp_message', server_name = 'other',
        message = { jsonrpc = '2.0', id = 3, method = 'tools/list' } } })
      api.out({ type = 'control_request', request_id = 'f', request = { subtype = 'can_use_tool' } })
      local frames = text_frames('ok')
      for i = 1, #frames - 1 do api.out(frames[i]) end
      later(function() open_at_result = not stdin_closed end)
      api.out(frames[#frames])
    end
    assert.equals('ok', request().content[1].text)
    assert.is_true(open_at_result)
    assert.same({ mcpServers = { straps = { type = 'sdk', name = 'straps' } } }, vim.json.decode(arg(main_launch(), '--mcp-config')))
    local replies = {}
    for _, f in ipairs(sent()) do if f.type == 'control_response' then replies[f.response.request_id] = f.response end end
    assert.same({ protocolVersion = '2025-11-25', capabilities = { tools = vim.empty_dict() }, serverInfo = { name = 'straps', version = '1' } },
      replies.a.response.mcp_response.result)
    assert.truthy(writes[2]:find('"tools":{}', 1, true))
    assert.equals(0, replies.a.response.mcp_response.id)
    assert.same(vim.empty_dict(), replies.b.response.mcp_response.result)
    assert.truthy(writes[3]:find('"result":{}', 1, true))
    assert.same({ { name = 'read', description = 'Read a file', inputSchema = { type = 'object', properties = vim.empty_dict() } } },
      replies.c.response.mcp_response.result.tools)
    assert.equals('x1', replies.c.response.mcp_response.id)
    assert.equals(-32601, replies.d.response.mcp_response.error.code)
    assert.equals('error', replies.e.subtype)
    assert.equals('error', replies.f.subtype)
  end)

  it('returns denied tool calls, including a zero-argument tool with an empty partial_json', function()
    req.tools = { { name = 'read', description = 'Read', input_schema = { type = 'object' } } }
    use(tool_frames(vim.empty_dict(), { '' }), 1)
    local result = request()
    assert.same({ { type = 'tool_use', name = 'read', id = 'toolu_1', input = vim.empty_dict() } }, result.content)
    assert.is_false(vim.islist(result.content[1].input))
    assert.equals('tool_use', result.stop_reason)
    use(tool_frames({ path = 'a', skip = vim.NIL }, { '{"path":', '"a","skip":null}' }), 1)
    assert.same({ path = 'a', skip = vim.NIL }, request().content[1].input)
    local frames = tool_frames({ x = 1 }, { '{"x":1}' })
    table.insert(frames, 5, event({ type = 'content_block_start', index = 1, content_block = { type = 'text', text = '' } }))
    table.insert(frames, 6, event({ type = 'content_block_delta', index = 1, delta = { type = 'text_delta', text = 'after' } }))
    table.insert(frames, 7, event({ type = 'content_block_stop', index = 1 }))
    use(frames, 1)
    output = {}
    assert.same({ type = 'text', text = 'after', output_index = 1 }, request().content[2])
    assert.same({}, output)
    use(tool_frames({ x = 1 }, { '{"x":1}' }, { x = true }), 1)
    assert.has_error(request, 'straps claudecode: Claude Code did not deny the requested tools')
    use(tool_frames({ x = 1 }, { '[1]' }), 1)
    assert.has_error(request, 'straps claudecode: Claude Code tool input for mcp__straps__read is not an object')
    req.tools = { { name = 'write', description = 'Write', input_schema = { type = 'object' } } }
    use(tool_frames({ x = 1 }, { '{"x":1}' }), 1)
    assert.has_error(request, 'straps claudecode: Unexpected Claude Code tool: mcp__straps__read')
  end)

  it('requires exit code 1 after a tool call and 0 after text, without a signal', function()
    req.tools = { { name = 'read', description = 'Read', input_schema = { type = 'object' } } }
    use(tool_frames({ x = 1 }, { '{"x":1}' }), 0)
    assert.has_error(request, 'straps claudecode: Claude Code exited unexpectedly, expected exit code 1 (exit code 0, signal 0)')
    use(text_frames('yes'), 1)
    assert.has_error(request, 'straps claudecode: Claude Code exited unexpectedly, expected exit code 0 (exit code 1, signal 0)')
    scenario.on_close = function(api) api.eof() api.exit(0, 9) end
    assert.has_error(request, 'straps claudecode: Claude Code exited unexpectedly, expected exit code 0 (exit code 0, signal 9)')
    assert.is_nil(vim.b[ctx.bufnr].straps_provider)
  end)

  it('accepts null error fields', function()
    local frames = text_frames('yes')
    frames[#frames].is_error = vim.NIL
    table.insert(frames, 2, { type = 'assistant', error = vim.NIL, message = { content = {} } })
    use(frames)
    assert.equals('yes', request().content[1].text)
  end)

  it('names the cause of malformed or failed output', function()
    local frames = text_frames('yes')
    local function without(i) local f = vim.deepcopy(frames) table.remove(f, i) return f end
    local cases = {
      { text_frames('yes', 1), 'Claude Code block index out of order' },
      { vim.list_extend(vim.list_slice(frames, 1, 3), vim.list_slice(frames, 2, #frames)), 'Claude Code started a second message' },
      { without(#frames), 'Claude Code returned an incomplete response' },
      { vim.list_extend(vim.deepcopy(frames), frames), 'Unexpected output after Claude Code result' },
      { vim.list_extend({ '{"type":"error"}\n' }, frames), 'Unexpected Claude Code frame: error' },
      { vim.list_extend({ 'not json\n' }, frames), 'Claude Code printed invalid JSON: not json' },
      { { frames[1], frames[2], event({ type = 'error' }) }, 'Unexpected Claude Code stream event: error' },
      { { frames[1], frames[2], frames[3], event({ type = 'content_block_delta', index = 0 }) }, 'Claude Code delta has no content' },
      { vim.list_extend(without(#frames), { '{"type":"result"' }), 'Claude Code returned an incomplete response' },
      { vim.list_extend(without(#frames), { { type = 'result', subtype = 'success', stop_reason = 'end_turn' } }), 'Claude Code result has no usage' },
      { { { type = 'result', subtype = 'success', is_error = true, result = 'model gone', stop_reason = 'stop_sequence' } },
        'Claude Code reported success: model gone' },
      { { { type = 'assistant', error = 'model_not_found', message = { content = { { type = 'text', text = 'No such model' } } } } },
        'Claude Code reported "model_not_found": No such model' },
      { vim.list_extend(without(#frames), { { type = 'result', subtype = 'error_during_execution', errors = { 'bad' } } }),
        'Claude Code reported error_during_execution: ["bad"]' },
    }
    local start, text_start = frames[2], frames[3]
    local function stream(...) return vim.list_extend({ frames[1] }, { ... }) end
    local function text_delta(d) return event({ type = 'content_block_delta', index = 0, delta = d }) end
    vim.list_extend(cases, {
      { stream(text_start), 'Claude Code stream event before message_start' },
      { stream(start, text_start, text_start), 'Claude Code started a block out of order' },
      { stream(start, event({ type = 'content_block_start', index = 0, content_block = { type = 'image' } })), 'Unsupported Claude Code block: image' },
      { stream(start, text_delta({ type = 'text_delta', text = 'x' })), 'Claude Code delta for a closed block' },
      { stream(start, text_start, text_delta({ type = 'input_json_delta', partial_json = '{}' })), 'Invalid Claude Code text delta' },
      { stream(start, event({ type = 'content_block_stop', index = 0 })), 'Claude Code stopped a closed block' },
      { stream(start, text_start, event({ type = 'message_delta', delta = { stop_reason = 'end_turn' } })), 'Claude Code ended a message out of order' },
      { stream(start, event({ type = 'message_delta', delta = {} })), 'Claude Code message has no stop reason' },
      { stream(start, event({ type = 'message_stop' })), 'Claude Code stopped a message out of order' },
      { vim.list_extend(vim.list_slice(frames, 1, 7), { start }), 'Claude Code issued another model request' },
      { vim.list_extend(without(#frames), { { type = 'result', subtype = 'success', stop_reason = 'max_tokens', usage = {} } }),
        'Claude Code returned an incomplete response' },
    })
    local tool_start = event({ type = 'content_block_start', index = 0, content_block = { type = 'tool_use', id = 'toolu_1', name = 'mcp__straps__read', input = vim.empty_dict() } })
    req.tools = { { name = 'read', description = 'Read', input_schema = { type = 'object' } } }
    vim.list_extend(cases, {
      { stream(start, tool_start, text_delta({ type = 'text_delta', text = 'x' })), 'Invalid Claude Code tool input delta' },
      { stream(start, tool_start, text_delta({ type = 'input_json_delta', partial_json = '{' }), event({ type = 'content_block_stop', index = 0 })),
        'Claude Code sent invalid tool input JSON for mcp__straps__read' },
      { stream(start, event({ type = 'content_block_start', index = 0, content_block = { type = 'tool_use', id = '', name = 'mcp__straps__read', input = vim.empty_dict() } }),
        event({ type = 'content_block_stop', index = 0 })), 'Claude Code tool call has no id' },
      { stream(start, tool_start, event({ type = 'content_block_stop', index = 0 }),
        event({ type = 'content_block_start', index = 1, content_block = { type = 'tool_use', id = 'toolu_1', name = 'mcp__straps__read', input = vim.empty_dict() } }),
        event({ type = 'content_block_stop', index = 1 })), 'Claude Code repeated tool call toolu_1' },
    })
    for _, case in ipairs(cases) do
      use(case[1])
      local err = err_of(request)
      assert(err:find('straps claudecode: ' .. case[2], 1, true), case[2] .. ' <> ' .. err)
    end
  end)

  it('checks the claude.ai login', function()
    login = { stdout = vim.json.encode({ loggedIn = true, authMethod = 'claude.ai', apiProvider = 'firstParty', apiKeySource = 'ANTHROPIC_API_KEY' }) }
    assert.has_error(request, 'straps claudecode: Sign in to claude.ai with claude auth login')
    login = { stdout = vim.json.encode({ loggedIn = false, authMethod = 'none', apiKeySource = vim.NIL }), code = 1 }
    assert.has_error(request, 'straps claudecode: Sign in to claude.ai with claude auth login')
    login = { stdout = vim.json.encode({ loggedIn = true, authMethod = 'claude.ai', apiProvider = vim.NIL, apiKeySource = vim.NIL }) }
    assert.equals('yes', request().content[1].text)
    login = { stdout = 'Error: broken\n', stderr = 'config unreadable', code = 2 }
    assert.has_error(request, 'straps claudecode: claude auth status printed no login status (exit code 2, signal 0); stderr: config unreadable. Sign in to claude.ai with claude auth login')
    login = 'throw'
    assert.matches('^straps claudecode: could not start claude auth status: .*spawn failed$', err_of(request))
    claudecode.login_timeout_ms, login = 20, 'hang'
    local before = #launches
    assert.has_error(request, 'straps claudecode: claude auth status did not finish within 20 ms')
    assert.equals(before + 1, #launches)
    assert.is_true(group_killed(#launches))
  end)

  it('removes the private directory after login and spawn failures', function()
    local dirs = {}
    local mkdir = vim.fn.mkdir
    vim.fn.mkdir = function(dir, ...) dirs[#dirs + 1] = dir return mkdir(dir, ...) end
    login = { stdout = '{}' }
    pcall(request)
    login, scenario.throw = logged_in(), true
    local err = err_of(request)
    vim.fn.mkdir = mkdir
    assert.matches('^straps claudecode: could not start claude: .*no such file$', err)
    assert.equals(2, #dirs)
    for _, dir in ipairs(dirs) do assert.equals(0, vim.fn.isdirectory(dir)) end
  end)

  it('reports a stdout read error', function()
    scenario.on_write = function(_, api) later(function() api.launch.opts.stdout('EIO', nil) end) end
    assert.has_error(request, 'straps claudecode: could not read Claude Code output: EIO')
    assert.is_true(group_killed())
  end)

  it('fails when claude does not exit after its result', function()
    claudecode.grace_ms = 20
    scenario.on_close = function() end
    assert.has_error(request, 'straps claudecode: Claude Code did not exit within 20 ms')
    assert.is_true(group_killed())
    assert.equals(1, closed)
  end)

  it('reports a partial line left after the result', function()
    scenario.on_close = function(api) api.eof() api.exit(0) end
    local respond_text = scenario.on_write
    scenario.on_write = function(frame, api)
      respond_text(frame, api)
      api.raw('{"type":')
    end
    assert.has_error(request, 'straps claudecode: Claude Code output ended mid-line (exit code 0, signal 0)')
  end)

  it('kills the process group on cancellation and ignores later output', function()
    scenario.on_write = function(_, api)
      later(function()
        local before = timers
        cancelled = true
        cancel()
        api.raw('{"type":"system"}\n')
        api.eof()
        later(function() scenario.after = timers - before end)
      end)
    end
    assert.equals('cancelled', request().stop_reason)
    vim.wait(100, function() return scenario.after ~= nil end, 5)
    assert.equals(0, scenario.after)
    assert.is_true(group_killed())
    assert.equals(1, closed)
    assert.is_nil(vim.b[ctx.bufnr].straps_provider)
  end)

  it('kills the process group when the run was cancelled before on_cancel registration', function()
    local seen = false
    scenario.on_start = function()
      cancel_now = true
      seen = true
    end
    assert.equals('cancelled', request().stop_reason)
    assert.is_true(seen)
    assert.is_true(group_killed())
  end)

  it('kills a process without close', function()
    scenario.no_close = true
    scenario.on_write = function() later(function() cancelled = true cancel() end) end
    assert.equals('cancelled', request().stop_reason)
    assert.is_true(group_killed())
    assert.equals(0, closed)
  end)

  it('cleans up when the await returns nothing', function()
    nil_await = 2
    scenario.on_write = function() end
    assert.equals('cancelled', request().stop_reason)
    assert.is_true(group_killed())
    nil_await, awaits = 1, 0
    login = 'hang'
    assert.equals('cancelled', request().stop_reason)
    assert.is_true(group_killed(#launches))
  end)

  it('terminates a stalled request', function()
    local old = straps.config.request_timeout_ms
    straps.config.request_timeout_ms = 20
    scenario.on_write = function() end
    local ok, err = pcall(request)
    straps.config.request_timeout_ms = old
    assert.is_false(ok)
    assert.equals('straps claudecode: request timed out', err)
    assert.is_true(group_killed())
  end)
end)
