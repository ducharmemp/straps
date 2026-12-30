local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.runtimepath:prepend(root)
local straps = require("straps")
local state = require("straps.state")
local loop = require("straps.loop")
local registry = require("straps.registry")
straps.setup({ provider = "openai", openai_model = "phase-test", session_dir = vim.fn.tempname(), blank_nudge_limit = 0 })
local route = { provider = "openai", model = "phase-test", credential = "test-digest" }
local call = registry.call
local buf, calls, handler

local function text(t, phase)
  return { type = "text", phase = phase, text = t }
end

local function response(content, progress)
  return { complete = true, content = content, stop_reason = "end_turn", progress_only = progress, continue_route = route }
end

local function run()
  loop.start(buf)
  assert.is_true(vim.wait(5000, function() return not loop.running(buf) end))
  return vim.b[buf].straps_run_reason
end

before_each(function()
  calls = {}
  buf = state.new_session()
  state.append_text(buf, "question")
  registry.call = function(name, req, ctx, ...)
    if name ~= "fn.provider" then return call(name, req, ctx, ...) end
    calls[#calls + 1] = vim.deepcopy(req.messages)
    return handler(req, ctx, #calls)
  end
end)

after_each(function()
  registry.call = call
  vim.api.nvim_buf_delete(buf, { force = true })
end)

local function define_ping(source)
  local confirm = registry.get("hook.confirm")
  registry.define({ name = "hook.confirm", kind = "hook", source = "return function() return true end" })
  registry.define({ name = "tool.phase_ping", kind = "tool", capability = "agent_tool", source = source })
  finally(function()
    registry.remove("tool.phase_ping")
    if confirm then registry.define({ name = "hook.confirm", kind = "hook", source = confirm.source,
      doc = confirm.doc }) else registry.remove("hook.confirm") end
  end)
end

local function continuation_cases()
  it("dispatches a progress-only tail on the same route without a user message", function()
    local guard_good, guard_changed
    handler = function(_, ctx, n)
      if n == 1 then return response({ text("Checking.", "commentary") }, true) end
      guard_good, guard_changed = ctx.continue_guard(route), ctx.continue_guard(vim.tbl_extend("force", route, { credential = "other" }))
      return response({ text("Done.", "final_answer") })
    end
    assert.are.equal("ok", run())
    assert.are.equal(2, #calls)
    assert.are.same({ role = "assistant", content = { text("Checking.", "commentary") } }, calls[2][2])
    assert.are.equal(2, #calls[2])
    assert.is_true(guard_good)
    assert.is_false(guard_changed)
  end)

  it("continues the progress-only tail when an empty steering queue appears before dispatch", function()
    local build_tools, injected = registry.call, false
    registry.call = function(name, ...)
      if name == "fn.build_tools" and #calls == 1 then
        vim.b[buf].straps_steering = {}
        injected = true
      end
      return build_tools(name, ...)
    end
    handler = function(_, _, n)
      if n == 1 then return response({ text("Checking.", "commentary") }, true) end
      return response({ text("Done.", "final_answer") })
    end
    assert.are.equal("ok", run())
    assert.is_true(injected)
    assert.are.equal(2, #calls)
    assert.are.same({ role = "assistant", content = { text("Checking.", "commentary") } }, calls[2][2])
    assert.are.equal(2, #calls[2])
    assert.is_nil(vim.b[buf].straps_steering)
  end)

  it("limits repeated progress-only responses with max_turns", function()
    vim.b[buf].straps_max_turns = 2
    handler = function() return response({ text("Working", "commentary") }, true) end
    assert.are.equal("max_turns", run())
    assert.are.equal(2, #calls)
  end)
end

continuation_cases()

describe("on an anthropic route", function()
  local openai_route = route
  before_each(function()
    route = { provider = "anthropic", model = "anthropic-phase-test", endpoint = "e", account = "a" }
    vim.b[buf].straps_provider = "anthropic"
    vim.b[buf].straps_model = "anthropic-phase-test"
  end)
  after_each(function() route = openai_route end)
  continuation_cases()

  it("withholds the continuation when fn.anthropic_messages is redefined", function()
    registry.define({ name = "fn.anthropic_messages", kind = "fn", source = registry.get("fn.anthropic_messages").source }, { scope = buf })
    finally(function() registry.remove("fn.anthropic_messages", { scope = buf }) end)
    handler = function() return response({ text("Checking.", "commentary") }, true) end
    assert.are.equal("ok", run())
    assert.are.equal(1, #calls)
  end)
end)

for _, backend in ipairs({ "openai", "anthropic" }) do
  it("withholds the continuation when fn.provider_" .. backend .. " is redefined", function()
    if backend == "anthropic" then
      vim.b[buf].straps_provider = "anthropic"
      vim.b[buf].straps_model = "anthropic-phase-test"
    end
    local name = "fn.provider_" .. backend
    registry.define({ name = name, kind = "fn", source = registry.get(name).source }, { scope = buf })
    finally(function() registry.remove(name, { scope = buf }) end)
    local own = backend == "anthropic" and { provider = "anthropic", model = "anthropic-phase-test", endpoint = "e", account = "a" }
      or route
    handler = function()
      return { complete = true, content = { text("Checking.", "commentary") }, stop_reason = "end_turn", progress_only = true,
        continue_route = own }
    end
    assert.are.equal("ok", run())
    assert.are.equal(1, #calls)
  end)
end

local function turn_text()
  return table.concat(state.transcript_lines(buf), "\n")
end

local function await_text(ctx, expected)
  local deadline = vim.uv.hrtime() + 2e9
  while not turn_text():find(expected, 1, true) do
    if vim.uv.hrtime() >= deadline then error("missing streamed text: " .. expected) end
    ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  end
end
local function streamed_progress(edit, content, later)
  return function(_, ctx, n)
    if n > 1 then return response({ text("Done.", "final_answer") }) end
    ctx.emit({ type = "text_delta", output_index = 0, text = "Zq-working", phase = "commentary" })
    await_text(ctx, "Zq-working")
    if edit then edit() end
    if later then
      ctx.emit({ type = "text_delta", output_index = 0, text = later })
      await_text(ctx, "Zq-working" .. later)
    end
    return response({ text(content or "Zq-working", "commentary") }, true)
  end
end

it("continues a progress-only response whose text was streamed", function()
  handler = streamed_progress()
  assert.are.equal("ok", run())
  assert.are.equal(2, #calls)
  assert.are.same({ role = "assistant", content = { text("Zq-working", "commentary") } }, calls[2][2])
end)

it("continues a progress-only response whose stream stopped short of the content", function()
  handler = streamed_progress(nil, "Zq-working more")
  assert.are.equal("ok", run())
  assert.are.equal(2, #calls)
  assert.are.same({ role = "assistant", content = { text("Zq-working more", "commentary") } }, calls[2][2])
end)

for _, case in ipairs({
  { "a transcript line is rewritten during the stream", function() vim.api.nvim_buf_set_lines(buf, 1, 2, false,
    { "Zq-history-edit" }) end },
  { "a line is inserted above the turn during the stream", function()
    local row = vim.fn.index(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "%%[straps:assistant_commentary]%%")
    vim.api.nvim_buf_set_lines(buf, row - 1, row - 1, false, { "" })
  end },
  { "text is typed in the draft during the stream", function()
    state.open_draft(buf)
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "Zq-typed" })
  end },
}) do
  it("withholds the continuation and keeps the streamed text when " .. case[1], function()
    vim.b[buf].straps_parent = buf
    handler = streamed_progress(case[2])
    assert.are.equal("ok", run())
    assert.are.equal(1, #calls)
    assert.is_truthy(turn_text():find("%%[straps:assistant_commentary]%%\nZq-working", 1, true), turn_text())
    assert.are.equal("", require("straps.call_report").answer(buf))
  end)
end

it("withholds the continuation when a transcript line is rewritten between two deltas", function()
  handler = streamed_progress(function() vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "Zq-history-edit" }) end, "Zq-working more",
    " more")
  assert.are.equal("ok", run())
  assert.are.equal(1, #calls)
  assert.is_truthy(turn_text():find("%%[straps:assistant_commentary]%%\nZq-working more", 1, true), turn_text())
end)

it("withholds the continuation when the items streamed in another order than the content lists them", function()
  handler = function(_, ctx, n)
    if n > 1 then return response({ text("Done.", "final_answer") }) end
    ctx.emit({ type = "text_delta", output_index = 1, text = "Zq-second", phase = "commentary" })
    ctx.emit({ type = "text_delta", output_index = 0, text = "Zq-first", phase = "commentary" })
    await_text(ctx, "Zq-first")
    local first, second = text("Zq-first", "commentary"), text("Zq-second", "commentary")
    first.output_index, second.output_index = 0, 1
    return response({ first, second }, true)
  end
  assert.are.equal("ok", run())
  assert.are.equal(1, #calls)
end)

for _, case in ipairs({
  { "a final answer", function(ctx) ctx.emit({ type = "text_delta", output_index = 0, text = "Zq-final", phase = "final_answer" }) end,
    "Zq-final\nstraps: run error: transport failed" },
  { "commentary and a final answer", function(ctx)
    ctx.emit({ type = "text_delta", output_index = 0, text = "Zq-comment", phase = "commentary" })
    ctx.emit({ type = "text_delta", output_index = 1, text = "Zq-final", phase = "final_answer" })
  end, "Zq-final\nstraps: run error: transport failed" },
  { "commentary alone", function(ctx) ctx.emit({ type = "text_delta", output_index = 0, text = "Zq-comment", phase = "commentary" }) end,
    "straps: run error: transport failed" },
}) do
  it("answers a child whose request failed after streaming " .. case[1] .. " with the error note", function()
    vim.b[buf].straps_parent = buf
    handler = function(_, ctx)
      case[2](ctx)
      ctx.await(function(resolve) vim.schedule(resolve) end)
      error("transport failed", 0)
    end
    assert.are.equal("error", run())
    assert.are.equal(case[3], require("straps.call_report").answer(buf))
  end)
end

it("answers a child with its final answer alone when commentary precedes it and a tool call follows it", function()
  vim.b[buf].straps_parent = buf
  define_ping("return function() return 'pong' end")
  vim.b[buf].straps_max_turns = 1
  handler = function()
    local result = response({ text("Zq-comment", "commentary"), text("Zq-final", "final_answer"), { type = "tool_use", id = "p",
      name = "phase_ping", input = vim.empty_dict() } })
    result.stop_reason = "tool_use"
    return result
  end
  assert.are.equal("max_turns", run())
  assert.are.equal("Zq-final", require("straps.call_report").answer(buf))
end)

local function two_streamed(content)
  return function(_, ctx, n)
    if n > 1 then return response({ text("Done.", "final_answer") }) end
    ctx.emit({ type = "text_delta", output_index = 0, text = "Zq-one", phase = "commentary" })
    ctx.emit({ type = "text_delta", output_index = 1, text = "Zq-two", phase = "commentary" })
    await_text(ctx, "Zq-two")
    return response(content, true)
  end
end

it("continues when both streamed items have a content block", function()
  handler = two_streamed({ text("Zq-one", "commentary"), text("Zq-two", "commentary") })
  assert.are.equal("ok", run())
  assert.are.equal(2, #calls)
end)

it("withholds the continuation when a streamed item has no content block", function()
  handler = two_streamed({ text("Zq-one", "commentary") })
  assert.are.equal("ok", run())
  assert.are.equal(1, #calls)
end)

it("withholds the continuation when an un-streamed text block is appended after the block of a later item", function()
  handler = function(_, ctx, n)
    if n > 1 then return response({ text("Done.", "final_answer") }) end
    ctx.emit({ type = "text_delta", output_index = 1, text = "Zq-two", phase = "commentary" })
    await_text(ctx, "Zq-two")
    local one, two = text("Zq-one", "commentary"), text("Zq-two", "commentary")
    one.output_index, two.output_index = 0, 1
    return response({ one, two }, true)
  end
  assert.are.equal("ok", run())
  assert.are.equal(1, #calls)
end)

it("withholds the continuation when the streamed text differs from the content", function()
  handler = streamed_progress(nil, "Snapshot")
  assert.are.equal("ok", run())
  assert.are.equal(1, #calls)
  assert.is_truthy(turn_text():find("%%[straps:assistant_commentary]%%\nZq-working", 1, true), turn_text())
  assert.is_nil(turn_text():find("Snapshot", 1, true), turn_text())
end)

it("saves the progress text before the continuation goes out", function()
  local saved
  handler = function(_, ctx, n)
    if n == 1 then
      ctx.emit({ type = "text_delta", output_index = 0, text = "Checking.", phase = "commentary" })
      ctx.await(function(resolve) vim.schedule(resolve) end)
      return response({ text("Checking.", "commentary") }, true)
    end
    saved = table.concat(vim.fn.readfile(vim.api.nvim_buf_get_name(buf)), "\n")
    return response({ text("Done.", "final_answer") })
  end
  assert.are.equal("ok", run())
  assert.matches("Checking.", saved, 1, true)
end)

for _, change in ipairs({ { "keeps", "saved", 2 }, { "drops", "edited", 1 } }) do
  it(change[1] .. " the continuation when the session is " .. change[2] .. " before it goes out", function()
    handler = function(_, _, n)
      if n == 1 then return response({ text("Checking.", "commentary") }, true) end
      return response({ text("Done.", "final_answer") })
    end
    local provider = registry.call
    registry.call = function(name, ...)
      if name == "fn.build_tools" and #calls == 1 then
        if change[2] == "edited" then vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "EDITED" }) end
        vim.bo[buf].modified = true
        vim.api.nvim_buf_call(buf, function() vim.cmd("silent write") end)
      end
      return provider(name, ...)
    end
    assert.are.equal("ok", run())
    assert.are.equal(change[3], #calls)
  end)
end

it("stops if the selected model changes", function()
  handler = function()
    vim.b[buf].straps_openai_model = "changed"
    return response({ text("Working", "commentary") }, true)
  end
  assert.are.equal("ok", run())
  assert.are.equal(1, #calls)
end)

it("dispatches real steering instead of continuing the assistant tail", function()
  local guarded
  handler = function(_, ctx, n)
    if n == 1 then
      loop.steer(buf, "Change direction", { quiet = true })
      return response({ text("Working", "commentary") }, true)
    end
    guarded = ctx.continue_guard
    return response({ text("Done", "final_answer") })
  end
  assert.are.equal("ok", run())
  assert.are.equal(2, #calls)
  assert.are.equal("user", calls[2][3].role)
  assert.are.equal("Change direction", calls[2][3].content[1].text)
  assert.is_nil(guarded)
end)

it("keeps blank handling when evidence leaves no visible commentary", function()
  state.append(buf, "tool_use", { name = "ping", id = "p" }, "{}")
  state.append(buf, "tool_result", { name = "ping", id = "p" }, "source")
  handler = function() return response({ text("[[straps-evidence]] {}", "commentary") }, true) end
  assert.are.equal("blank", run())
  assert.are.equal(1, #calls)
end)

it("ends incomplete commentary", function()
  handler = function()
    local result = response({ text("Partial", "commentary") }, true)
    result.complete = false
    return result
  end
  assert.are.equal("ok", run())
  assert.are.equal(1, #calls)
end)

it("preserves text and tool order, runs one call, and keeps terminal-only text", function()
  define_ping("return function() _G.phase_ping = _G.phase_ping + 1; return 'pong' end")
  _G.phase_ping = 0
  local tool = { type = "tool_use", id = "p", name = "phase_ping", input = vim.empty_dict() }
  handler = function(_, ctx, n)
    if n > 1 then return response({ text("Done", "final_answer") }) end
    ctx.emit({ type = "text_delta", text = "First", phase = "commentary" })
    local result = response({ text("First", "commentary"), tool, text("\nSecond \n", vim.NIL) })
    result.stop_reason = "tool_use"
    return result
  end
  assert.are.equal("ok", run())
  assert.are.equal(1, _G.phase_ping)
  assert.are.same({ text("First", "commentary"), tool, text("\nSecond \n", vim.NIL) }, calls[2][2].content)
  assert.are.equal("pong", calls[2][3].content[1].content)
end)

it("binds the completed claim of a streamed final item that holds its declaration", function()
  state.append(buf, "tool_use", { name = "ping", id = "p" }, "{}")
  state.append(buf, "tool_result", { name = "ping", id = "p" }, "result-one")
  local decl = '[[straps-evidence]] {"claim":"Found it.","quote":"result-one"}'
  local streamed
  handler = function(_, ctx)
    ctx.emit({ type = "text_delta", output_index = 0, text = "Checking", phase = "commentary" })
    ctx.emit({ type = "text_delta", output_index = 1, text = "Found it.\n" .. decl, phase = "final_answer" })
    await_text(ctx, decl)
    streamed = turn_text()
    return response({ text("Checking", "commentary"), text("Found it.\n" .. decl, "final_answer") })
  end
  assert.are.equal("ok", run())
  assert.is_truthy(streamed:find("%%[straps:assistant_final_answer]%%\nFound it.\n" .. decl, 1, true), streamed)
  assert.are.equal(streamed, turn_text():sub(1, #streamed))
  vim.api.nvim_set_current_buf(buf)
  local row = vim.fn.search("^Found it\\.$", "w")
  assert.is_true(row > 0)
  assert.are.equal("↳ gE evidence", require("straps.evidence").winbar_hint())
end)

it("answers a child with the final answer streamed in two parts of one item", function()
  vim.b[buf].straps_parent = buf
  handler = function(_, ctx)
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = "Zq-zero. ", phase = "final_answer" })
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 1, text = "Zq-one." })
    ctx.await(function(resolve) vim.schedule(resolve) end)
    return response({ text("Zq-zero. Zq-one.", "final_answer") })
  end
  assert.are.equal("ok", run())
  assert.are.equal("Zq-zero. Zq-one.", require("straps.call_report").answer(buf))
end)

for _, case in ipairs({
  { "inserted", function() vim.api.nvim_buf_set_lines(buf, 1, 1, false, { "Zq-inserted" }) end },
  { "deleted", function() vim.api.nvim_buf_set_lines(buf, 1, 2, false, {}) end },
}) do
  it("corrects the phase marker and appends the content tail after a line is " .. case[1] .. " above the turn", function()
    vim.b[buf].straps_parent = buf
    handler = function(_, ctx)
      ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = "Zq-working" })
      await_text(ctx, "Zq-working")
      case[2]()
      return response({ text("Zq-working more", "commentary") }, true)
    end
    assert.are.equal("ok", run())
    assert.is_truthy(turn_text():find("%%[straps:assistant_commentary]%%\nZq-working more", 1, true), turn_text())
    assert.is_nil(turn_text():find("%%[straps:assistant_message]%%", 1, true), turn_text())
    assert.are.equal(case[1] == "inserted", turn_text():find("Zq-inserted", 1, true) ~= nil)
    assert.are.equal("", require("straps.call_report").answer(buf))
  end)
end

it("answers a child whose provider returned malformed content with the streamed text and the error note", function()
  vim.b[buf].straps_parent = buf
  handler = function(_, ctx)
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = "Zq-partial" })
    ctx.await(function(resolve) vim.schedule(resolve) end)
    return { complete = true, stop_reason = "end_turn", content = { "bad" } }
  end
  assert.are.equal("error", run())
  local expected = "Zq-partial\nstraps: run error: fn.provider content must be a list of blocks"
  assert.are.equal(expected, require("straps.call_report").answer(buf))
end)

it("answers a child whose stream failed with the streamed text and the error note", function()
  vim.b[buf].straps_parent = buf
  handler = function(_, ctx)
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = "Zq-partial" })
    error("transport failed", 0)
  end
  assert.are.equal("error", run())
  assert.are.equal("Zq-partial\nstraps: run error: transport failed", require("straps.call_report").answer(buf))
end)

local function frame_clock()
  local hrtime, defer = vim.uv.hrtime, vim.defer_fn
  local now, pending = 0
  finally(function() vim.uv.hrtime, vim.defer_fn = hrtime, defer end)
  vim.uv.hrtime = function() return now * 1e6 end
  vim.defer_fn = function(fn, ms)
    if ms ~= 16 then return defer(fn, ms) end
    pending = fn
  end
  return function()
    now = now + 16
    local frame = pending
    pending = nil
    if frame then frame() end
  end
end

it("keeps the first deadline when more text arrives between frames", function()
  local tick = frame_clock()
  local first, later = ("a"):rep(64), ("b"):rep(96)
  local snapshots = {}
  handler = function(_, ctx)
    ctx.emit({ type = "text_delta", text = first })
    ctx.await(function(resolve) vim.schedule(resolve) end)
    for _ = 1, 4 do tick() end
    ctx.emit({ type = "text_delta", text = later })
    ctx.await(function(resolve) vim.schedule(resolve) end)
    for i = 1, 5 do
      snapshots[i] = turn_text():match("\n(aa+[ab]*)")
      tick()
    end
    return response({ text(first .. later, "final_answer") })
  end
  assert.are.equal("ok", run())
  assert.are.same({ first:sub(1, 40), first .. later:sub(1, 16), first .. later:sub(1, 56), first .. later, first .. later }, snapshots)
end)

it("shows twelve items in arrival order by the first deadline", function()
  local tick, expected, streamed = frame_clock(), {}
  handler = function(_, ctx)
    local content = {}
    for i = 1, 12 do
      local value = ("Zq%02d"):format(i)
      expected[i] = value
      content[i] = text(value, "commentary")
      ctx.emit({ type = "text_delta", output_index = 12 - i, text = value, phase = "commentary" })
    end
    ctx.await(function(resolve) vim.schedule(resolve) end)
    for _ = 1, 8 do tick() end
    streamed = {}
    for value in turn_text():gmatch("\n(Zq%d+)") do streamed[#streamed + 1] = value end
    return response(content)
  end
  assert.are.equal("ok", run())
  assert.are.same(expected, streamed)
end)

it("appends consecutive deltas for one item once per frame", function()
  local append_text, appends, snapshot = state.append_text, {}
  finally(function() state.append_text = append_text end)
  local tick = frame_clock()
  handler = function(_, ctx)
    ctx.emit({ type = "text_delta", output_index = 0, text = "Zq-" })
    ctx.await(function(resolve) vim.schedule(resolve) end)
    state.append_text = function(b, value, ...)
      appends[#appends + 1] = value
      return append_text(b, value, ...)
    end
    for i = 1, 8 do ctx.emit({ type = "text_delta", output_index = 0, text = tostring(i) }) end
    ctx.await(function(resolve) vim.schedule(resolve) end)
    tick()
    snapshot = vim.list_extend({}, appends)
    return response({ text("Zq-12345678", "final_answer") })
  end
  assert.are.equal("ok", run())
  assert.are.same({ "1234", "5678" }, snapshot)
end)

it("streams an evidence declaration split across deltas as one line", function()
  state.append(buf, "tool_use", { name = "ping", id = "p" }, "{}")
  state.append(buf, "tool_result", { name = "ping", id = "p" }, "result-one")
  local streamed
  handler = function(_, ctx)
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = "Found it.\n[[straps-" })
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = 'evidence]] {"claim":"Found it.",' })
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = '"quote":"result-one"}' })
    await_text(ctx, '"quote":"result-one"}')
    streamed = turn_text()
    return response({ text('Found it.\n[[straps-evidence]] {"claim":"Found it.","quote":"result-one"}', "final_answer") })
  end
  assert.are.equal("ok", run())
  local at = assert(streamed:find("Found it.", 1, true), streamed)
  local tail = streamed:sub(at)
  assert.is_truthy(tail:find('Found it.\n[[straps-evidence]] {"claim":"Found it.","quote":"result-one"}', 1, true), tail)
end)

it("writes a second item as its own block and a later delta for the first item into the first block", function()
  local streamed
  handler = function(_, ctx)
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = "Visible " })
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = "prose" })
    ctx.emit({ type = "text_delta", output_index = 1, content_index = 0, text = "Second" })
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = "Later" })
    await_text(ctx, "Later")
    streamed = turn_text()
    error("transport failed", 0)
  end
  assert.are.equal("error", run())
  assert.truthy(streamed:find("%%[straps:assistant_message]%%\nVisible proseLater\n\n%%[straps:assistant_message]%%\nSecond", 1, true),
    streamed)
  assert.are.equal(streamed, turn_text():sub(1, #streamed))
end)

it("shows a delta with output_index 0 and a later delta with no output_index as one item", function()
  local streamed
  handler = function(_, ctx)
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = "Zq-first " })
    ctx.emit({ type = "text_delta", text = "Zq-second" })
    await_text(ctx, "Zq-second")
    streamed = turn_text()
    error("transport failed", 0)
  end
  assert.are.equal("error", run())
  assert.truthy(streamed:find("Zq-first Zq-second", 1, true), streamed)
