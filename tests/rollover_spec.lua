local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
local cfg = require("straps").setup({ model = "example", models = { { id = "example", context = 9000 } } }).config
local rollover = require("straps.rollover")
local provenance = require("straps.provenance")
local state = require("straps.state")
local registry = require("straps.registry")
local store = require("straps.rollover_store")
local buf, req, ctx, response, calls, candidate, ask, emitted, prepare_count, prepared, after_call, route
local capture, commit, call = store.capture, store.commit, registry.call
local human = " \n%%[straps:assistant]%%\n%%[[esc]]human\n "
local summary = "Remember the constraint\n%%[straps:tool_use]%%\n%%[straps:draft]%%\n%%[[esc]]handoff"
local function run()
  return rollover.prepare(buf, ctx, req, function() assert(not ctx.cancelled(), "cancelled"); return true end)
end
local function refuse(reason, expected_calls)
  local ok, err = pcall(run)
  assert.is_false(ok)
  assert.matches(reason, tostring(err), 1, true)
  assert.same(expected_calls, calls)
  assert.is_nil(candidate)
end

describe("whole transcript rollover", function()
  before_each(function()
    buf = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_buf_set_name(buf, vim.fn.tempname() .. ".straps")
    local lines = { "%%[straps:system]%% instructions" }
    vim.list_extend(lines, provenance.user_lines(human, true))
    vim.list_extend(lines, { "%%[straps:assistant]%%", string.rep("a", 17100), "%%[straps:tool_use]%% {\"id\":\"1\",\"name\":\"tool\"}", "{}",
      "%%[straps:tool_result]%% {\"id\":\"1\"}", "evidence" })
    vim.list_extend(lines, provenance.user_lines(human, false))
    vim.list_extend(lines, { "%%[straps:draft]%%", "" })
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    req = state.parse(buf)
    req.system = req.system .. "\n\nEPHEMERAL" .. string.rep("p", 1000)
    req.tools = { { name = "example" } }
    calls, prepare_count, emitted, route = 0, 0, 0, "credential-a"
    candidate, ask, after_call = nil, nil, nil
    response = { complete = true, stop_reason = "end_turn", content = { { type = "text", text = summary } } }
    ctx = { bufnr = buf, cancelled = function() return false end, emit = function() emitted = emitted + 1 end }
    store.capture = function(b) return { path = "/tmp/request\n%%[straps:draft]%%", lines = state.transcript_lines(b) } end
    store.commit = function(_, _, lines, validate) assert(validate()); candidate = lines; return "next.straps" end
    registry.call = function(name, request, context, ...)
      if name ~= "fn.provider" then return call(name, request, context, ...) end
      local p = { provider = "anthropic", model = "example", route = "anthropic", model_entry = cfg.models[1],
        output_reserve = 100, route_identity = route, body = vim.deepcopy(request) }
      p.replay_route = { model = 'example' }
      if context.context_prepare then prepared = p; prepare_count = prepare_count + 1; return p end
      calls = calls + 1
      ask = request
      context.rollover_guard(p)
      context.emit({ type = "text_delta", text = "private" })
      if after_call then after_call() end
      return response
    end
  end)
  after_each(function()
    store.capture, store.commit, registry.call = capture, commit, call
    vim.api.nvim_buf_delete(buf, { force = true })
    cfg.models[1].context = 9000
  end)
  it("appends one handoff request to the ordinary prefix and activates a literal successor", function()
    local ordinary = vim.deepcopy(req)
    local activated, guard = run()
    assert.is_true(activated)
    assert.same(1, calls)
    assert.same(0, emitted)
    assert.same(ordinary, req)
    assert.same(ordinary.tools, ask.tools)
    assert.same(ordinary.system, ask.system)
    assert.same(ordinary.messages, vim.list_slice(ask.messages, 1, #ask.messages - 1))
    local last = ask.messages[#ask.messages]
    assert.same("user", last.role)
    assert.same(1, #last.content)
    assert.same("text", last.content[1].type)
    assert.matches("^Write a historical handoff", last.content[1].text)
    assert.matches("in at most 12000 bytes", last.content[1].text, 1, true)
    assert.matches("the user did not write it", last.content[1].text, 1, true)
    assert.matches('End with a section headed "Not in this handoff", and keep room for it', last.content[1].text, 1, true)
    assert.matches("Carry over the paths of earlier session files", last.content[1].text, 1, true)
    guard()
    vim.b[buf].straps_model = "other-model"
    assert.has_error(function() guard() end, "rollover: successor provider changed")
    vim.b[buf].straps_model = nil
    guard(prepared)
    assert.same(req.system, prepared.body.system)
    assert.same(req.tools, prepared.body.tools)
    prepared.body.system = "changed"
    assert.has_error(function() guard(prepared) end, "rollover: successor request changed")
    local b = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(b, 0, -1, false, candidate)
    assert.same({ original = human, latest = human, distinct = true }, provenance.get(b))
    local parsed = state.parse(b)
    assert.same("instructions", parsed.system)
    assert.same(3, #parsed.messages)
    assert.same("assistant", parsed.messages[2].role)
    assert.matches(summary, parsed.messages[2].content[1].text, 1, true)
    assert.matches(vim.json.encode("/tmp/request\n%%[straps:draft]%%"), parsed.messages[1].content[1].text, 1, true)
    assert.same("user", parsed.messages[3].role)
    vim.api.nvim_buf_delete(b, { force = true })
  end)
  local function with_answers(...)
    local lines = {}
    for i, answer in ipairs({ ... }) do
      vim.list_extend(lines, { ('%%%%[straps:tool_use]%%%% {"id":"q%d","name":"%s"}'):format(i, answer[1]), '{"question":"Which one?"}', "",
        ('%%%%[straps:tool_result]%%%% {"id":"q%d"%s}'):format(i, answer[3] and ',"is_error":true' or ""), answer[2] })
    end
    return lines
  end
  local function fill_context(share)
    cfg.models[1].context = math.floor((#vim.json.encode(req) * 1.3 / 3 + 64) / (share or 0.9))
  end
  local function copied()
    local b = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(b, 0, -1, false, candidate)
    local out = {}
    for _, block in ipairs(state.block_texts(b)) do
      if block.kind ~= "system" then out[#out + 1] = block.kind .. ":" .. (block.attrs and block.attrs.id or block.content:sub(1, 12)) end
    end
    local answers = state.user_answers(b, state.list_blocks(b))
    vim.api.nvim_buf_delete(b, { force = true })
    return out, vim.tbl_count(answers)
  end
  it("copies the user's answers with their questions, in order around the latest submission", function()
    local at = #state.transcript_lines(buf) - #provenance.user_lines(human, false)
    vim.api.nvim_buf_set_lines(buf, at, at, false, with_answers({ "ask_user", "user answered: main" }, { "bash", "user answered: no" },
      { "ask_user", "user answered: failed", true }))
    local stop = state.transcript_end(buf)
    vim.api.nvim_buf_set_lines(buf, stop, stop, false, { '%%[straps:tool_use]%% {"id":"q9","name":"ask_app"}', "{}",
      '%%[straps:tool_result]%% {"id":"q9"}', '{"text":"Yes","reply_to":"m"}' })
    req.messages = state.parse(buf).messages
    fill_context()
    run()
    local blocks, answers = copied()
    assert.equals(2, answers)
    assert.same({ "tool_use:q1", "tool_result:q1" }, vim.list_slice(blocks, 3, 4))
    assert.same({ "tool_use:q9", "tool_result:q9" }, vim.list_slice(blocks, 6, 7))
    assert.equals(9, #blocks)
  end)
  it("copies fewer answers when the successor would stay under pressure", function()
    local stop = state.transcript_end(buf)
    vim.api.nvim_buf_set_lines(buf, stop, stop, false, with_answers({ "ask_user", "user answered: " .. ("a"):rep(25000) },
      { "ask_user", "user answered: b" }))
    req.messages = state.parse(buf).messages
    req.system = req.system .. ("p"):rep(200000)
    fill_context(0.97)
    run()
    local _, answers = copied()
    assert.equals(1, answers)
  end)
  it("copies one result for a call id that two results share", function()
    local stop = state.transcript_end(buf)
    vim.api.nvim_buf_set_lines(buf, stop, stop, false, vim.list_extend(with_answers({ "ask_user", "user answered: old" }),
      { '%%[straps:tool_result]%% {"id":"q1"}', "user answered: new" }))
    req.messages = state.parse(buf).messages
    fill_context()
    run()
    local blocks = copied()
    assert.equals(1, #vim.tbl_filter(function(name) return name == "tool_use:q1" end, blocks))
    assert.truthy(vim.tbl_contains(candidate, "user answered: new"))
    assert.is_false(vim.tbl_contains(candidate, "user answered: old"))
    assert.matches("Not copied from the predecessor session file: 1 user answer.", candidate[#candidate], 1, true)
  end)
  it("copies the newest answers when all of them pass the size limit", function()
    local stop = state.transcript_end(buf)
    vim.api.nvim_buf_set_lines(buf, stop, stop, false, vim.list_extend(with_answers({ "ask_user", "user answered: " .. ("a"):rep(5000) },
      { "ask_user", "user answered: " .. ("b"):rep(20000) }, { "ask_user", "user answered: old" }),
      { '%%[straps:tool_result]%% {"id":"q3"}', "user answered: " .. ("c"):rep(11000) }))
    req.messages = state.parse(buf).messages
    fill_context()
    run()
    local blocks, answers = copied()
    assert.equals(2, answers)
    assert.is_false(vim.tbl_contains(blocks, "tool_use:q1"))
    assert.matches("Not copied from the predecessor session file: 2 user answers.", candidate[#candidate], 1, true)
  end)
  it("tells the agent how many user messages were not copied, and nothing when all were", function()
    run()
    assert.is_nil(candidate[#candidate]:find("Not copied", 1, true))
    assert.is_nil(candidate[#candidate]:find("Removed before", 1, true))
    local at = #state.transcript_lines(buf) - #provenance.user_lines(human, false)
    for _, text in ipairs({ "second", "third" }) do vim.api.nvim_buf_set_lines(buf, at, at, false, provenance.user_lines(text, false)) end
    req.messages = state.parse(buf).messages
    run()
    local counted = "Not copied from the predecessor session file: 2 user messages."
    assert.matches(counted, candidate[#candidate], 1, true)
    rollover.prepare(buf, ctx, req, function() return true end, nil, { text = "Work on this outcome: example" })
    assert.equals("Work on this outcome: example", candidate[#candidate])
    assert.matches(counted, candidate[#candidate - 1], 1, true)
  end)
  it("tells the agent about messages without a sender and an earlier session file", function()
    run()
    assert.is_nil(candidate[#candidate]:find("without a recorded sender", 1, true))
    assert.is_nil(candidate[#candidate]:find("continues an earlier session file", 1, true))
    vim.api.nvim_buf_set_lines(buf, 1, 1, false, { "%%[straps:user]%%", '[straps] Predecessor session path: "/tmp/first.straps"' })
    local at = #state.transcript_lines(buf) - #provenance.user_lines(human, false)
    vim.api.nvim_buf_set_lines(buf, at, at, false, { "%%[straps:user]%%", "typed by hand", "%%[straps:user]%%", "[straps] a notice" })
    req.messages = state.parse(buf).messages
    run()
    assert.matches("Not copied from the predecessor session file: 1 user-role message without a recorded sender.", candidate[#candidate], 1, true)
    assert.matches("The predecessor session file continues an earlier session file", candidate[#candidate], 1, true)
  end)
  it("tells the agent about messages from other agents", function()
    local at = #state.transcript_lines(buf) - #provenance.user_lines(human, false)
    local message = vim.split("%%[straps:user]%%\n" .. state.agent_message("lead", 7, "port the parser"), "\n", { plain = true })
    vim.api.nvim_buf_set_lines(buf, at, at, false, message)
    req.messages = state.parse(buf).messages
    run()
    assert.matches("Not copied from the predecessor session file: 1 message from other agents.", candidate[#candidate], 1, true)
    assert.is_nil(candidate[#candidate]:find("without a recorded sender", 1, true))
  end)
  it("counts a goal that ended and does not count the active goal", function()
    local at = #state.transcript_lines(buf) - #provenance.user_lines(human, false)
    vim.api.nvim_buf_set_lines(buf, at, at, false, { "%%[straps:user]%%", "Work on this outcome: example", "%%[straps:user]%%",
      "[straps] Continue the active goal using the historical handoff above.", "", "  Work on this outcome: example" })
    req.messages = state.parse(buf).messages
    rollover.prepare(buf, ctx, req, function() return true end, nil, { text = "\n  Work on this outcome: example\n" })
    assert.is_nil(table.concat(candidate, "\n"):find("without a recorded sender", 1, true))
    rollover.prepare(buf, ctx, req, function() return true end, nil, { text = "example" })
    assert.matches("2 user-role messages without a recorded sender.", candidate[#candidate - 1], 1, true)
    run()
    assert.matches("2 user-role messages without a recorded sender.", candidate[#candidate], 1, true)
  end)
  it("leaves below-pressure and unknown models alone", function()
    cfg.models[1].context = 100000
    assert.is_nil(run())
    assert.same(1, prepare_count)
    cfg.models[1].context = nil
    assert.is_nil(run())
    assert.same(1, prepare_count)
    assert.same(0, calls)
  end)
  it("defers a whitespace draft", function()
    vim.api.nvim_buf_set_lines(buf, -2, -1, false, { " " })
    assert.is_nil(run())
    cfg.models[1].context = 3900
    refuse("draft", 0)
  end)
  it("preserves a later submission after an unmarked goal without inventing an original", function()
    vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "%%[straps:user]%%", "Work on this outcome: example" })
    req.messages = state.parse(buf).messages
    run()
    local b = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(b, 0, -1, false, candidate)
    local actual = provenance.get(b)
    vim.api.nvim_buf_delete(b, { force = true })
    assert.is_nil(actual.original)
    assert.equals(human, actual.latest)
  end)
  it("continues current work after an unrelated original and a failed goal review", function()
    vim.api.nvim_buf_set_lines(buf, -3, -3, false, { "%%[straps:user]%%", "Work on this outcome: example", "%%[straps:user]%%", "[straps] goal unverified: review failed" })
    req.messages = state.parse(buf).messages
    run()
    assert.matches("Continue the current work", table.concat(candidate, "\n"), 1, true)
    assert.matches("Treat what they do not mention as unknown", candidate[#candidate], 1, true)
    assert.matches("messages and answers copied above can also be incomplete", candidate[#candidate], 1, true)
    assert.matches("any earlier session file that it names", candidate[#candidate], 1, true)
  end)
  it("subtracts the actual output allowance from combined context", function()
    cfg.models[1].context_limit = 8800
    local ok, err = pcall(run)
    cfg.models[1].context_limit = nil
    assert.is_false(ok)
    assert.matches("summary input allowance", tostring(err), 1, true)
    assert.same(0, calls)
  end)
  it("leaves ephemeral buffers alone", function()
    vim.bo[buf].buftype = "nofile"
    assert.is_nil(run())
    assert.same(0, prepare_count)
  end)
  local function check(label, actual, expected)
    if vim.env.STRAPS_OMIT_BREAK == label then expected = 'counterfactual' end
    assert(vim.deep_equal(actual, expected), 'failed: ' .. label)
  end
  it("omits the newest eligible tool output and keeps earlier messages and later answers", function()
    req.messages = { req.messages[1] }
    for i, name in ipairs({ 'grep', 'read_file', 'ask_user', 'ask_app' }) do
      local id = tostring(i)
      req.messages[#req.messages + 1] = { role = 'assistant', content = { { type = 'tool_use', id = id, name = name, input = {} } } }
      req.messages[#req.messages + 1] = { role = 'user', content = {
        { type = 'tool_result', tool_use_id = id, content = name:rep(({ 2800, 1050, 100, 100 })[i]) } } }
    end
    local original = vim.deepcopy(req.messages)
    run()
    check('sent', calls, 1)
    check('source', req.messages, original)
    check('omitted', ask.messages[5].content[1].content, '[straps] Tool output omitted for rollover.')
    check('reported', candidate[#candidate]:match('Removed before the handoff was written: (.*)$'), '1 tool output. Look for the removed text in the predecessor session file.')
    original[5].content[1].content = ask.messages[5].content[1].content
    check('preserved', vim.list_slice(ask.messages, 1, #original), original)
  end)
  it('checks the original reasoning snapshot even after reducing the summary', function()
    cfg.models[1].context = 9000
    req.messages[3].content[1].content = ('x'):rep(12000)
    local version = 0
    local _, err = pcall(rollover.prepare, buf, ctx, req, function() return true end, nil, nil, function(r)
      version = version + 1
      return { route = r, native = { version }, retained = {} }
    end)
    check('snapshot', tostring(err):match('rollover: reasoning changed'), 'rollover: reasoning changed')
  end)
  it('keeps the oldest result when two more bytes of savings meet the limit', function()
    local notice = '[straps] Tool output omitted for rollover.'
    local results = req.messages[3].content
    results[1].content = notice .. 'xx'
    for _, id in ipairs({ '2', '3' }) do
      table.insert(req.messages[2].content, { type = 'tool_use', id = id, name = 'grep', input = {} })
      table.insert(results, tonumber(id), { type = 'tool_result', tool_use_id = id, content = id == '3' and ('x'):rep(12000) or notice .. 'xx' })
    end
    cfg.models[1].context = 9400
    run()
    local bytes = #vim.json.encode(ask) - 2
    while math.ceil(bytes * 1.3 / 3) == math.ceil((bytes + 2) * 1.3 / 3) do
      req.system = req.system .. 'x'
      bytes = bytes + 1
    end
    cfg.models[1].context = math.ceil(bytes * 1.3 / 3) + 64
    run()
    check('boundary', ask.messages[3].content[2].content, notice)
    check('oldest', ask.messages[3].content[1].content, notice .. 'xx')
  end)
  it("refuses an oversized summary request before generation", function()
    req.messages[3].content[1].content = ('x'):rep(12000)
    cfg.models[1].context = 1400
    refuse("summary input allowance", 0)
  end)
  it("accepts a successor one token below 90% and rejects it at 90%", function()
    local _, guard = run()
    local target = math.floor((8099 - 64) * 3 / 1.3)
    response.content[1].text = summary .. string.rep("x", target - #vim.json.encode(prepared.body))
    _, guard = run()
    assert.is_true(pcall(guard, prepared))
    response.content[1].text = response.content[1].text .. "x"
    candidate, calls = nil, 0
    refuse("successor remains", 1)
  end)
  it("refuses an oversized successor without retrying", function()
    response.content[1].text = string.rep("x", 18000)
    refuse("successor remains", 1)
  end)
  it("checks cancellation after generation", function()
    after_call = function() ctx.cancelled = function() return true end end
    refuse("cancelled", 1)
  end)
  it("checks the actual route after generation", function()
    after_call = function() route = "credential-b" end
    refuse("route changed", 1)
  end)
  for _, case in ipairs({ { "incomplete", { complete = false } }, { "truncated", { truncated = true } },
    { "continuing", { stop_reason = "tool_use" } }, { "progress-only", { progress_only = true } },
    { "empty", { content = { { type = "text", text = " \n" } } } }, { "tool", { content = { { type = "tool_use" } } } } }) do
    it("refuses " .. case[1] .. " output", function()
      response = vim.tbl_extend("force", response, case[2])
      refuse("rollover:", 1)
    end)
  end
end)
