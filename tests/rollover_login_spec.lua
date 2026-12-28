local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.rtp:prepend(root)
package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path
vim.env.XDG_CONFIG_HOME, vim.env.OPENAI_API_KEY = vim.fn.tempname(), nil
local entry = { id = 'login-fixture', context = 36096, max_output = 4096 }
require('straps').setup({ provider = 'openai', openai_model = entry.id, gzip = false, max_tokens = 4096, openai_models = { entry } })
local state, loop, registry, oauth = require('straps.state'), require('straps.loop'), require('straps.registry'), require('straps.oauth')
local api = vim.api

local function define(name, source) registry.define({ name = name, kind = 'fn', source = source }) end
local function send(buf, text)
  api.nvim_buf_set_lines(buf, state.draft_row(buf) + 1, -1, false, { text })
  api.nvim_feedkeys(api.nvim_replace_termcodes('<CR>', true, false, true), 'mx', false)
end

local tokens = 0
local function access(account)
  tokens = tokens + 1
  local claims = vim.json.encode({ n = tokens, [oauth.JWT_AUTH_CLAIM] = { chatgpt_account_id = account } })
  return 'h.' .. vim.base64.encode(claims):gsub('=', ''):gsub('+', '-'):gsub('/', '_') .. '.s'
end

local kinds = {
  oauth = { store = 'fn.openai_oauth_credential', fields = { client_id = 'client', scopes = { oauth.DIRECT_TOKEN_SCOPE } } },
  codex = { store = 'fn.openai_codex_credential', fields = { account_id = 'account' } },
}

