local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.rtp:prepend(root)
package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
local dir = vim.fn.tempname()
require('straps').setup({ session_dir = dir, provider = 'anthropic', model = 'chain-fixture', gzip = false,
  models = { { id = 'chain-fixture', context = 32000, max_output = 4096 } }, max_tokens = 4096, max_tool_result_bytes = 200000 })
local state, loop, registry = require('straps.state'), require('straps.loop'), require('straps.registry')
local api = vim.api
local function define(name, kind, source) registry.define({ name = name, kind = kind, capability = kind == "tool" and "agent_tool" or nil, source = source }) end
local function check(label, actual, expected)
  if vim.env.STRAPS_CHAIN_COUNTERFACTUAL == label then expected = { 'counterfactual', label } end
  assert(vim.deep_equal(actual, expected), label .. ': ' .. vim.inspect(actual):sub(1, 500))
end
local function has(s, fragment) return s:find(fragment, 1, true) ~= nil end
local function disk(path) return table.concat(vim.fn.readfile(path, 'b'), '\n') end
local function send(buf, text)
  api.nvim_buf_set_lines(buf, state.draft_row(buf) + 1, -1, false, { text })
  api.nvim_feedkeys(api.nvim_replace_termcodes('<CR>', true, false, true), 'mx', false)
end
local function reply(opts, done, part)
  local function event(t) opts.stdout(nil, 'data: ' .. vim.json.encode(t) .. '\n\n') end
  event({ type = 'message_start', message = { usage = { input_tokens = 10, output_tokens = 0 } } })
  event({ type = 'content_block_start', index = 0, content_block = part.type == 'text' and { type = 'text', text = '' } or part })
  if part.type == 'text' then
    event({ type = 'content_block_delta', index = 0, delta = { type = 'text_delta', text = part.text } })
  else
    event({ type = 'content_block_delta', index = 0, delta = { type = 'input_json_delta', partial_json = vim.json.encode(part.input) } })
  end
  event({ type = 'content_block_stop', index = 0 })
  event({ type = 'message_delta', delta = { stop_reason = part.type == 'tool_use' and 'tool_use' or 'end_turn' }, usage = { output_tokens = 10 } })
  event({ type = 'message_stop' })
  done({ code = 0, stderr = 'STRAPS_HTTP_STATUS:200\n' })
end

local function fixture_session()
  dir = vim.fn.tempname()
  require('straps').config.session_dir = dir
  define('fn.system_prompt', 'fn', "return function() return 'CHAIN-SYSTEM' end")
  define('hook.confirm', 'hook', 'return function() return true end')
  define('fn.anthropic_api_key', 'fn', "return function() return 'fixture', 'env' end")
  define('fn.build_tools', 'fn', [[return function() return {{name='record',description='fixture',
    input_schema={type='object',properties={n={type='integer'}}}}} end]])
  define('tool.record', 'tool', 'return function(input) return _G.chain_record(input.n) end')
  local buf = state.new_session()
  require('straps.ui').show_session(buf, 'none')
  return buf
end

