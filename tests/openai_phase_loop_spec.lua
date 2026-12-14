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

local function response(content, commentary)
  return { ordered_output = true, complete = true, content = content, stop_reason = "end_turn", commentary_only = commentary, phase_route = route }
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

it("dispatches a commentary tail on the same route without a user message", function()
  local guard_good, guard_changed
  handler = function(_, ctx, n)
    if n == 1 then return response({ text("Checking.", "commentary") }, true) end
    guard_good, guard_changed = ctx.phase_guard(route), ctx.phase_guard(vim.tbl_extend("force", route, { credential = "other" }))
    return response({ text("Done.", "final_answer") })
  end
  assert.are.equal("ok", run())
  assert.are.equal(2, #calls)
  assert.are.same({ role = "assistant", content = { text("Checking.", "commentary") } }, calls[2][2])
  assert.are.equal(2, #calls[2])
  assert.is_true(guard_good)
  assert.is_false(guard_changed)
end)

it("continues the commentary tail when an empty steering queue appears before dispatch", function()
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

it("limits repeated commentary with max_turns", function()
  vim.b[buf].straps_max_turns = 2
  handler = function() return response({ text("Working", "commentary") }, true) end
  assert.are.equal("max_turns", run())
  assert.are.equal(2, #calls)
end)

it("keeps streaming edits and withholds the continuation", function()
  vim.b[buf].straps_parent = buf
  local preview
  handler = function(_, ctx)
    ctx.emit({ type = "text_delta", output_index = 0, text = "Working" })
    ctx.await(function(resolve) vim.schedule(resolve) end)
    preview = state.transcript_lines(buf)
    state.append_text(buf, " user edit")
    return response({ text("Snapshot", "commentary") }, true)
  end
  assert.are.equal("ok", run())
  assert.are.equal("Working", preview[#preview])
  assert.is_truthy(table.concat(state.transcript_lines(buf), "\n"):find("Working user edit", 1, true))
  assert.are.equal(1, #calls)
  assert.are.equal("", require("straps.call_report").answer(buf))
end)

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
    guarded = ctx.phase_guard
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
  registry.define({ name = "hook.confirm", kind = "hook", source = "return function() return true end" })
  registry.define({ name = "tool.phase_ping", kind = "tool", capability = "agent_tool", source = "return function() _G.phase_ping = _G.phase_ping + 1; return 'pong' end" })
  _G.phase_ping = 0
  local tool = { type = "tool_use", id = "p", name = "phase_ping", input = vim.empty_dict() }
  handler = function(_, ctx, n)
    if n > 1 then return response({ text("Done", "final_answer") }) end
    ctx.emit({ type = "text_delta", text = "preview only" })
    local result = response({ text("First", "commentary"), tool, text("\nSecond \n", vim.NIL) })
    result.stop_reason = "tool_use"
    return result
  end
  assert.are.equal("ok", run())
  assert.are.equal(1, _G.phase_ping)
  assert.are.same({ text("First", "commentary"), tool, text("\nSecond \n", vim.NIL) }, calls[2][2].content)
  assert.are.equal("pong", calls[2][3].content[1].content)
end)

it("filters declarations at item boundaries and binds completed claims", function()
  state.append(buf, "tool_use", { name = "ping", id = "p" }, "{}")
  state.append(buf, "tool_result", { name = "ping", id = "p" }, "result-one")
  local decl = '[[straps-evidence]] {"claim":"Found it.","quote":"result-one"}'
  local preview
  handler = function(_, ctx)
    ctx.emit({ type = "text_delta", output_index = 0, text = "Checking" })
    ctx.emit({ type = "text_delta", output_index = 1, text = decl })
    ctx.await(function(resolve) vim.schedule(resolve) end)
    preview = table.concat(state.transcript_lines(buf), "\n")
    return response({ text("Checking", "commentary"), text("Found it.\n" .. decl, "final_answer") })
  end
  assert.are.equal("ok", run())
  assert.is_nil(preview:find(decl, 1, true))
  assert.is_nil(table.concat(state.transcript_lines(buf), "\n"):find(decl, 1, true))
  vim.api.nvim_set_current_buf(buf)
  local row = vim.fn.search("^Found it\\.$", "w")
  assert.is_true(row > 0)
  assert.are.equal("↳ gE evidence", require("straps.evidence").winbar_hint())
end)

for _, other in ipairs({ { output = 1, content = 0 }, { output = 0, content = 1 } }) do
  it(("withholds interleaved evidence after (%d, %d) when the stream fails"):format(other.output, other.content), function()
    state.append(buf, "tool_use", { name = "ping", id = "p" }, "{}")
    state.append(buf, "tool_result", { name = "ping", id = "p" }, "source")
    handler = function(_, ctx)
      local function emit(output, content, value)
        ctx.emit({ type = "text_delta", output_index = output, content_index = content, text = value })
      end
      emit(0, 0, 'Checking\n[[straps-evidence]] {"quote":"')
      emit(other.output, other.content, "\n\nProse")
      emit(0, 0, '\n\nprivate-tail"}')
      error("transport failed", 0)
    end
    assert.are.equal("error", run())
    assert.is_nil(table.concat(state.transcript_lines(buf), "\n"):find("private-tail", 1, true))
  end)
end

it("excludes a failed indexed child preview from its answer", function()
  vim.b[buf].straps_parent = buf
  handler = function(_, ctx)
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = "Working" })
    error("transport failed", 0)
  end
  assert.are.equal("error", run())
  assert.are.equal("", require("straps.call_report").answer(buf))
end)

it("withholds evidence preview when a later content part arrives first", function()
  state.append(buf, "tool_use", { name = "ping", id = "p" }, "{}")
  state.append(buf, "tool_result", { name = "ping", id = "p" }, "source")
  handler = function(_, ctx)
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 1, text = 'private-tail"}' })
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = '[[straps-evidence]] {"quote":"' })
    error("transport failed", 0)
  end
  assert.are.equal("error", run())
  assert.is_nil(table.concat(state.transcript_lines(buf), "\n"):find("private-tail", 1, true))
end)

