local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.rtp:prepend(root)
package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
local cfg = require('straps').setup({ model = 'fixture', models = { { id = 'fixture', context = 8000 } }, gzip = false }).config
local rollover, registry = require('straps.rollover'), require('straps.registry')
local store, provenance = require('straps.rollover_store'), require('straps.provenance')
local api, call, capture, system = vim.api, registry.call, store.capture, vim.system
local buf, ctx, prepared, replay, calls
local function check(label, actual, expected)
  if vim.env.STRAPS_USAGE_COUNTERFACTUAL == label then expected = { label } end
  assert(vim.deep_equal(actual, expected), label .. ': ' .. vim.inspect(actual))
end
local function record(usage, extra)
  rollover.record(buf, rollover.observe(prepared, usage, #vim.json.encode(prepared.body) + (extra or 0)))
end
local function decision()
  local req = prepared.provider == 'openai' and { messages = prepared.body.input } or prepared.body
  local ok, err = pcall(rollover.prepare, buf, ctx, req, function() return true end, function() return replay end)
  if ok then return 'ordinary' end
  if tostring(err):find('summary dispatched', 1, true) then return 'dispatch' end
  if tostring(err):find('summary input allowance', 1, true) then return 'oversize' end
  error(err)
end
local function message(text) return { role = 'user', content = { { type = 'text', text = text } } } end

describe('ordinary rollover usage', function()
  before_each(function()
    buf = api.nvim_create_buf(false, false)
    api.nvim_buf_set_name(buf, vim.fn.tempname() .. '.straps')
    local text = ('a'):rep(21000)
    api.nvim_buf_set_lines(buf, 0, -1, false, provenance.user_lines(text, true))
    ctx = { bufnr = buf, cancelled = function() return false end }
    replay, calls = 0, 0
    prepared = { provider = 'anthropic', model = 'fixture', route = 'anthropic', route_identity = 'A', replay_route = {},
      model_entry = cfg.models[1], body = { messages = { message(text) } } }
    store.capture = function() return { lines = require('straps.state').transcript_lines(buf) } end
    registry.call = function(name, req, context, ...)
      if name ~= 'fn.provider' then return call(name, req, context, ...) end
      local body = prepared.provider == 'openai' and { input = req.messages } or req
      local p = vim.tbl_extend('force', prepared, { body = body })
      if context.context_prepare then return p end
      context.rollover_guard(p)
      calls = calls + 1
      error('summary dispatched')
    end
  end)
  after_each(function()
    registry.call, store.capture, vim.system = call, capture, system
    api.nvim_buf_delete(buf, { force = true })
  end)
  it('uses cached input and additions to size the summary at pressure', function()
    prepared.body.messages[1].content[1].cache_control = { type = 'ephemeral' }
    record({ input_tokens = 0, cache_read_input_tokens = 5200, cache_creation_input_tokens = 1700 })
    prepared.body.messages[1].content[1].cache_control = nil
    prepared.body.messages[2] = message('small')
    check('cached', decision(), 'ordinary')
    prepared.body.messages[3] = message(('x'):rep(800))
    check('summary', decision(), 'dispatch')
    check('summary_calls', calls, 1)
  end)
  it('uses the prepared history even when raw transcript text differs', function()
    prepared.body.messages[2] = vim.deepcopy(prepared.body.messages[1])
    record({ input_tokens = 7200 })
    api.nvim_buf_set_lines(buf, -1, -1, false, { ('z'):rep(3000) })
    check('unmatched', decision(), 'dispatch')
  end)
  it('uses the Codex input prefix and reserves output space', function()
    prepared.provider, prepared.route = 'openai', 'codex'
    prepared.output_reserve = 100
    local a, b = ('a'):rep(10500), ('b'):rep(10500)
    api.nvim_buf_set_lines(buf, 0, -1, false, provenance.user_lines(a .. b, true))
    prepared.body = { input = { { role = 'user', content = a }, { type = 'function_call_output', output = b } } }
    record({ input_tokens = 7109 })
    check('codex_below', decision(), 'ordinary')
    record({ input_tokens = 7110 })
    check('codex_summary', decision(), 'dispatch')
    prepared.body.input[1], prepared.body.input[2] = prepared.body.input[2], prepared.body.input[1]
    check('reverse', decision(), 'oversize')
  end)
  it('charges the handoff instruction against the observed ordinary request', function()
    api.nvim_buf_set_lines(buf, 0, -1, false, provenance.user_lines('short', true))
    prepared.body = { messages = { message('short') }, system = ('s'):rep(21000) }
    record({ input_tokens = 7999 })
    check('full', decision(), 'oversize')
    check('blocked', calls, 0)
  end)
  for _, field in ipairs({ 'model', 'route', 'account', 'edited' }) do
    it('falls back after changing ' .. field, function()
      record({ input_tokens = 100 })
      if field == 'edited' then prepared.body.messages[1].content[1].text = ('b'):rep(21000)
      else prepared[field == 'account' and 'route_identity' or field] = 'B' end
      check(field, decision(), 'oversize')
    end)
  end
  for label, usage in pairs({ missing = {}, zero = { input_tokens = 0 }, invalid = { input_tokens = 100, cache_read_input_tokens = -1 } }) do
    it('rejects ' .. label .. ' usage', function()
      record(usage)
      check(label, decision(), 'oversize')
    end)
  end
  it('counts replay growth once and charges changed fields and new items', function()
    record({ input_tokens = 7199 }, 5000)
    replay = 5000
    check('replay', decision(), 'ordinary')
    replay = 5001
    check('replay_growth', decision(), 'dispatch')
    replay = 6000
    check('summary_replay', decision(), 'oversize')
    replay = 0
    record({ input_tokens = 7200 })
    check('boundary', decision(), 'dispatch')
    record({ input_tokens = 500 })
    prepared.body.system = ('s'):rep(17000)
    check('fields', decision(), 'oversize')
    prepared.body.system = nil
    prepared.body.messages[2] = message(('m'):rep(17000))
    check('growth', decision(), 'oversize')
  end)
  local function codex(retry, guarded)
    registry.define({ name = 'fn.openai_api_key', kind = 'fn', source = [[return function() return 'key', 'codex', 'A' end]] })
    registry.define({ name = 'fn.openai_codex_refresh', kind = 'fn', source = [[return function(_, done) done({ access='new', account_id='B' }) end]] })
    local attempts, observed = 0, 0
    ctx.model, ctx.on_cancel, ctx.emit = 'fixture', function() end, function() end
    local tokens, identity
    ctx.rollover_observe = function(p, usage, bytes)
      observed = observed + 1
      tokens = rollover.observe(p, usage, bytes).tokens
    end
    if guarded then
      ctx.rollover_guard = function(p)
        identity = identity or p.route_identity
        if identity ~= p.route_identity then error('successor account changed') end
      end
    end
    ctx.await = function(start)
      local value
      start(function(result) value = value or result end)
      vim.wait(2000, function() return value ~= nil end, 5)
      return value
    end
    vim.system = function(_, opts, done)
      attempts = attempts + 1
      vim.schedule(function()
        if retry and attempts == 1 then done({ code = 0, stderr = 'STRAPS_HTTP_STATUS:401\n' }); return end
        local usage = { input_tokens = 50, input_tokens_details = { cached_tokens = 45 } }
        local event = { type = 'response.completed', response = { status = 'completed', output = {}, usage = usage } }
        opts.stdout(nil, 'data: ' .. vim.json.encode(event) .. '\n\n')
        done({ code = 0, stderr = 'STRAPS_HTTP_STATUS:200\n' })
      end)
      return { kill = function() end }
    end
    local ok, resp = pcall(call, 'fn.provider_openai', prepared.body, ctx)
    if not ok and not tostring(resp):find('successor account changed', 1, true) then error(resp) end
    return { attempts, ok and resp.complete or false, observed, tokens }
  end
  it('counts cached Codex usage once', function()
    check('codex', codex(false), { 1, true, 1, 50 })
  end)
  it('discards usage after a Codex credential retry changes account', function()
    check('retry', codex(true), { 2, true, 0 })
  end)
  it('guards the successor against an account change before the retry', function()
    check('successor', codex(true, true), { 1, false, 0 })
  end)
end)
