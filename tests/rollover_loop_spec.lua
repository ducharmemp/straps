local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.rtp:prepend(root)
package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
local dir = vim.fn.tempname()
require('straps').setup({ session_dir = dir, provider = 'anthropic', model = 'chain-fixture', gzip = false,
  models = { { id = 'chain-fixture', context = 32000, max_output = 4096 } }, max_tokens = 4096, max_tool_result_bytes = 200000 })
local state, loop, registry = require('straps.state'), require('straps.loop'), require('straps.registry')
local api = vim.api
local function define(name, kind, source) registry.define({ name = name, kind = kind, source = source }) end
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

local function exercise(steer_during_summary, empty_queue_during_summary)
  local buf = fixture_session()
  local original, latest = 'ORIGINAL HUMAN REQUEST', 'LATEST HUMAN STEERING'
  local sources = { 'FIRST FULL RESULT ' .. string.rep('a', 70000), 'SECOND FULL RESULT ' .. string.rep('b', 70000) }
  local calls, paths, requests, summary_inputs, saved, effects, expected_inputs = {}, {}, {}, {}, {}, {}, {}
  _G.chain_record = function(n) effects[#effects + 1] = n; return sources[n] end
  local system = vim.system
  local ok, err = pcall(function()
    vim.system = function(argv, opts, done)
      assert.equals('curl', argv[1])
      local body = vim.json.decode(opts.stdin)
      local is_summary = #(body.tools or {}) == 0
      calls[#calls + 1] = is_summary and 'summary' or 'main'
      local n, part
      if is_summary then
        summary_inputs[#summary_inputs + 1] = body.messages[1].content[1].text
        expected_inputs[#expected_inputs + 1] = table.concat(state.transcript_lines(buf), '\n')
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
        if is_summary and steer_during_summary then send(buf, 'NEW STEER DURING SUMMARY') end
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
  if steer_during_summary then
    check('late-steer-stops-dispatch', calls, { 'main', 'summary' })
    check('late-steer-no-successor', vim.fn.globpath(dir, '*.straps', false, true), paths)
    check('late-steer-no-side-effect-replay', effects, { 1 })
    check('late-steer-kept', vim.b[buf].straps_steering[1].text, 'NEW STEER DURING SUMMARY')
    return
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
    check('whole-summary-input-' .. i, summary_inputs[i], expected_inputs[i])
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
it('keeps steering received during summary generation without dispatching the stale handoff', function() exercise(true) end)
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