it("writes the deltas queued before a flush with one transcript append", function()
  local append_text, appends = state.append_text, 0
  state.append_text = function(...)
    appends = appends + 1
    return append_text(...)
  end
  finally(function() state.append_text = append_text end)
  local preview
  handler = function(_, ctx)
    appends = 0
    for i = 1, 5 do ctx.emit({ type = "text_delta", output_index = 0, text = "part" .. i .. " " }) end
    ctx.await(function(resolve) vim.schedule(resolve) end)
    preview = table.concat(state.transcript_lines(buf), "\n")
    return response({ text("part1 part2 part3 part4 part5 ", "final_answer") })
  end
  assert.are.equal("ok", run())
  assert.truthy(preview:find("part1 part2 part3 part4 part5", 1, true), preview)
  assert.are.equal(1, appends)
end)

it("filters an evidence declaration split across deltas of one flush", function()
  state.append(buf, "tool_use", { name = "ping", id = "p" }, "{}")
  state.append(buf, "tool_result", { name = "ping", id = "p" }, "result-one")
  local preview
  handler = function(_, ctx)
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = "Found it.\n[[straps-" })
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = 'evidence]] {"claim":"Found it.",' })
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = '"quote":"result-one"}' })
    ctx.await(function(resolve) vim.schedule(resolve) end)
    preview = table.concat(state.transcript_lines(buf), "\n")
    return response({ text('Found it.\n[[straps-evidence]] {"claim":"Found it.","quote":"result-one"}', "final_answer") })
  end
  assert.are.equal("ok", run())
  local at = assert(preview:find("Found it.", 1, true), preview)
  local tail = preview:sub(at)
  assert.is_nil(tail:find("straps-", 1, true), tail)
  assert.is_nil(tail:find("result-one", 1, true), tail)
end)

it("shows the deltas before a second content part in the same flush and hides the rest", function()
  state.append(buf, "tool_use", { name = "ping", id = "p" }, "{}")
  state.append(buf, "tool_result", { name = "ping", id = "p" }, "source")
  local preview
  handler = function(_, ctx)
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = "Visible " })
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = "prose" })
    ctx.emit({ type = "text_delta", output_index = 1, content_index = 0, text = "Hidden" })
    ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = "Later" })
    ctx.await(function(resolve) vim.schedule(resolve) end)
    preview = table.concat(state.transcript_lines(buf), "\n")
    error("transport failed", 0)
  end
  assert.are.equal("error", run())
  assert.truthy(preview:find("Visible prose", 1, true), preview)
  assert.is_nil(preview:find("Hidden", 1, true), preview)
  assert.is_nil(preview:find("Later", 1, true), preview)
end)
