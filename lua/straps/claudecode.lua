local M = {}
local helper = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h') .. '/claudecode.py'

local function fail(reason)
  error('straps claudecode: ' .. reason, 0)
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
  return require('straps.state').utf8_scrub(vim.json.encode(body))
end

local function environment()
  local env = {}
  for _, key in ipairs({ 'PATH', 'HOME', 'USER', 'LANG', 'LC_ALL', 'TMPDIR', 'CLAUDE_CONFIG_DIR', 'XDG_CONFIG_HOME',
    'XDG_RUNTIME_DIR', 'DBUS_SESSION_BUS_ADDRESS', 'SSL_CERT_FILE', 'SSL_CERT_DIR', 'NODE_EXTRA_CA_CERTS' }) do
    env[key] = vim.env[key]
  end
  return env
end

local function executable(name)
  local path = vim.fn.exepath(name)
  if path == '' then fail('install ' .. name .. ' on PATH') end
  return vim.fn.fnamemodify(path, ':p')
end

local function valid_result(event)
  if not (event.complete == true and type(event.content) == 'table' and vim.islist(event.content) and #event.content > 0) then return false end
  local tool = false
  for _, block in ipairs(event.content) do
    if type(block) ~= 'table' then return false end
    if block.type == 'tool_use' then
      if type(block.name) ~= 'string' or block.name == '' or type(block.id) ~= 'string' or block.id == ''
        or type(block.input) ~= 'table' or vim.islist(block.input) then return false end
      tool = true
    elseif block.type ~= 'text' or type(block.text) ~= 'string' then
      return false
    end
  end
  return event.stop_reason == (tool and 'tool_use' or 'end_turn')
end

local function exchange(ctx, argv, payload, idle)
  local env = environment()
  return ctx.await(function(resolve)
    local pending, response, stopped, proc = '', nil, false, nil
    local timer = assert(vim.uv.new_timer())
    local function finish(value, terminate)
      if stopped then return end
      stopped = true
      timer:close()
      if terminate and proc then pcall(proc.kill, proc, 15) end
      resolve(value)
    end
    local function reset()
      if idle > 0 then timer:start(idle, 0, function() finish({ error = 'request timed out' }, true) end) end
    end
    local function stdout(err, chunk)
      if stopped then return end
      if err then return finish({ error = 'could not read helper output' }, true) end
      if not chunk then return end
      reset()
      pending = pending .. chunk
      while true do
        local newline = pending:find('\n', 1, true)
        if not newline then break end
        local ok, event = pcall(vim.json.decode, pending:sub(1, newline - 1))
        pending = pending:sub(newline + 1)
        if not ok or type(event) ~= 'table' or response then
          return finish({ error = 'invalid helper response' }, true)
        elseif event.type == 'text_delta' and type(event.text) == 'string' then
          ctx.emit(event)
        elseif event.type == 'error' then
          response = { error = event.message or 'request failed' }
        elseif event.type == 'result' and valid_result(event) then
          response = event
        else
          return finish({ error = 'incomplete helper response' }, true)
        end
      end
    end
    local ok
    ok, proc = pcall(vim.system, argv, { stdin = payload, stdout = stdout, stderr = false, env = env, clear_env = true }, function(r)
      if pending ~= '' or not response or (not response.error and (r.code ~= 0 or r.signal ~= 0)) then
        return finish({ error = 'helper failed. Check Python and Claude Code with :checkhealth straps.' })
      end
      finish(response)
    end)
    if not ok then return finish({ error = 'could not start python3' }) end
    if stopped then return end
    reset()
    ctx.on_cancel(function() finish({ stop_reason = 'cancelled', content = {} }, true) end)
  end)
end

function M.request(req, ctx)
  local config = require('straps').config
  local payload = prepare(req, ctx, config)
  if ctx.cancelled() then return { stop_reason = 'cancelled', content = {} } end
  if vim.fn.has('win32') == 1 then fail('requires a POSIX host') end
  local argv = { executable('python3'), '-I', helper, executable('claude') }
  local result = exchange(ctx, argv, payload, tonumber(config.request_timeout_ms) or 300000)
  if ctx.cancelled() then return { stop_reason = 'cancelled', content = {} } end
  if result.error then fail(result.error) end
  return result
end

return M
