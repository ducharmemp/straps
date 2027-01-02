local M = { login_timeout_ms = 15000, grace_ms = 5000 }
local PREFIX = 'mcp__straps__'
local TAIL = 2048

local function fail(reason)
  error('straps claudecode: ' .. reason, 0)
end

local function check(condition, reason)
  if not condition then error(reason or 'Invalid Claude Code response', 0) end
end

local function absent(value)
  return value == nil or value == vim.NIL
end

local function scrub(s)
  return require('straps.state').utf8_scrub(s)
end

local function clean(s, limit)
  s = scrub(tostring(s)):gsub('\27%[[%d;?]*[%a@]', ''):gsub('[%z\1-\9\11-\31\127]', '')
  s = vim.trim(s)
  if limit and #s > limit then s = scrub(s:sub(1, limit)) .. '...' end
  return s
end

local function keep_tail(tail, chunk)
  if not chunk then return tail end
  tail = tail .. chunk
  if #tail > TAIL then tail = tail:sub(-TAIL) end
  return tail
end

local function exit_detail(res, tail)
  local text = (' (exit code %s, signal %s)'):format(tostring(res.code), tostring(res.signal))
  local err = clean(tail)
  if err ~= '' then text = text .. '; stderr: ' .. err end
  return text
end

local function prepare(req, ctx, config)
  local buf = ctx.bufnr
  if buf and (vim.b[buf].straps_parent or require('straps.registry').scope_parent(buf)) then fail('child sessions are unsupported') end
  if ctx.context_prepare or ctx.context_isolated or ctx.context_summary then fail('context management is unsupported') end
  if ctx.persistent_images then fail('images are unsupported') end
  local messages = vim.deepcopy(req.messages)
  if #messages % 2 ~= 1 then fail('history must end with a user message') end
  for i, msg in ipairs(messages) do
    if msg.role ~= (i % 2 == 1 and 'user' or 'assistant') then fail('history must alternate user and assistant messages') end
    if msg.role == 'assistant' and type(msg.content) == 'string' then msg.content = { { type = 'text', text = msg.content } } end
    for _, block in ipairs(type(msg.content) == 'table' and msg.content or {}) do
      if block.type == 'text' then
        block.phase = nil
      elseif block.type == 'tool_result' then
        if type(block.content) ~= 'string' then fail('only text tool results are supported') end
      elseif block.type ~= 'tool_use' then
        fail('only text and tool blocks are supported')
      end
    end
  end
  local entry = ctx.model_entry or {}
  local body = { system = req.system or '', tools = req.tools or {}, messages = messages, model = ctx.model,
    max_tokens = config.max_tokens or tonumber(entry.max_output) or config.default_max_tokens, effort = 'off' }
  local effort = (buf and vim.b[buf].straps_effort) or config.effort
  local applies, setting = require('straps.provider').effort_applies('claudecode', entry, effort, config.efforts)
  if applies and entry.thinking == 'adaptive' then body.effort = setting.level end
  if applies and entry.thinking == 'budget' then
    body.budget_tokens = tonumber(setting.budget_tokens)
    if body.budget_tokens >= body.max_tokens then fail('thinking budget must be below max_tokens') end
    body.effort = nil
  end
  return body
end

local function environment(body)
  local env = {}
  for _, key in ipairs({ 'PATH', 'HOME', 'USER', 'LANG', 'LC_ALL', 'TMPDIR', 'CLAUDE_CONFIG_DIR', 'XDG_CONFIG_HOME',
    'XDG_RUNTIME_DIR', 'DBUS_SESSION_BUS_ADDRESS', 'SSL_CERT_FILE', 'SSL_CERT_DIR', 'NODE_EXTRA_CA_CERTS' }) do
    env[key] = vim.env[key]
  end
  env.CLAUDE_CODE_DISABLE_AUTO_MEMORY = '1'
  env.CLAUDE_CODE_DISABLE_CLAUDE_MDS = '1'
  env.CLAUDE_CODE_MAX_RETRIES = '0'
  env.ENABLE_TOOL_SEARCH = 'false'
  env.CLAUDE_CODE_MAX_OUTPUT_TOKENS = tostring(body.max_tokens)
  if body.budget_tokens and body.budget_tokens ~= 0 then
    env.CLAUDE_CODE_DISABLE_ADAPTIVE_THINKING = '1'
    env.MAX_THINKING_TOKENS = tostring(body.budget_tokens)
  elseif body.effort == 'off' then
    env.MAX_THINKING_TOKENS = '0'
  end
  return env