local function run_with_refresh(kind, stage, opts)
  opts = opts or {}
  local dir = vim.fn.tempname()
  require('straps').config.session_dir = dir
  define('fn.system_prompt', "return function() return 'system' end")
  define('fn.build_tools', 'return function() return {} end')
  define('fn.openai_oauth_post', 'return function(_, done) return _G.token_request(done) end')
  for _, other in pairs(kinds) do registry.call(other.store, false) end
  local store = kinds[kind].store
  registry.call(store, vim.tbl_extend('force', kinds[kind].fields,
    { access = access('account'), refresh = 'refresh', expires = oauth.now_ms() + 3600000 }))
  local buf = state.new_session()
  require('straps.ui').show_session(buf, 'none')

  local lookups, posts, summaries, answers, rejected = 0, 0, 0, {}, false
  local call, system = registry.call, vim.system
  local function expire(expires)
    local cred = call(store)
    cred.expires = expires
    if opts.replace then cred.access, cred.account_id, cred.login = access('other'), cred.account_id and 'other', nil end
    call(store, cred)
  end
  registry.call = function(name, ...)
    if name == 'fn.openai_api_key' then
      lookups = lookups + 1
      if lookups == stage then expire(0) end
    end
    return call(name, ...)
  end
  _G.token_request = function(done)
    posts = posts + 1
    vim.defer_fn(function()
      if opts.message then send(buf, 'SENT DURING REFRESH') end
      done({ access_token = access(opts.replace and 'other' or 'account'), refresh_token = 'next', expires_in = 3600, scope = oauth.DIRECT_TOKEN_SCOPE })
    end, 10)
  end
  vim.system = function(argv, options, done)
    if argv[1] ~= vim.fn.exepath('curl') then return system(argv, options, done) end
    local input = vim.json.encode(vim.json.decode(options.stdin).input)
    local summary = input:find('Write a historical handoff', 1, true) ~= nil
    local reject = stage == '401' and not summary and not rejected
    if reject then rejected = true elseif summary then summaries = summaries + 1 else answers[#answers + 1] = input end
    vim.schedule(function()
      if reject then
        if opts.replace then expire(oauth.now_ms() + 3600000) end
        options.stdout(nil, '{"error":{"message":"expired"}}')
        return done({ code = 0, stderr = 'STRAPS_HTTP_STATUS:401\n' })
      end
      local function event(value) options.stdout(nil, 'data: ' .. vim.json.encode(value) .. '\n\n') end
      event({ type = 'response.output_text.delta', output_index = 0, delta = summary and 'SUMMARY' or 'ANSWER' })
      event({ type = 'response.completed', response = { status = 'completed', usage = { input_tokens = 5, output_tokens = 5 } } })
      done({ code = 0, stderr = 'STRAPS_HTTP_STATUS:200\n' })
    end)
    return { kill = function() end }
  end
  local ok, err = pcall(function()
    require('straps.provenance').append(buf, 'history')
    state.append(buf, 'assistant', nil, string.rep('a', 68000))
    send(buf, 'first turn')
    assert(vim.wait(5000, function() return not loop.running(buf) end, 5), 'live run hung')
  end)
  registry.call, vim.system, _G.token_request = call, system, nil
  assert(ok, err)
  assert.are.equal(stage == '401' and opts.replace and 0 or 1, posts)
  return { summaries = summaries, answers = answers, text = table.concat(state.transcript_lines(buf), '\n'),
    draft = state.draft_text(buf) or '', files = #vim.fn.globpath(dir, '*.straps', false, true) }
end

local function identities(buf)
  local ctx = { bufnr = buf, context_prepare = true, cancelled = function() return false end, emit = function() end }
  local p = registry.call('fn.provider', { system = 'system', messages = { { role = 'user', content = 'hi' } }, tools = {} }, ctx)
  local management = require('straps.context_management')
  local enabled = management.enabled
  management.enabled = function() return true end
  local ok, counted = pcall(registry.call, 'fn.provider', { system = 'system', messages = { { role = 'user', content = 'hi' } }, tools = {} }, ctx)
  management.enabled = enabled
  assert(ok, counted)
  return { login = select(4, registry.call('fn.openai_api_key', {})), route = assert(p.route_identity),
    reasoning = assert(p.replay_route.credential), tokens = assert(counted.calibration_identity) }
end

for kind in pairs(kinds) do
  it('keeps every ' .. kind .. ' login identity across two refreshes and changes them for another account', function()
    for _, other in pairs(kinds) do registry.call(other.store, false) end
    local store, account = kinds[kind].store, 'account'
    local function login()
      registry.call(store, vim.tbl_extend('force', kinds[kind].fields, { access = access(account), refresh = 'refresh',
        expires = oauth.now_ms() + 3600000, account_id = kind == 'codex' and account or nil }))
    end
    define('fn.openai_oauth_post', 'return function(_, done) return _G.token_request(done) end')
    _G.token_request = function(done)
      done({ access_token = access(account), refresh_token = 'next', expires_in = 3600, scope = oauth.DIRECT_TOKEN_SCOPE })
    end
    login()
    local buf = state.new_session()
    local first, key = identities(buf), registry.call('fn.openai_api_key', {})
    for _ = 1, 2 do
      local cred = registry.call(store)
      cred.expires = 0
      registry.call(store, cred)
      local refreshed = registry.call('fn.openai_api_key', {})
      assert.are_not.equal(key, refreshed)
      key = refreshed
      assert.are.same(first, identities(buf))
    end
    account = 'other'
    login()
    local changed = identities(buf)
    _G.token_request = nil
    for name, value in pairs(first) do assert.are_not.equal(value, changed[name], name) end
  end)
end

for kind in pairs(kinds) do
  for _, case in ipairs({ { 1, 'the size check' }, { 2, 'the summary check' }, { 3, 'the summary request' }, { 4, 'the successor check' },
    { 5, 'the successor request' }, { '401', 'a rejected successor request' } }) do
    for _, message in ipairs({ false, true }) do
      it(('rolls over when the %s login refreshes for %s%s'):format(kind, case[2], message and ' and a message arrives' or ''), function()
        local run = run_with_refresh(kind, case[1], { message = message })
        assert.is_nil(run.text:match('run error[^\n]*'))
        assert.are.equal(2, run.files)
        assert.are.equal(1, #run.answers)
        assert.are.equal(message and case[1] == 4 and 2 or 1, run.summaries)
        assert.are.equal('', run.draft)
        assert.are.equal(message, run.answers[1]:find('SENT DURING REFRESH', 1, true) ~= nil)
      end)
    end
  end
  it('stops when another ' .. kind .. ' login replaces the stored one during the rollover', function()
    local run = run_with_refresh(kind, 4, { replace = true })
    assert.matches('rollover: provider route changed', run.text, 1, true)
    assert.are.equal(1, run.files)
    assert.are.same({}, run.answers)
  end)
  it('stops when another ' .. kind .. ' login replaces the one that the successor request used', function()
    local run = run_with_refresh(kind, '401', { replace = true })
    assert.matches('rollover: successor request changed', run.text, 1, true)
    assert.are.equal(2, run.files)
    assert.are.same({}, run.answers)
  end)
end