end)

local function after_question()
  local all = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  local _, e = assert(all:find("\nquestion\n", 1, true))
  return all:sub(e + 1)
end

it("keeps a final-item declaration from a response to a request with no tool results", function()
  local decl = '[[straps-evidence]] {"claim":"Zq-two.","quote":"nothing"}'
  handler = function() return response({ text("Zq-one", "commentary"), text("Zq-two.\n" .. decl, "final_answer") }) end
  assert.are.equal("ok", run())
  local tail = after_question()
  assert.is_truthy(tail:find("Zq-one", 1, true))
  assert.is_truthy(tail:find("Zq-two.\n" .. decl, 1, true))
end)

it("writes a later delta of the first item into its block after a second item opened when the stream fails", function()
  handler = function(_, ctx)
    local function emit(output, value)
      ctx.emit({ type = "text_delta", output_index = output, content_index = 0, text = value })
    end
    emit(0, 'Zq-checking\n[[straps-evidence]] {"quote":"')
    emit(1, "\n\nProse")
    emit(0, '\n\nprivate-tail"}')
    error("transport failed", 0)
  end
  assert.are.equal("error", run())
  local tail = after_question()
  local expected = 'Zq-checking\n[[straps-evidence]] {"quote":"\n\nprivate-tail"}\n\n%%[straps:assistant_message]%%\n\n\nProse'
  assert.is_truthy(tail:find(expected, 1, true), tail)
end)