end

local function executable(name)
  local path = vim.fn.exepath(name)
  if path == '' then fail('install ' .. name .. ' on PATH') end
  return vim.fn.fnamemodify(path, ':p')
end

local function mcp_tools(body)
  local tools = {}
  for _, t in ipairs(body.tools) do
    tools[#tools + 1] = { name = t.name, description = t.description, inputSchema = t.input_schema }
  end
  return tools
end

local function arguments(cli, dir, body, tools)
  local servers = vim.empty_dict()
  if #tools > 0 then servers = { straps = { type = 'sdk', name = 'straps' } } end
  local args = { cli, '-p', '--model', body.model, '--input-format', 'stream-json', '--output-format', 'stream-json',
    '--verbose', '--include-partial-messages', '--tools', '', '--setting-sources', '', '--strict-mcp-config',
    '--disable-slash-commands', '--max-turns', '1', '--permission-mode', 'dontAsk', '--no-session-persistence',
    '--mcp-config', vim.json.encode({ mcpServers = servers }), '--system-prompt-file', dir .. '/system.txt' }
  if body.effort ~= nil and body.effort ~= 'off' then
    args[#args + 1] = '--effort'
    args[#args + 1] = body.effort
  end
  return args
end

local function replay_frames(messages)
  local frames = {}
  for i, message in ipairs(messages) do
    local frame = { type = message.role, message = message, parent_tool_use_id = vim.NIL }
    if message.role == 'user' then
      frame.text_not_typed = true
      frame.shouldQuery = i == #messages
    else
      for _, block in ipairs(message.content) do
        if block.type == 'tool_use' then block.name = PREFIX .. block.name end
      end
    end
    frames[#frames + 1] = { line = scrub(vim.json.encode(frame)), ack = frame.shouldQuery == false }
  end
  return frames
end

local function reported(frame)
  local detail = frame.result
  if absent(detail) and not absent(frame.errors) then detail = vim.json.encode(frame.errors) end
  return absent(detail) and '' or ': ' .. clean(detail, 500)
end

local function assistant_text(frame)
  local parts = {}
  local message = type(frame.message) == 'table' and frame.message or {}
  for _, block in ipairs(type(message.content) == 'table' and message.content or {}) do
    if type(block) == 'table' and type(block.text) == 'string' then parts[#parts + 1] = block.text end
  end
  return #parts > 0 and ': ' .. clean(table.concat(parts, ' '), 500) or ''
end

function M.stream(messages, tools, send, emit)
  local self = { done = false }
  local frames, sent, waiting = replay_frames(messages), 0, false
  local names = {}
  for _, t in ipairs(tools) do names[PREFIX .. t.name] = true end
  local blocks, denials = {}, {}
  local current, reason, index, fragments
  local started, stopped, next_index = false, false, 0

  local function advance()
    while not waiting and sent < #frames do
      sent = sent + 1
      send(frames[sent].line)
      waiting = frames[sent].ack
    end
  end

  local function control(frame)
    local req = frame.request
    if type(req) == 'table' and req.subtype == 'mcp_message' and req.server_name == 'straps' and type(req.message) == 'table' then
      local m = req.message
      local reply
      if absent(m.id) then
        reply = { jsonrpc = '2.0', result = vim.empty_dict() }
      elseif m.method == 'initialize' then
        local params = type(m.params) == 'table' and m.params or {}
        reply = { jsonrpc = '2.0', id = m.id, result = { protocolVersion = params.protocolVersion,
          capabilities = { tools = vim.empty_dict() }, serverInfo = { name = 'straps', version = '1' } } }
      elseif m.method == 'tools/list' then
        reply = { jsonrpc = '2.0', id = m.id, result = { tools = tools } }
      else
        reply = { jsonrpc = '2.0', id = m.id, error = { code = -32601, message = 'Straps owns tool execution' } }
      end
      send(scrub(vim.json.encode({ type = 'control_response',
        response = { subtype = 'success', request_id = frame.request_id, response = { mcp_response = reply } } })))
    else
      send(scrub(vim.json.encode({ type = 'control_response',
        response = { subtype = 'error', request_id = frame.request_id, error = 'Straps does not support this control request' } })))
    end
  end

  local function acknowledge(frame)
    if frame.type == 'result' then
      check(frame.subtype == 'success' and frame.num_turns == 0 and frame.is_error ~= true,
        'Claude Code rejected conversation history' .. reported(frame))
      waiting = false
      advance()
    else
      check(frame.type == 'system' or frame.type == 'rate_limit_event', 'Unexpected inference during replay: ' .. tostring(frame.type))
    end
  end

  local function finish(frame)
    local subtype = frame.subtype
    local denied = #denials > 0 and subtype == 'error_max_turns'
    check(denied or (frame.is_error ~= true and (subtype == 'success' or subtype == 'error_max_turns')),
      ('Claude Code reported %s%s'):format(tostring(subtype), reported(frame)))
    check(stopped and #blocks > 0 and frame.stop_reason == reason, 'Claude Code returned an incomplete response')
    if #denials > 0 then
      check(reason == 'tool_use' and subtype == 'error_max_turns' and vim.deep_equal(frame.permission_denials, denials),
        'Claude Code did not deny the requested tools')
    else
      check(reason == 'end_turn' and subtype == 'success', 'Claude Code request failed: ' .. tostring(subtype) .. ', stop reason ' .. tostring(reason))
    end
    check(type(frame.usage) == 'table', 'Claude Code result has no usage')
    self.result = { type = 'result', content = blocks, stop_reason = reason, complete = true, usage = frame.usage }
    self.done = true
  end

  local function stream_event(event)
    check(type(event) == 'table', 'Claude Code stream event has no event')
    local kind = event.type
    check(not stopped, 'Claude Code issued another model request')
    if kind == 'message_start' then
      check(not started, 'Claude Code started a second message')
      started = true
      return
    end
    check(started, 'Claude Code stream event before message_start')
    if kind == 'content_block_start' then
      check(current == nil and not reason, 'Claude Code started a block out of order')
      current = event.content_block
      index = event.index
      check(type(current) == 'table', 'Claude Code block has no content')
      check(type(index) == 'number' and index == next_index, 'Claude Code block index out of order')
      next_index = next_index + 1
      check(current.type == 'text' or current.type == 'tool_use' or current.type == 'thinking' or current.type == 'redacted_thinking',
        'Unsupported Claude Code block: ' .. tostring(current.type))
      fragments = {}
    elseif kind == 'content_block_delta' then
      check(current and event.index == index, 'Claude Code delta for a closed block')
      local delta = event.delta
      check(type(delta) == 'table', 'Claude Code delta has no content')
      if current.type == 'text' then
        check(delta.type == 'text_delta' and type(delta.text) == 'string', 'Invalid Claude Code text delta')
        fragments[#fragments + 1] = delta.text
        if #denials == 0 then emit({ type = 'text_delta', text = delta.text, output_index = index }) end
      elseif current.type == 'tool_use' then
        check(delta.type == 'input_json_delta' and type(delta.partial_json) == 'string', 'Invalid Claude Code tool input delta')
        fragments[#fragments + 1] = delta.partial_json
      end
    elseif kind == 'content_block_stop' then
      check(current and event.index == index, 'Claude Code stopped a closed block')
      if current.type == 'text' then
        local text = type(current.text) == 'string' and current.text or ''
        blocks[#blocks + 1] = { type = 'text', text = text .. table.concat(fragments), output_index = index }
      elseif current.type == 'tool_use' then
        local name, id = current.name, current.id
        check(type(name) == 'string' and names[name], 'Unexpected Claude Code tool: ' .. tostring(name))
        check(type(id) == 'string' and id ~= '', 'Claude Code tool call has no id')
        for _, d in ipairs(denials) do check(d.tool_use_id ~= id, 'Claude Code repeated tool call ' .. id) end
        local joined, data = table.concat(fragments), current.input
        if joined ~= '' then
          local ok, decoded = pcall(vim.json.decode, joined)
          check(ok, 'Claude Code sent invalid tool input JSON for ' .. name)
          data = decoded
        end
        check(type(data) == 'table' and not vim.islist(data), 'Claude Code tool input for ' .. name .. ' is not an object')
        denials[#denials + 1] = { tool_name = name, tool_use_id = id, tool_input = data }
        blocks[#blocks + 1] = { type = 'tool_use', name = name:sub(#PREFIX + 1), id = id, input = data }
      end
      current = nil
    elseif kind == 'message_delta' then
      check(current == nil and not reason, 'Claude Code ended a message out of order')
      check(type(event.delta) == 'table' and type(event.delta.stop_reason) == 'string', 'Claude Code message has no stop reason')
      reason = event.delta.stop_reason
    elseif kind == 'message_stop' then
      check(reason and current == nil, 'Claude Code stopped a message out of order')
      stopped = true
    else
      error('Unexpected Claude Code stream event: ' .. tostring(kind), 0)
    end
  end

  function self.start()
    advance()
  end

  function self.line(line)
    local ok, frame = pcall(vim.json.decode, line)
    check(ok and type(frame) == 'table', 'Claude Code printed invalid JSON: ' .. clean(line, 200))
    check(not self.done, 'Unexpected output after Claude Code result')
    if frame.type == 'control_request' then return control(frame) end
    if frame.type == 'assistant' and not absent(frame.error) then
      error('Claude Code reported ' .. clean(vim.json.encode(frame.error), 200) .. assistant_text(frame), 0)
    end
    if waiting then return acknowledge(frame) end
    if frame.type == 'result' then return finish(frame) end
    if frame.type == 'stream_event' then return stream_event(frame.event) end
    check(frame.type == 'system' or frame.type == 'assistant' or frame.type == 'user' or frame.type == 'rate_limit_event',
      'Unexpected Claude Code frame: ' .. tostring(frame.type))
  end

  function self.eof_reason()
    if waiting or sent < #frames then return 'Claude Code did not acknowledge history' end
    if not self.done then return 'Claude Code returned an incomplete response' end
  end

  return self
end

local function kill_group(proc)
  if proc and proc.pid then pcall(vim.uv.kill, -proc.pid, 'sigkill') end
end

local function close_proc(proc)
  if proc and proc.close then pcall(proc.close, proc) end
end

local function close_timer(timer)
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

local function login_check(ctx, cli, dir, env)
  local job = { finished = false }
  function job.finish(value)
    if job.finished then return end
    job.finished = true
    close_timer(job.timer)
    if value == nil or value.error then
      kill_group(job.proc)
      close_proc(job.proc)
    end
    if job.resolve then job.resolve(value) end
  end
  job.timer = assert(vim.uv.new_timer())
  local result = ctx.await(function(resolve)
    job.resolve = resolve
    local out, tail = {}, ''
    local ok, proc = pcall(vim.system, { cli, '--setting-sources', '', 'auth', 'status' }, {
      cwd = dir, env = env, clear_env = true, detach = true,
      stdout = function(_, chunk) if chunk and not job.finished then out[#out + 1] = chunk end end,
      stderr = function(_, chunk) tail = keep_tail(tail, chunk) end,
    }, function(res)
      if job.finished then return end
      job.finish({ code = res.code, signal = res.signal, stdout = table.concat(out), tail = tail })
    end)
    if not ok then return job.finish({ error = 'could not start claude auth status: ' .. clean(proc, 500) }) end
    job.proc = proc
    job.timer:start(M.login_timeout_ms, 0, function()
      job.finish({ error = ('claude auth status did not finish within %d ms'):format(M.login_timeout_ms) })
    end)
    ctx.on_cancel(function() job.finish(nil) end)
  end)
  job.finish(nil)
  if result == nil or ctx.cancelled() then return nil end
  if result.error then fail(result.error) end
  local ok, login = pcall(vim.json.decode, result.stdout)
  if not ok or type(login) ~= 'table' or vim.islist(login) then
    fail('claude auth status printed no login status' .. exit_detail(result, result.tail) .. '. Sign in to claude.ai with claude auth login')
  end
  if not (login.loggedIn == true and login.authMethod == 'claude.ai'
    and (absent(login.apiProvider) or login.apiProvider == 'firstParty')
    and (absent(login.apiKeySource) or login.apiKeySource == 'none')) then
    fail('Sign in to claude.ai with claude auth login')
  end
  return true
end

local function converse(ctx, cli, dir, env, body, idle)
  local tools = mcp_tools(body)
  local job = { finished = false, closed = false }
  local pending, tail = '', ''
  local stream

  function job.finish(value)
    if job.finished then return end
    job.finished = true
    job.closed = true
    close_timer(job.idle)
    close_timer(job.grace)
    kill_group(job.proc)
    close_proc(job.proc)
    if job.resolve then job.resolve(value) end
  end

  local function guard(fn)
    return function(...)
      if job.finished then return end
      local ok, err = pcall(fn, ...)
      if not ok then job.finish({ error = clean(err) }) end
    end
  end

  local function send(line)
    if job.closed or (job.proc.is_closing and job.proc:is_closing()) then return end
    local ok, err = pcall(job.proc.write, job.proc, line .. '\n')
    if not ok then error('could not write to Claude Code: ' .. tostring(err), 0) end
  end

  local function close_stdin()
    if job.closed then return end
    job.closed = true
    pcall(job.proc.write, job.proc, nil)
  end

  local function start_grace()
    if job.grace then return end
    job.grace = assert(vim.uv.new_timer())
    job.grace:start(M.grace_ms, 0, guard(function()
      local why = job.eof_reason and ': ' .. job.eof_reason or ''
      job.finish({ error = ('Claude Code did not exit within %d ms%s'):format(M.grace_ms, why) })
    end))
  end

  local function reset_idle()
    if idle <= 0 or not job.idle then return end
    job.idle:stop()
    job.idle:start(idle, 0, guard(function() job.finish({ error = 'request timed out' }) end))
  end

  local function stdout(err, chunk)
    if err then return job.finish({ error = 'could not read Claude Code output: ' .. clean(err, 500) }) end
    if not chunk then
      close_timer(job.idle)
      job.eof_reason = stream.eof_reason() or (pending ~= '' and 'Claude Code output ended mid-line' or nil)
      return start_grace()
    end
    if stream.done then
      pending = pending .. chunk
      check(not pending:find('\n', 1, true), 'Unexpected output after Claude Code result')
      return
    end
    reset_idle()
    if ctx.activity then ctx.activity() end
    pending = pending .. chunk
    while not job.finished do
      local newline = pending:find('\n', 1, true)
      if not newline then break end
      local line = pending:sub(1, newline - 1)
      pending = pending:sub(newline + 1)
      stream.line(line)
      if stream.done then
        close_timer(job.idle)
        close_stdin()
        start_grace()
        check(pending == '' or not pending:find('\n', 1, true), 'Unexpected output after Claude Code result')
        return
      end
    end
  end

  local function on_exit(res)
    if job.eof_reason then return job.finish({ error = job.eof_reason .. exit_detail(res, tail) }) end
    local want = stream.result.stop_reason == 'tool_use' and 1 or 0
    if res.signal ~= 0 or res.code ~= want then
      return job.finish({ error = ('Claude Code exited unexpectedly, expected exit code %d'):format(want) .. exit_detail(res, tail) })
    end
    job.finish(stream.result)
  end

  local argv = arguments(cli, dir, body, tools)
  if idle > 0 then job.idle = assert(vim.uv.new_timer()) end
  local result = ctx.await(function(resolve)
    job.resolve = resolve
    local ok, proc = pcall(vim.system, argv, {
      cwd = dir, env = env, clear_env = true, detach = true, stdin = true,
      stdout = guard(stdout),
      stderr = function(_, chunk) tail = keep_tail(tail, chunk) end,
    }, guard(on_exit))
    if not ok then return job.finish({ error = 'could not start claude: ' .. clean(proc, 500) }) end
    job.proc = proc
    reset_idle()
    guard(function()
      stream = M.stream(body.messages, tools, send, ctx.emit)
      stream.start()
    end)()
    ctx.on_cancel(function() job.finish({ cancelled = true }) end)
  end)
  job.finish(nil)
  if result == nil or result.cancelled or ctx.cancelled() then return { stop_reason = 'cancelled', content = {} } end
  if result.error then fail(result.error) end
  return result
end

function M.request(req, ctx)
  local config = require('straps').config
  local body = prepare(req, ctx, config)
  if ctx.cancelled() then return { stop_reason = 'cancelled', content = {} } end
  if vim.fn.has('win32') == 1 then fail('requires a POSIX host') end
  local cli = executable('claude')
  local env = environment(body)
  local idle = tonumber(config.request_timeout_ms) or 300000
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, 'p', 448)
  local ok, result = pcall(function()
    local file = assert(io.open(dir .. '/system.txt', 'wb'))
    file:write(scrub(body.system))
    file:close()
    if not login_check(ctx, cli, dir, env) then return { stop_reason = 'cancelled', content = {} } end
    if ctx.cancelled() then return { stop_reason = 'cancelled', content = {} } end
    return converse(ctx, cli, dir, env, body, idle)
  end)
  vim.fn.delete(dir, 'rf')
  if not ok then error(result, 0) end
  return result
end

return M
