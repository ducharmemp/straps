-- tests/run_end_spec.lua — what a run leaves behind when it fails, is cut off or is refused, and the checks before a request.
--   busted tests/run_end_spec.lua
-- No network: fn.provider is a stub.

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

dofile(root .. "/tests/helpers/route_stub.lua").install()
require("straps").setup({ session_dir = vim.fn.tempname(), render = false, stop_backstop_ms = 1000 })
local state, loop, registry = require("straps.state"), require("straps.loop"), require("straps.registry")

local function define(name, kind, source, read_only)
  registry.define({ name = name, kind = kind, doc = "test", source = source, read_only = read_only,
    capability = kind == "tool" and "agent_tool" or nil })
end
define("hook.confirm", "hook", "return function() return true end")
define("fn.build_tools", "fn", "return function() return {} end")
define("tool.record", "tool", "return function(input) _G.ran[#_G.ran + 1] = input; return 'recorded' end")
define("fn.provider", "fn", "return function(req, ctx) return _G.answer(req, ctx) end")

local notices, notify, requests
before_each(function()
  notices, notify, requests, _G.ran = {}, vim.notify, {}, {}
  vim.notify = function(message) notices[#notices + 1] = message end
end)
after_each(function() vim.notify = notify end)

local function noticed(fragment)
  local n = 0
  for _, message in ipairs(notices) do if message:find(fragment, 1, true) then n = n + 1 end end
  return n
end

local function text_of(buf) return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end

local function finish(buf)
  assert(vim.wait(5000, function() return not loop.running(buf) end, 5), "the run did not end")
  return vim.b[buf].straps_run_reason
end

local function answers(list)
  _G.answer = function(req, ctx)
    requests[#requests + 1] = vim.deepcopy(req.messages)
    local reply = assert(list[#requests], "unexpected request " .. #requests)
    return type(reply) == "function" and reply(ctx) or reply
  end
end

local function run(list)
  answers(list)
  local buf = state.new_session()
  state.append_text(buf, "question")
  assert(loop.start(buf))
  return buf, finish(buf)
end

local function say(text, reason)
  return { stop_reason = reason or "end_turn", content = text and { { type = "text", text = text } } or {} }
end
local function call(id, input) return { type = "tool_use", id = id, name = "record", input = input } end

local function held(ending)
  local release
  answers({ function(ctx)
    ctx.await(function(resolve) release = resolve end)
    return ending()
  end })
  local buf = state.new_session()
  state.append_text(buf, "question")
  assert(loop.start(buf))
  assert(vim.wait(5000, function() return release ~= nil end, 5))
  return buf, release
end

it("puts typed messages back in the draft when the run fails", function()
  local buf, release = held(function() error("HTTP 529", 0) end)
  loop.steer(buf, "typed one")
  loop.steer(buf, "from the harness", { source = "harness", quiet = true })
  loop.steer(buf, "typed two")
  loop.steer(buf, "from the phone", { phone = true })
  state.open_draft(buf)
  vim.api.nvim_buf_set_lines(buf, state.draft_row(buf) + 1, -1, false, { "half written" })
  release()
  assert.equals("error", finish(buf))
  assert.equals("typed one\n\ntyped two\n\nhalf written", state.draft_text(buf))
  local kept = {}
  for _, entry in ipairs(vim.b[buf].straps_steering) do kept[#kept + 1] = entry.text or entry end
  assert.same({ "from the harness", "from the phone" }, kept)
  assert.equals(1, noticed("back in the draft"))
end)

it("puts typed messages back in the draft when the user stops the run", function()
  local buf, release = held(function() return say("late") end)
  loop.steer(buf, "typed")
  loop.stop(buf)
  release()
  assert.equals("cancelled", finish(buf))
  assert.equals("typed", state.draft_text(buf))
  assert.is_nil(vim.b[buf].straps_steering)
end)

it("ends a cut-off answer as truncated and says so", function()
  local buf, reason = run({ say("The first part, th", "max_tokens") })
  assert.equals("truncated", reason)
  assert.matches("[straps] answer cut off (max_tokens): send a message to continue it\n", text_of(buf), 1, true)
end)

local function folded_note(buf)
  local block
  for _, candidate in ipairs(state.list_blocks(buf)) do
    local first = vim.api.nvim_buf_get_lines(buf, candidate.marker_lnum, candidate.marker_lnum + 1, false)[1] or ""
    if candidate.kind == "user" and vim.startswith(first, "[straps]") then block = candidate end
  end
  vim.api.nvim_set_current_buf(buf)
  vim.wo.foldmethod, vim.wo.foldtext = "manual", "v:lua.require'straps.ui'.foldtext()"
  vim.cmd(("%d,%dfold"):format(block.marker_lnum, block.last_lnum))
  local text = vim.fn.foldtextresult(block.marker_lnum)
  vim.cmd.enew()
  return text
end

for reason, note in pairs({ max_tokens = "answer cut off (max_tokens): send a message to continue it",
  refusal = "request refused: change it, then send a message to continue" }) do
  it("shows the whole instruction of a " .. reason .. " note in its 60 character headline", function()
    local buf = run({ say("partial", reason) })
    assert.matches(vim.pesc("   " .. note) .. "$", folded_note(buf))
  end)
end

for _, command in ipairs({ "edit!", "write | edit", "bunload!", "bdelete!" }) do
  it("keeps one copy of each queued message after :" .. command, function()
    local buf, release = held(function() error("HTTP 529", 0) end)
    loop.steer(buf, "typed before")
    if command:find("edit") then
      vim.api.nvim_set_current_buf(buf)
      vim.cmd("silent " .. command)
    else
      vim.cmd(command .. " " .. buf)
    end
    loop.steer(buf, "typed after")
    vim.wait(30)
    release()
    assert.equals("error", finish(buf))
    assert.equals("typed before\n\ntyped after", vim.trim(state.draft_text(buf)))
    assert.is_nil(vim.b[buf].straps_steering)
    vim.cmd.enew()
  end)
end

it("sends the queued message and the draft once each when the user sends the draft now", function()
  local release
  answers({ function(ctx)
    ctx.await(function(resolve) release = resolve; ctx.on_cancel(resolve) end)
    return say("late")
  end, say("done") })
  local buf = state.new_session()
  state.append_text(buf, "question")
  assert(loop.start(buf))
  assert(vim.wait(5000, function() return release ~= nil end, 5))
  loop.steer(buf, "queued text")
  state.open_draft(buf)
  vim.api.nvim_buf_set_lines(buf, state.draft_row(buf) + 1, -1, false, { "draft text" })
  require("straps.steering").send(buf, true)
  assert(vim.wait(5000, function() return #requests == 2 and not loop.running(buf) end, 5), "the draft was not sent")
  assert.equals("", vim.trim(state.draft_text(buf)))
  assert.equals(0, noticed("back in the draft"))
  for _, text in ipairs({ "queued text", "draft text" }) do assert.equals(1, select(2, text_of(buf):gsub(text, ""))) end
end)

it("puts typed messages back in the draft when the code that ends the run raises", function()
  local buf, release = held(function() return say("answer") end)
  loop.steer(buf, "typed")
  local reports = require("straps.call_report")
  local finish_report = reports.finish
  reports.finish = function()
    reports.finish = finish_report
    vim.b[buf].straps_steering = { { text = "typed late", source = "user" } }
    error("the end code raised", 0)
  end
  answers({ say("unused"), say("second") })
  requests[1] = {}
  pcall(release)
  local reason = finish(buf)
  reports.finish = finish_report
  assert.equals("error", reason)
  assert.equals("typed late", vim.trim(state.draft_text(buf)))
  assert.equals(1, noticed("run crashed: the end code raised"))
end)

it("continues after a cut-off answer when a message is waiting", function()
  answers({ function(ctx)
    loop.steer(ctx.bufnr, "carry on")
    return say("part", "max_tokens")
  end, say("rest") })
  local buf = state.new_session()
  state.append_text(buf, "question")
  assert(loop.start(buf))
  assert.equals("ok", finish(buf))
  assert.equals(2, #requests)
end)

it("does not run a call whose arguments were cut off, and runs the complete one", function()
  local buf, reason = run({ { stop_reason = "max_tokens", content = { call("a", { n = 1 }), call("b", vim.empty_dict()) } } })
  assert.equals("truncated", reason)
  assert.same({ { n = 1 } }, _G.ran)
  local results = {}
  for _, message in ipairs(state.parse(buf).messages) do
    for _, part in ipairs(message.content) do if part.type == "tool_result" then results[part.tool_use_id] = part end end
  end
  assert.is_true(results.b.is_error)
  assert.matches("before this call's arguments were complete", results.b.content, 1, true)
  assert.is_not_true(results.a.is_error)
end)

it("does not run a cut-off call in a batch of read-only calls", function()
  define("tool.look", "tool", "return function(input) _G.ran[#_G.ran + 1] = input; return 'seen' end", true)
  local function look(id, input) return { type = "tool_use", id = id, name = "look", input = input } end
  run({ { stop_reason = "max_tokens", content = { look("a", { n = 1 }), look("b", { n = 2 }), look("c", vim.empty_dict()) } } })
  assert.equals(2, #_G.ran)
end)

it("runs a call without arguments when the response was complete", function()
  run({ { stop_reason = "tool_use", content = { call("a", vim.empty_dict()) } }, say("done") })
  assert.equals(1, #_G.ran)
end)

for name, reply in pairs({ ["with text"] = say("I will not", "refusal"), ["without text"] = say(nil, "refusal"),
  ["flagged by the adapter"] = { stop_reason = "end_turn", refused = true, content = { { type = "text", text = "no" } } } }) do
  it("ends a refusal " .. name .. " as refused after one request", function()
    local buf, reason = run({ reply })
    assert.equals("refused", reason)
    assert.equals(1, #requests)
    assert.is_nil(text_of(buf):find("no text", 1, true))
    assert.matches("[straps] request refused: change it, then send a message to continue\n", text_of(buf), 1, true)
  end)
end

it("answers an unpaired call in the request and leaves the buffer alone", function()
  answers({ say("done"), say("again") })
  local buf = state.new_session()
  state.append_text(buf, "question")
  state.append(buf, "tool_use", { id = "t1", name = "record" }, '{"n":1}')
  state.append(buf, "tool_use", { id = "t2", name = "record" }, '{"n":2}')
  state.append(buf, "tool_result", { id = "t2" }, "second")
  state.append(buf, "user", nil, "go on")
  assert(loop.start(buf))
  assert.equals("ok", finish(buf))
  local reply = requests[1][3].content
  assert.same({ "tool_result", "tool_result", "text" }, vim.tbl_map(function(part) return part.type end, reply))
  assert.same({ "t2", "t1" }, { reply[1].tool_use_id, reply[2].tool_use_id })
  assert.is_true(reply[2].is_error)
  assert.matches("missing from the transcript", reply[2].content, 1, true)
  assert.is_nil(text_of(buf):find("missing from the transcript", 1, true))
end)

it("adds a user message for an unpaired call that nothing follows", function()
  local messages = state.pair_tool_uses({ { role = "assistant", content = { call("t1", {}) } } })
  assert.equals("user", messages[2].role)
  assert.equals("t1", messages[2].content[1].tool_use_id)
end)

for name, body in pairs({ ["broken JSON"] = '{"n": ', ["a JSON array"] = "[1]", ["a JSON string"] = '"x"' }) do
  it("stops before the request at a tool_use block that holds " .. name, function()
    answers({})
    local buf = state.new_session()
    state.append_text(buf, "question")
    state.append(buf, "tool_use", { id = "t1", name = "record" }, body)
    state.append(buf, "tool_result", { id = "t1" }, "result")
    state.append(buf, "user", nil, "go on")
    local line
    for i, text in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
      if vim.startswith(text, "%%[straps:tool_use]%%") then line = i end
    end
    loop.start(buf)
    assert.equals("error", finish(buf))
    assert.equals(0, #requests)
    assert.matches("the tool_use block at line " .. line .. " (record) does not hold a JSON object", text_of(buf), 1, true)
  end)
end

it("keeps empty lists and empty objects apart in a replayed call", function()
  local input = { list = {}, object = vim.empty_dict(), nested = { { items = {} } } }
  local buf = run({ { stop_reason = "tool_use", content = { call("a", input) } }, say("done") })
  local replayed = requests[2][2].content[1].input
  assert.equals("[]", vim.json.encode(replayed.list))
  assert.equals("{}", vim.json.encode(replayed.object))
  assert.equals("[]", vim.json.encode(replayed.nested[1].items))
  assert.matches('"list": []', text_of(buf), 1, true)
end)

for _, report in ipairs({ false, true }) do
  for reason, expected in pairs({ max_tokens = "was cut off at its output token limit, so its answer is incomplete",
    refusal = "stopped because the model refused the request", end_turn = "finished" }) do
    it(("spawn_wait reports a child that ended with %s %s a call report"):format(reason, report and "and" or "without"), function()
      answers({ function(ctx)
        ctx.await(function(resolve) vim.schedule(resolve) end)
        ctx.emit({ type = "text_delta", text = "partial" })
        return say("partial", reason)
      end })
      local parent = state.new_session()
      local out = registry.call("tool.spawn", { task = "child task", report_calls = report and { "record" } or nil }, { bufnr = parent })
      local child = assert(tonumber(out:match("started — buffer (%d+)")), out)
      local done = false
      local result = registry.call("tool.spawn_wait", { buffers = { child } }, { bufnr = parent, await = function(begin)
        begin(function() done = true end)
        assert(vim.wait(5000, function() return done end, 5), "spawn_wait did not resolve")
      end })
      assert.matches(("(buffer %d) — %s\n"):format(child, expected), result, 1, true)
      assert.matches("partial", result, 1, true)
    end)
  end
end

local function wait_for_child(parent, child)
  local done = false
  return registry.call("tool.spawn_wait", { buffers = { child } }, { bufnr = parent, await = function(begin)
    begin(function() done = true end)
    assert(vim.wait(5000, function() return done end, 5), "spawn_wait did not resolve")
  end })
end

it("spawn_wait and the completion notice give the same reason for every ending", function()
  local parent, child = state.new_session(), state.new_session()
  vim.b[child].straps_parent = parent
  local function check(reason, stopped, expected)
    vim.b[child].straps_run_reason, vim.b[child].straps_run_stopped, vim.b[child].straps_spawn_claimed = reason, stopped, nil
    assert.matches(("(buffer %d) — %s\n"):format(child, expected), wait_for_child(parent, child), 1, true)
    assert.matches("^" .. vim.pesc(expected .. ". Collect"), registry.call("fn.spawn_notice", child, reason, stopped))
  end
  for reason, expected in pairs({ ok = "finished", error = "crashed", max_turns = "hit its turn limit",
    stalled = "stopped without producing an answer", blank = "stopped without producing an answer",
    truncated = "was cut off at its output token limit, so its answer is incomplete",
    refused = "stopped because the model refused the request", cancelled = "was cancelled by its provider",
    unverified = "ended (unverified)" }) do
    check(reason, false, expected)
    check(reason, nil, reason == "cancelled" and "was cancelled" or expected)
  end
  check("cancelled", true, "was stopped before it finished")
  check("error", true, "was stopped before it finished")
  check("ok", true, "finished")
end)

for name, case in pairs({
  ["the user stopped before the wait"] = { true, "cancelled", "was stopped before it finished", "before" },
  ["the user stopped during the wait"] = { true, "cancelled", "was stopped before it finished", "during" },
  ["the user stopped while its provider ignored the stop"] = { false, "error", "was stopped before it finished", "before" },
  ["its provider cancelled"] = { true, "cancelled", "was cancelled by its provider" },
}) do
  for _, report in ipairs({ false, true }) do
    local obeys, reason, expected, stop = unpack(case, 1, 4)
    it("spawn_wait names the true ending of a child that " .. name .. (report and ", with a call report" or ""), function()
      local release
      answers({ function(ctx)
        local reply = ctx.await(function(resolve)
          release = function() resolve(say("partial", "cancelled")) end
          if obeys then ctx.on_cancel(release) end
        end)
        return assert(reply, "no reply")
      end })
      local parent = state.new_session()
      local out = registry.call("tool.spawn", { task = "child task", report_calls = report and { "record" } or nil }, { bufnr = parent })
      local child = assert(tonumber(out:match("started — buffer (%d+)")), out)
      assert(vim.wait(5000, function() return release ~= nil end, 5))
      if stop == "before" then
        loop.user_stop(child)
        finish(child)
      elseif stop == "during" then
        vim.defer_fn(function() loop.user_stop(child) end, 50)
      else
        release()
        finish(child)
      end
      assert.matches(("(buffer %d) — %s\n"):format(child, expected), wait_for_child(parent, child), 1, true)
      assert.equals(reason, vim.b[child].straps_run_reason)
      assert.equals(stop ~= nil, vim.b[child].straps_run_stopped)
    end)
  end
end

it("clears the stop of an earlier run when a run starts", function()
  answers({ function(ctx)
    ctx.await(function(resolve) ctx.on_cancel(resolve) end)
    return say("partial")
  end, say("done") })
  local buf = state.new_session()
  state.append_text(buf, "question")
  assert(loop.start(buf))
  assert(vim.wait(5000, function() return #requests == 1 end, 5))
  loop.stop(buf)
  assert.equals("cancelled", finish(buf))
  assert.is_true(vim.b[buf].straps_run_stopped)
  state.append_text(buf, "again")
  local at_start
  registry.define({ name = "hook.on_run_start.stopped", kind = "hook", doc = "test",
    source = "return function(ctx) _G.stopped_at_start = tostring(vim.b[ctx.bufnr].straps_run_stopped) end" })
  assert(loop.start(buf))
  at_start = _G.stopped_at_start
  registry.remove("hook.on_run_start.stopped")
  assert.equals("ok", finish(buf))
  assert.equals("nil", at_start)
  assert.is_false(vim.b[buf].straps_run_stopped)
end)

for _, command in ipairs({ "bdelete!", "bunload!" }) do
  it("spawn_wait finds the answer of a child that :" .. command .. " unloaded during its run", function()
    local release
    answers({ function(ctx)
      ctx.await(function(resolve) release = resolve end)
      return say("the child's answer")
    end })
    local parent = state.new_session()
    local out = registry.call("tool.spawn", { task = "child task" }, { bufnr = parent })
    local child = assert(tonumber(out:match("started — buffer (%d+)")), out)
    assert(vim.wait(5000, function() return release ~= nil end, 5))
    vim.cmd(command .. " " .. child)
    vim.wait(20)
    release()
    finish(child)
    local marks = vim.api.nvim_buf_get_extmarks(child, vim.api.nvim_create_namespace("straps.child_answer"), 0, -1, {})
    assert.equals(1, #marks)
    vim.api.nvim_buf_set_lines(child, 1, 1, false, { "a line above the mark" })
    local result = wait_for_child(parent, child)
    assert.matches("finished\n", result, 1, true)
    assert.matches("the child's answer", result, 1, true)
    assert.is_nil(result:find("no final answer", 1, true))
  end)
end