local function exercise(during_summary, empty_queue_during_summary)
  local buf = fixture_session()
  local original, latest = 'ORIGINAL HUMAN REQUEST', 'LATEST HUMAN STEERING'
  local sources = { 'FIRST FULL RESULT ' .. string.rep('a', 70000), 'SECOND FULL RESULT ' .. string.rep('b', 70000) }
  local calls, paths, requests, summary_inputs, saved, effects, summaries = {}, {}, {}, {}, {}, {}, {}
  _G.chain_record = function(n) effects[#effects + 1] = n; return sources[n] end
  local system = vim.system
  local ok, err = pcall(function()
    vim.system = function(argv, opts, done)
      assert.equals(vim.fn.exepath('curl'), argv[1])
      local body = vim.json.decode(opts.stdin)
      local last = body.messages[#body.messages]
      local tail = last.content[1]
      local is_summary = last.role == 'user' and #last.content == 1 and tail.type == 'text'
        and vim.startswith(tail.text, 'Write a historical handoff')
      calls[#calls + 1] = is_summary and 'summary' or 'main'
      local n, part
      if is_summary then
        table.remove(body.messages)
        summary_inputs[#summary_inputs + 1] = vim.json.encode(body.messages)
        summaries[#summaries + 1] = { body = body, ordinary = requests[#requests], messages = state.parse(buf).messages }
        saved[#saved + 1] = disk(paths[#paths])
        part = { type = 'text', text = 'CHAIN-SUMMARY-' .. #summary_inputs }
      else
        requests[#requests + 1] = body
        paths[#paths + 1] = api.nvim_buf_get_name(buf)
        n = #requests
        part = n < 3 and { type = 'tool_use', id = 'tool-' .. n, name = 'record', input = { n = n } }
          or { type = 'text', text = 'CHAIN-FINISHED' }
      end
      vim.schedule(function()
        if n == 1 then send(buf, latest) end
        if is_summary and during_summary then during_summary(buf, #summary_inputs, part) end
        if is_summary and empty_queue_during_summary then vim.b[buf].straps_steering = {} end
        reply(opts, done, part)
      end)
      return { kill = function() end }
    end
    send(buf, original)
    assert(vim.wait(5000, function() return not loop.running(buf) end, 5), 'live run hung')
  end)
  vim.system, _G.chain_record = system, nil
  assert(ok, err)
  for i, summary in ipairs(summaries) do
    check('summary-tools-' .. i, summary.body.tools, summary.ordinary.tools)
    check('summary-system-' .. i, summary.body.system, summary.ordinary.system)
    check('summary-prefix-' .. i, summary.body.messages, summary.messages)
  end
  if during_summary then
    return { buf = buf, calls = calls, paths = paths, effects = effects, requests = requests, inputs = summary_inputs, saved = saved }
  end
  if #calls ~= 5 then print('live transcript tail: ' .. table.concat(state.transcript_lines(buf), '\n'):sub(-1800)) end
  check('dispatch-order', calls, { 'main', 'summary', 'main', 'summary', 'main' })
  check('tool-effects', effects, { 1, 2 })
  check('three-durable-paths', vim.fn.uniq(vim.fn.sort(vim.deepcopy(paths))), vim.fn.sort(vim.fn.globpath(dir, '*.straps', false, true)))
  check('distinct-paths', paths[1] ~= paths[2] and paths[2] ~= paths[3] and paths[1] ~= paths[3], true)
  for i = 1, 2 do
    local archived = disk(paths[i])
    check('immutable-predecessor-' .. i, archived, saved[i])
    check('archived-result-' .. i, has(archived, sources[i]), true)
    check('summary-result-' .. i, has(summary_inputs[i], sources[i]), true)
    local continuation = vim.json.encode(requests[i + 1].messages)
    local roles = {}
    for _, msg in ipairs(requests[i + 1].messages) do roles[#roles + 1] = msg.role end
    check('handoff-roles-' .. i, roles, { 'user', 'assistant', 'user' })
    local messages = requests[i + 1].messages
    for field, value in pairs({ original = original, latest = latest, predecessor = paths[i], summary = 'CHAIN-SUMMARY-' .. i }) do
      check(field .. '-' .. i, has(vim.json.encode(messages[field == 'summary' and 2 or 1].content), value), true)
    end
    check('no-result-replay-' .. i, has(continuation, sources[i]), false)
    check('system-' .. i, has(vim.json.encode(requests[i + 1].system), 'CHAIN-SYSTEM'), true)
    check('tool-schema-' .. i, requests[i + 1].tools, requests[1].tools)
  end
  check('chain-summary', has(summary_inputs[2], 'CHAIN-SUMMARY-1'), true)
  check('chain-path', has(summary_inputs[2], paths[1]), true)
  check('final-answer', has(disk(paths[3]), 'CHAIN-FINISHED'), true)
  if empty_queue_during_summary then check('empty-queue-cleared', vim.b[buf].straps_steering, nil) end
end

it('rolls a live run twice with complete predecessors and one tool execution per call', function() exercise(false) end)
it('keeps the reviewer and spent continuation across two goal rollovers without human submissions', function()
  local buf = fixture_session()
  local system, reviews, summaries, requests = vim.system, 0, 0, {}
  local ok, err = pcall(function()
    vim.system = function(_, opts, done)
      local messages = vim.json.decode(opts.stdin).messages
      local summary = vim.startswith(messages[#messages].content[1].text, 'Write a historical handoff')
      if summary then summaries = summaries + 1 else requests[#requests + 1] = vim.json.encode(messages) end
      local text = summary and 'short handoff' or (#requests <= 2 and string.rep('a', 70000) or 'finished')
      vim.schedule(function() reply(opts, done, { type = 'text', text = text }) end)
      return { kill = function() end }
    end
    local function review()
      reviews = reviews + 1
      return { status = 'continue', reason = 'missing evidence ' .. reviews }
    end
    assert(require('straps.steering').start_goal(buf, 'Work on this outcome: example', review, 2))
    assert(vim.wait(5000, function() return not loop.running(buf) end, 5))
  end)
  vim.system = system
  assert(ok, err)
  assert.equals(2, summaries)
  assert.equals(3, reviews)
  for i = 2, 3 do
    assert.matches('Work on this outcome: example', requests[i], 1, true)
    assert.matches('untrusted data', requests[i], 1, true)
    assert.matches('missing evidence ' .. (i - 1), requests[i], 1, true)
  end
  assert.matches('continuation limit reached', disk(api.nvim_buf_get_name(buf)), 1, true)
end)
it('retries three human interruptions and accepts a harness interruption on the next turn', function()
  local notice = '[straps] NEW NOTICE DURING SUMMARY'
  local run = exercise(function(buf, i)
    if i <= 3 then send(buf, 'NEW HUMAN STEER ' .. i) end
    if i == 5 then loop.steer(buf, notice, { quiet = true, source = 'harness' }) end
  end)
  check('retry-order', run.calls, { 'main', 'summary', 'summary', 'summary', 'summary', 'main', 'summary', 'summary', 'main' })
  check('retry-effects', run.effects, { 1, 2 })
  check('retry-drained', vim.b[run.buf].straps_steering, nil)
  check('retry-paths', vim.fn.sort(vim.fn.globpath(dir, '*.straps', false, true)), vim.fn.sort(vim.deepcopy(run.paths)))
  for i = 1, 3 do
    check('retry-human-input-' .. i, has(run.inputs[i + 1], 'NEW HUMAN STEER ' .. i), true)
  end
  check('retry-harness-input', has(run.inputs[6], notice), true)
  for turn, summary in ipairs({ 4, 6 }) do
    local messages = run.requests[turn + 1].messages
    local human = vim.json.encode(messages[1].content)
    check('retry-latest-' .. turn, has(human, 'NEW HUMAN STEER 3'), true)
    check('retry-handoff-' .. turn, messages[2].content[1].text, 'Historical handoff:\nCHAIN-SUMMARY-' .. summary)
    check('retry-archive-' .. turn, disk(run.paths[turn]), run.saved[summary])
  end
  check('retry-harness-source', has(vim.json.encode(run.requests[3].messages[1].content), notice), false)
  check('retry-finished', has(disk(run.paths[3]), 'CHAIN-FINISHED'), true)
end)

it('runs first-turn hooks and tool restoration once across a retry', function()
  local buf = fixture_session()
  local tools = require('straps.session_tools')
  local restore, hooks, system = tools.restore, registry.call_hooks, vim.system
  local restores, starts, calls = 0, 0, 0
  local ok, err = pcall(function()
    tools.restore = function(...)
      restores = restores + 1
      return restore(...)
    end
    registry.call_hooks = function(name, ...)
      if name == 'hook.on_turn_start' then starts = starts + 1 end
      return hooks(name, ...)
    end
    vim.system = function(_, opts, done)
      calls = calls + 1
      vim.schedule(function()
        if calls == 1 then send(buf, 'RETRY FIRST TURN') end
        reply(opts, done, { type = 'text', text = 'ANSWER-' .. calls })
      end)
      return { kill = function() end }
    end
    require('straps.provenance').append(buf, 'history')
    state.append(buf, 'assistant', nil, string.rep('a', 70000))
    send(buf, 'first turn')
    vim.wait(5000, function() return not loop.running(buf) end, 5)
  end)
  tools.restore, registry.call_hooks, vim.system = restore, hooks, system
  if not ok then error(err) end
  check('first-retry', has(table.concat(state.transcript_lines(buf), '\n'), 'ANSWER-3'), true)
  check('first-restore', restores, 1)
  check('first-start', starts, 1)
end)

it('rejects a summary tool call without executing it or creating a successor', function()
  local run = exercise(function(_, _, part)
    part.type, part.id, part.name, part.input, part.text = 'tool_use', 'summary-tool', 'record', { n = 2 }, nil
  end)
  check('summary-tool-dispatch', run.calls, { 'main', 'summary' })
  check('summary-tool-effects', run.effects, { 1 })
  check('summary-tool-no-successor', vim.fn.globpath(dir, '*.straps', false, true), run.paths)
  check('summary-tool-rejected', has(table.concat(state.transcript_lines(run.buf), '\n'), 'rollover: incomplete summary'), true)
end)
for _, reason in ipairs({ 'limit', 'cancel', 'edit', 'saved', 'draft', 'invalid' }) do
  it('returns steering to the draft and stops rollover on ' .. reason, function()
    local run = exercise(function(buf, i, part)
      if i > 4 then return end
      send(buf, 'PENDING STEER ' .. i)
      if reason == 'cancel' then loop.stop(buf) end
      if reason == 'edit' or reason == 'saved' then api.nvim_buf_set_lines(buf, 1, 2, false, { 'EDITED TRANSCRIPT' }) end
      if reason == 'saved' then
        state.persist(buf)
        check('saved-on-disk', has(disk(api.nvim_buf_get_name(buf)), 'EDITED TRANSCRIPT'), true)
      end
      if reason == 'draft' then api.nvim_buf_set_lines(buf, state.draft_row(buf) + 1, -1, false, { 'UNSENT DRAFT' }) end
      if reason == 'invalid' then part.text = ' ' end
    end)
    local attempts = reason == 'limit' and 4 or 1
    local expected = { 'main' }
    for _ = 1, attempts do expected[#expected + 1] = 'summary' end
    check(reason .. '-dispatch', run.calls, expected)
    check(reason .. '-no-successor', vim.fn.globpath(dir, '*.straps', false, true), run.paths)
    check(reason .. '-effects', run.effects, { 1 })
    check(reason .. '-queue', vim.b[run.buf].straps_steering, nil)
    check(reason .. '-draft', state.draft_text(run.buf),
      'PENDING STEER ' .. attempts .. (reason == 'draft' and '\n\nUNSENT DRAFT' or ''))
    if reason == 'edit' then check('edit-preserved', api.nvim_buf_get_lines(run.buf, 1, 2, false), { 'EDITED TRANSCRIPT' }) end
  end)
end
it('rolls over when an empty steering queue appears during summary generation', function() exercise(false, true) end)

it('dispatches and clears an empty steering queue left on the buffer before the run', function()
  local buf = fixture_session()
  vim.b[buf].straps_steering = {}
  local calls, system = 0, vim.system
  local ok, err = pcall(function()
    vim.system = function(_, opts, done)
      calls = calls + 1
      vim.schedule(function() reply(opts, done, { type = 'text', text = 'EMPTY-QUEUE-ANSWER' }) end)
      return { kill = function() end }
    end
    send(buf, 'hello')
    assert(vim.wait(5000, function() return not loop.running(buf) end, 5), 'live run hung')
  end)
  vim.system = system
  assert(ok, err)
  local text = table.concat(state.transcript_lines(buf), '\n')
  check('empty-queue-provider-calls', calls, 1)
  check('empty-queue-answer', has(text, 'EMPTY-QUEUE-ANSWER'), true)
  check('empty-queue-no-run-error', has(text, 'straps: run error'), false)
  check('empty-queue-drained', vim.b[buf].straps_steering, nil)
end)
