-- tests/loop_spec.lua — agent loop tests. Run from the repo root:
--   busted tests/loop_spec.lua
-- No network: fn.provider is redefined with scripted stubs (this late-binding
-- redefinition IS the architecture under test). Plain asserts.

local script = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(script, ":p"), ":h:h")
vim.opt.runtimepath:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
-- Registers fn.provider/fn.anthropic_api_key/fn.build_tools/fn.system_prompt and, as a
-- side effect, syntax-checks + compiles every embedded provider source.
require("straps.provider").register()
-- Hermetic: durable sessions write under a throwaway dir, never the real data dir.
require("straps").config.session_dir = vim.fn.tempname()


local function define(name, kind, doc, source)
  registry.define({ name = name, kind = kind, capability = kind == "tool" and "agent_tool" or nil, doc = doc, source = source })
end

local function buf_text(bufnr)
  return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
end

local function last_marker(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  for i = #lines, 1, -1 do
    if lines[i]:find("%%[straps:", 1, true) == 1 and lines[i] ~= "%%[straps:draft]%%" then
      return lines[i]
    end
  end
end

local function new_session_with_prompt(text)
  local bufnr = state.new_session()
  state.append_text(bufnr, text)
  return bufnr
end

local function wait_done(bufnr)
  assert(vim.wait(5000, function() return not loop.running(bufnr) end, 10),
    "run did not finish within 5s")
end

local function allow_all()
  define("hook.confirm", "hook", "test: allow everything", "return function() return true end")
end

local function assert_harness_note(bufnr, needle)
  local found
  for _, msg in ipairs(state.parse(bufnr).messages) do
    for _, part in ipairs(msg.content) do
      if part.type == "text" and part.text:find(needle, 1, true) then
        found = { role = msg.role, text = part.text }
      end
    end
  end
  assert(found, "missing note: " .. needle)
  assert.are.equal("user", found.role)
  assert.are.equal("[straps] ", found.text:sub(1, 9))
  local messages = state.parse(bufnr).messages
  assert.are.equal("user", messages[#messages].role)
end

allow_all()

it("provider entries registered and compiled", function()
  for _, name in ipairs({ "fn.provider", "fn.anthropic_api_key", "fn.build_tools", "fn.system_prompt" }) do
    local e = registry.get(name)
    assert(e, name .. " not registered")
    assert(e.fn == nil, name .. " view must not expose the compiled fn")
  end
  assert(registry.call("fn.system_prompt"):find("registry_define", 1, true),
    "system prompt does not teach self-extension")
end)

it("tool loop with mid-run tool.ping redefinition", function()
  define("tool.ping", "tool", "ping v1", [[return function() return "pong-1" end]])
  _G.straps_test_calls = 0
  -- 3-turn script: ping, then (redefine tool.ping!) ping again, then text.
  -- Emits happen before resolve, like the real provider's stdout callbacks.
  define("fn.provider", "fn", "test: scripted 3-turn provider", [==[
return function(req, ctx)
  _G.straps_test_calls = _G.straps_test_calls + 1
  local n = _G.straps_test_calls
  ctx.await(function(resolve)
    vim.defer_fn(function()
      if n == 3 then ctx.emit({ type = "text_delta", text = "done" }) end
      resolve()
    end, 5)
  end)
  if n == 1 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "t1", name = "ping", input = vim.empty_dict() },
    } }
  elseif n == 2 then
    -- mid-run redefinition: the run's next tool.ping call must pick this up
    require("straps.registry").define({
      name = "tool.ping", kind = "tool", capability = "lua", doc = "ping v2",
      source = [[return function() return "pong-2" end]],
    })
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "t2", name = "ping", input = vim.empty_dict() },
    } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } }
end
]==])

  local bufnr = new_session_with_prompt("please ping twice")
  loop.start(bufnr)
  wait_done(bufnr)

  local text = buf_text(bufnr)
  assert(_G.straps_test_calls == 3, "provider called " .. _G.straps_test_calls .. " times, want 3")
  assert(text:find("pong-1", 1, true), "missing result of tool.ping v1")
  assert(text:find("pong-2", 1, true), "mid-run redefinition of tool.ping not picked up")
  assert(text:find("done", 1, true), "missing streamed final assistant text")

  -- transcript round-trips: tool_use/tool_result blocks parse with ids intact
  local flat = vim.json.encode(state.parse(bufnr).messages)
  assert(flat:find("t1", 1, true) and flat:find("t2", 1, true), "tool ids lost in parse")
  assert(flat:find("tool_result", 1, true), "parsed messages missing tool_result")

  -- run ended cleanly: flag cleared, fresh prompt area appended
  assert(not loop.running(bufnr), "running flag not cleared")
  assert(last_marker(bufnr):find("user", 1, true), "no trailing user block after run")
end)

it("fires StrapsRunStart, StrapsRunEnd and StrapsStatusChanged User autocmds", function()
  define("fn.provider", "fn", "test: one-turn text provider", [==[
return function(req, ctx)
  ctx.emit({ type = "text_delta", text = "hi" })
  return { stop_reason = "end_turn", content = { { type = "text", text = "hi" } } }
end
]==])
  local seen = { start = {}, finish = {}, status = {}, order = {} }
  local group = vim.api.nvim_create_augroup("straps_test_run_events", { clear = true })
  vim.api.nvim_create_autocmd("User", { group = group, pattern = "StrapsRunStart",
    callback = function(a) table.insert(seen.start, a.data) end })
  vim.api.nvim_create_autocmd("User", { group = group, pattern = "StrapsRunEnd",
    callback = function(a) table.insert(seen.finish, a.data) table.insert(seen.order, "end") end })
  vim.api.nvim_create_autocmd("User", { group = group, pattern = "StrapsStatusChanged",
    callback = function(a) table.insert(seen.status, a.data) table.insert(seen.order, a.data.status) end })

  local bufnr = new_session_with_prompt("say hi")
  loop.start(bufnr)
  wait_done(bufnr)
  vim.api.nvim_del_augroup_by_id(group)

  assert(#seen.start == 1, "StrapsRunStart fired " .. #seen.start .. " times, want 1")
  assert(seen.start[1].bufnr == bufnr, "StrapsRunStart data.bufnr wrong")
  assert(#seen.finish == 1, "StrapsRunEnd fired " .. #seen.finish .. " times, want 1")
  assert(seen.finish[1].bufnr == bufnr, "StrapsRunEnd data.bufnr wrong")
  assert(seen.finish[1].reason == "ok", "StrapsRunEnd reason " .. tostring(seen.finish[1].reason))
  assert(type(seen.finish[1].turns) == "number", "StrapsRunEnd data.turns not a number")
  assert(#seen.status == 2, "StrapsStatusChanged fired " .. #seen.status .. " times, want 2")
  assert(seen.status[1].status == "running" and seen.status[2].status == "idle",
    "StrapsStatusChanged order wrong")
  assert(seen.status[1].bufnr == bufnr and seen.status[2].bufnr == bufnr,
    "StrapsStatusChanged data.bufnr wrong")
  assert(vim.b[bufnr].straps_status == "idle", "b:straps_status not idle after run")
  assert(table.concat(seen.order, ",") == "running,idle,end",
    "idle StatusChanged must precede StrapsRunEnd, got " .. table.concat(seen.order, ","))
end)

it("StrapsRunEnd carries reason=cancelled on stop and lets a callback start the next run cleanly", function()
  define("fn.provider", "fn", "test: provider that awaits until cancelled", [==[
return function(req, ctx)
  ctx.await(function(resolve)
    ctx.on_cancel(function() resolve("killed") end)
    vim.defer_fn(function() resolve("timeout") end, 3000)
  end)
  if ctx.cancelled() then return { content = {}, stop_reason = "cancelled" } end
  return { stop_reason = "end_turn", content = { { type = "text", text = "x" } } }
end
]==])
  local reasons, mismatches, restarted = {}, 0, false
  local group = vim.api.nvim_create_augroup("straps_test_run_events_2", { clear = true })
  vim.api.nvim_create_autocmd("User", { group = group, pattern = "StrapsRunEnd",
    callback = function(a)
      table.insert(reasons, a.data.reason)
      if not restarted then
        restarted = true
        define("fn.provider", "fn", "test: one-turn", [==[
return function(req, ctx)
  ctx.emit({ type = "text_delta", text = "hi" })
  return { stop_reason = "end_turn", content = { { type = "text", text = "hi" } } }
end
]==])
        state.append_text(a.data.bufnr, "again")
        require("straps.loop").start(a.data.bufnr)
      end
    end })
  vim.api.nvim_create_autocmd("User", { group = group, pattern = "StrapsStatusChanged",
    callback = function(a)
      if vim.b[a.data.bufnr].straps_status ~= a.data.status then mismatches = mismatches + 1 end
    end })

  local bufnr = new_session_with_prompt("hang")
  loop.start(bufnr)
  assert(loop.running(bufnr), "run should be active while awaiting")
  loop.stop(bufnr)
  assert(vim.wait(5000, function() return #reasons == 2 and not loop.running(bufnr) end, 10),
    "expected two run ends, got " .. vim.inspect(reasons))
  vim.api.nvim_del_augroup_by_id(group)
  assert(reasons[1] == "cancelled", "first StrapsRunEnd reason: " .. tostring(reasons[1]))
  assert(reasons[2] == "ok", "second StrapsRunEnd reason: " .. tostring(reasons[2]))
  assert(mismatches == 0, mismatches .. " StrapsStatusChanged events disagreed with b:straps_status")
end)

it("a batched tool response replays as ONE assistant message with all tool_use blocks", function()
  allow_all()
  define("tool.ping", "tool", "ping",
    [[return function(input) return "pong-" .. (input.tag or "?") end]])
  _G.straps_test_calls = 0
  _G.straps_test_reqs = {}
  define("fn.provider", "fn", "test: two tool_use blocks in one response", [==[
return function(req, ctx)
  _G.straps_test_calls = _G.straps_test_calls + 1
  local n = _G.straps_test_calls
  _G.straps_test_reqs[n] = req
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  if n == 1 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "b1", name = "ping", input = { tag = "one" } },
      { type = "tool_use", id = "b2", name = "ping", input = { tag = "two" } },
    } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } }
end
]==])

  local bufnr = new_session_with_prompt("do two things at once")
  loop.start(bufnr)
  wait_done(bufnr)

  local text = buf_text(bufnr)
  assert(text:find("pong-one", 1, true) and text:find("pong-two", 1, true),
    "both batched tools should have run")

  -- Turn 2's request must carry the batch in API-native shape: one assistant
  -- message holding BOTH tool_use blocks, then one user message with both
  -- tool_results, order preserved — not two single-call turn pairs.
  local msgs = _G.straps_test_reqs[2].messages
  local a_idx
  for i, m in ipairs(msgs) do
    if m.role == "assistant" then
      local uses = {}
      for _, part in ipairs(m.content) do
        if part.type == "tool_use" then uses[#uses + 1] = part.id end
      end
      if #uses > 0 then
        assert(a_idx == nil, "tool_use blocks split across assistant messages")
        assert(#uses == 2, "assistant message has " .. #uses .. " tool_use blocks, want 2")
        assert(uses[1] == "b1" and uses[2] == "b2",
          "tool_use order lost: " .. table.concat(uses, ","))
        a_idx = i
      end
    end
  end
  assert(a_idx, "no assistant message with tool_use blocks")
  local results = {}
  for _, part in ipairs(msgs[a_idx + 1].content) do
    if part.type == "tool_result" then results[#results + 1] = part.tool_use_id end
  end
  assert(#results == 2 and results[1] == "b1" and results[2] == "b2",
    "tool_results not grouped in the following user message: " .. table.concat(results, ","))
end)

it("cancel mid-batch stubs results for unexecuted tool_use blocks", function()
  allow_all()
  define("tool.stopping", "tool", "stops the run when it executes", [==[
return function(input, ctx)
  require("straps.loop").stop(ctx.bufnr)
  return "ran-then-stopped"
end
]==])
  define("fn.provider", "fn", "test: a batch of two run-stopping tools", [==[
return function(req, ctx)
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  return { stop_reason = "tool_use", content = {
    { type = "tool_use", id = "c1", name = "stopping", input = vim.empty_dict() },
    { type = "tool_use", id = "c2", name = "stopping", input = vim.empty_dict() },
  } }
end
]==])

  local bufnr = new_session_with_prompt("stop mid-batch")
  loop.start(bufnr)
  wait_done(bufnr)

  local text = buf_text(bufnr)
  assert(text:find("ran-then-stopped", 1, true), "first tool of the batch should have run")
  assert(text:find("run cancelled before this tool executed", 1, true),
    "unexecuted tool_use missing its stub result")
  assert(text:find("[straps] run cancelled", 1, true), "missing cancellation note")

  -- Round-trip safety: every appended tool_use is paired with a result, so
  -- the next request cannot ship an unpaired tool_use block.
  local uses, results = 0, 0
  for _, m in ipairs(state.parse(bufnr).messages) do
    for _, part in ipairs(m.content) do
      if part.type == "tool_use" then uses = uses + 1 end
      if part.type == "tool_result" then results = results + 1 end
    end
  end
  assert(uses == 2 and results == 2,
    "unpaired tool blocks after cancel: " .. uses .. " uses, " .. results .. " results")
end)

it("confirm denial yields is_error tool_result and the run continues", function()
  define("tool.ping", "tool", "ping", [[return function() return "pong" end]])
  define("hook.confirm", "hook", "test: deny ping", [[
return function(name)
  if name == "ping" then return false, "nope" end
  return true
end
]])
  _G.straps_test_calls = 0
  define("fn.provider", "fn", "test: one denied tool then text", [==[
return function(req, ctx)
  _G.straps_test_calls = _G.straps_test_calls + 1
  local n = _G.straps_test_calls
  ctx.await(function(resolve)
    vim.defer_fn(function()
      if n == 2 then ctx.emit({ type = "text_delta", text = "after-deny" }) end
      resolve()
    end, 5)
  end)
  if n == 1 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "t1", name = "ping", input = vim.empty_dict() },
    } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "after-deny" } } }
end
]==])

  local bufnr = new_session_with_prompt("ping, but I will say no")
  loop.start(bufnr)
  wait_done(bufnr)

  local text = buf_text(bufnr)
  assert(text:find("user denied: nope", 1, true), "missing denial tool_result")
  assert(text:find('"is_error":true', 1, true), "denial not marked is_error")
  assert(not text:find("pong", 1, true), "denied tool ran anyway")
  assert(text:find("after-deny", 1, true), "run did not continue after denial")
  assert(not text:find("blocked by hook.confirm", 1, true), "plain denial labeled as a hook veto")

  allow_all()
end)

it("confirm returning false, reason, \"hook\" yields a hook-veto tool_result", function()
  define("tool.ping", "tool", "ping", [[return function() return "pong" end]])
  define("hook.confirm", "hook", "test: hook veto on ping", [[
return function(name)
  if name == "ping" then return false, "policy says no", "hook" end
  return true
end
]])
  _G.straps_test_calls = 0
  define("fn.provider", "fn", "test: one vetoed tool then text", [==[
return function(req, ctx)
  _G.straps_test_calls = _G.straps_test_calls + 1
  if _G.straps_test_calls == 1 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "t1", name = "ping", input = vim.empty_dict() },
    } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "after-veto" } } }
end
]==])

  local bufnr = new_session_with_prompt("ping, a hook will veto")
  loop.start(bufnr)
  wait_done(bufnr)

  local text = buf_text(bufnr)
  assert(text:find("blocked by hook.confirm: policy says no", 1, true), "missing hook-veto tool_result")
  assert(not text:find("user denied", 1, true), "hook veto labeled as a user denial")
  assert(text:find('"is_error":true', 1, true), "veto not marked is_error")
  assert(not text:find("pong", 1, true), "vetoed tool ran anyway")

  allow_all()
end)

it("provider error is appended as an assistant block and the run ends", function()
  define("fn.provider", "fn", "test: always errors",
    [[return function() error("provider exploded") end]])

  local bufnr = new_session_with_prompt("hi")
  loop.start(bufnr)
  wait_done(bufnr)

  local text = buf_text(bufnr)
  assert(text:find("provider exploded", 1, true), "error text not surfaced in transcript")
  assert(not loop.running(bufnr), "running flag not cleared after error")
  assert(last_marker(bufnr):find("user", 1, true), "no trailing user block after error")
end)

it("loop.stop mid-await cancels cleanly", function()
  _G.straps_test_started = false
  define("fn.provider", "fn", "test: hangs until cancelled", [==[
return function(req, ctx)
  _G.straps_test_started = true
  ctx.await(function(resolve)
    ctx.on_cancel(function() resolve("killed") end)
    vim.defer_fn(function() resolve("timeout") end, 3000) -- double-resolve is a no-op
  end)
  if ctx.cancelled() then
    return { content = {}, stop_reason = "cancelled" }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "should-not-appear" } } }
end
]==])

  local bufnr = new_session_with_prompt("hang")
  loop.start(bufnr)
  assert(_G.straps_test_started, "provider did not start")
  assert(loop.running(bufnr), "run should be active while awaiting")

  -- one run per buffer: a second start is refused, first run unaffected
  loop.start(bufnr)
  assert(loop.running(bufnr), "second start broke the active run")

  loop.stop(bufnr)
  assert(vim.wait(2000, function() return not loop.running(bufnr) end, 10),
    "stop did not end the run")

  local text = buf_text(bufnr)
  assert(text:find("cancelled", 1, true), "missing cancellation note")
  assert(not text:find("should-not-appear", 1, true), "run continued past cancellation")
  assert(last_marker(bufnr):find("user", 1, true), "no trailing user block after cancel")

  -- the buffer is reusable: a fresh run works after a cancelled one. The
  -- cancellation note is an assistant block, so the user must type a new
  -- message first (a bare re-run fails the trailing-assistant guard).
  state.append_text(bufnr, "try again")
  define("fn.provider", "fn", "test: immediate text", [==[
return function(req, ctx)
  ctx.await(function(resolve)
    vim.defer_fn(function()
      ctx.emit({ type = "text_delta", text = "recovered" })
      resolve()
    end, 5)
  end)
  return { stop_reason = "end_turn", content = { { type = "text", text = "recovered" } } }
end
]==])
  loop.start(bufnr)
  wait_done(bufnr)
  assert(buf_text(bufnr):find("recovered", 1, true), "buffer not reusable after stop")
end)

it("loop.stop cascades to running descendants (straps_parent tree)", function()
  define("fn.provider", "fn", "test: hangs until cancelled", [==[
return function(req, ctx)
  ctx.await(function(resolve)
    ctx.on_cancel(function() resolve("killed") end)
    vim.defer_fn(function() resolve("timeout") end, 5000)
  end)
  if ctx.cancelled() then
    return { content = {}, stop_reason = "cancelled" }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "should-not-appear" } } }
end
]==])
  local parent = new_session_with_prompt("hang")
  local child = new_session_with_prompt("hang")
  local grandchild = new_session_with_prompt("hang")
  local unrelated = new_session_with_prompt("hang")
  vim.b[child].straps_parent = parent
  vim.b[grandchild].straps_parent = child
  for _, b in ipairs({ parent, child, grandchild, unrelated }) do loop.start(b) end
  for _, b in ipairs({ parent, child, grandchild, unrelated }) do
    assert(loop.running(b), "run should be active while awaiting")
  end

  loop.stop(parent)
  assert(vim.wait(2000, function()
    return not (loop.running(parent) or loop.running(child) or loop.running(grandchild))
  end, 10), "stop did not cascade to every descendant")
  assert(loop.running(unrelated), "stop must not touch a session outside the tree")
  loop.stop(unrelated)
  assert(vim.wait(2000, function() return not loop.running(unrelated) end, 10))
  for _, b in ipairs({ child, grandchild }) do
    assert(buf_text(b):find("cancelled", 1, true), "descendant missing the cancellation note")
  end
end)

it("loop.stop forcibly ends a run whose tool never resolves", function()
  allow_all()
  local straps = require("straps")
  local prev_backstop = straps.config.stop_backstop_ms
  straps.config.stop_backstop_ms = 300
  local ok_case, err_case = pcall(function()

  -- A tool that awaits forever and registers NO cancel handler: without the
  -- backstop the run coroutine stays suspended in ctx.await after stop().
  _G.straps_test_wedged = false
  define("tool.wedge", "tool", "test: awaits forever, no cancel handler", [==[
return function(input, ctx)
  _G.straps_test_wedged = true
  ctx.await(function(resolve) end)
  return "unreachable"
end
]==])
  define("fn.provider", "fn", "test: one wedging tool then end_turn", [==[
return function(req, ctx)
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  return { stop_reason = "tool_use", content = {
    { type = "tool_use", id = "w1", name = "wedge", input = vim.empty_dict() },
  } }
end
]==])

  local bufnr = new_session_with_prompt("wedge")
  loop.start(bufnr)
  -- wait until the tool is in flight (awaiting with no way to resolve)
  assert(vim.wait(2000, function() return _G.straps_test_wedged end, 10),
    "wedging tool never started")
  assert(loop.running(bufnr), "run should still be active, wedged in the tool's await")

  loop.stop(bufnr)
  assert(vim.wait(2000, function() return not loop.running(bufnr) end, 10),
    "backstop did not force the wedged run to end")

  local text = buf_text(bufnr)
  assert(text:find("[straps] run cancelled", 1, true), "missing cancellation note")

  -- Every appended tool_use is paired with a result (the loop stubs results for
  -- cancelled tools), so the healed transcript ships no unpaired tool_use.
  local uses, results = 0, 0
  for _, m in ipairs(state.parse(bufnr).messages) do
    for _, part in ipairs(m.content) do
      if part.type == "tool_use" then uses = uses + 1 end
      if part.type == "tool_result" then results = results + 1 end
    end
  end
  assert(uses == 1 and results == 1,
    "unpaired tool blocks after forced end: " .. uses .. " uses, " .. results .. " results")
  end)
  straps.config.stop_backstop_ms = prev_backstop -- restore even when a mid-case assert fired
  assert(ok_case, err_case)
end)

it("VimLeavePre fires active runs' cancel fns (kills orphaned processes)", function()
  allow_all()
  -- A run wedged in a tool await, with a cancel handler standing in for the
  -- shell tools' group-kill: exit cleanup must invoke it synchronously.
  _G.straps_test_exit_killed = false
  _G.straps_test_exit_wedged = false
  define("tool.exit_wedge", "tool", "test: awaits forever, kill flag on cancel", [==[
return function(input, ctx)
  ctx.on_cancel(function() _G.straps_test_exit_killed = true end)
  _G.straps_test_exit_wedged = true
  ctx.await(function(resolve) end)
end
]==])
  define("fn.provider", "fn", "test: one wedging tool", [==[
return function(req, ctx)
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  return { stop_reason = "tool_use", content = {
    { type = "tool_use", id = "x1", name = "exit_wedge", input = vim.empty_dict() },
  } }
end
]==])

  local bufnr = new_session_with_prompt("wedge for exit")
  loop.start(bufnr)
  assert(vim.wait(2000, function() return _G.straps_test_exit_wedged end, 10),
    "wedging tool never started")
  assert(not _G.straps_test_exit_killed, "cancel fn ran before exit")

  vim.api.nvim_exec_autocmds("VimLeavePre", {})
  assert(_G.straps_test_exit_killed,
    "VimLeavePre did not fire the active run's cancel fns")

  -- Not exiting for real here: end the run via the backstop so later cases
  -- get a clean loop.
  local straps = require("straps")
  local prev_backstop = straps.config.stop_backstop_ms
  straps.config.stop_backstop_ms = 100
  loop.stop(bufnr)
  local ended = vim.wait(2000, function() return not loop.running(bufnr) end, 10)
  straps.config.stop_backstop_ms = prev_backstop
  assert(ended, "run did not end after stop")
end)

local function start_check(label, actual, expected)
  if vim.env.STRAPS_LOOP_START_COUNTERFACTUAL == label then expected = { counterfactual = label } end
  assert(vim.deep_equal(actual, expected), label .. ": got " .. vim.inspect(actual))
end

it("start returns true once a run is admitted, and can_start names why a start is refused", function()
  define("fn.provider", "fn", "test: awaits until released", [==[
return function(req, ctx)
  ctx.await(function(resolve) _G.straps_test_release = resolve end)
  ctx.emit({ type = "text_delta", text = "hi" })
  return { stop_reason = "end_turn", content = { { type = "text", text = "hi" } } }
end
]==])
  local bufnr = new_session_with_prompt("say hi")
  start_check("can-start-idle", { loop.can_start(bufnr) }, { true })
  start_check("start-admitted", loop.start(bufnr), true)
  start_check("can-start-running", { loop.can_start(bufnr) }, { false, "running" })
  local orig = vim.notify
  vim.notify = function() end
  local refused = loop.start(bufnr)
  vim.notify = orig
  start_check("start-refused", refused, nil)
  _G.straps_test_release()
  wait_done(bufnr)
  start_check("can-start-after", { loop.can_start(bufnr) }, { true })
end)

local function start_capturing_notify(bufnr)
  local notes, orig = {}, vim.notify
  vim.notify = function(msg, level) notes[#notes + 1] = { msg = msg, level = level } end
  local ok, err = pcall(loop.start, bufnr)
  vim.notify = orig
  assert(ok, err)
  return notes
end

it("empty conversation warns via notify, starts no run, appends nothing", function()
  define("fn.provider", "fn", "test: must not be called", [==[
return function() error("provider should not be reached for an empty conversation") end
]==])
  local bufnr = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false,
    { "%%[straps:system]%%", "sys", "", "%%[straps:user]%%" })
  local before = buf_text(bufnr)
  local notes = start_capturing_notify(bufnr)
  assert.is_false(loop.running(bufnr))
  assert.are.equal(before, buf_text(bufnr))
  assert.are.equal(1, #notes)
  assert.are.equal(vim.log.levels.WARN, notes[1].level)
  assert.truthy(notes[1].msg:find("nothing to send", 1, true))
end)

it("trailing assistant message warns via notify, starts no run, appends nothing", function()
  define("fn.provider", "fn", "test: must not be called", [==[
return function() error("provider should not be reached for a trailing assistant message") end
]==])
  local bufnr = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false,
    { "%%[straps:system]%%", "sys", "", "%%[straps:user]%%", "hi", "",
      "%%[straps:assistant]%%", "prior answer", "", "%%[straps:user]%%" })
  local before = buf_text(bufnr)
  local notes = start_capturing_notify(bufnr)
  assert.is_false(loop.running(bufnr))
  assert.are.equal(before, buf_text(bufnr))
  assert.are.equal(1, #notes)
  assert.are.equal(vim.log.levels.WARN, notes[1].level)
  assert.truthy(notes[1].msg:find("type your request in the composer", 1, true))
end)

it("stop_reason tool_use with no tool blocks errors, not a resend or user-blaming message", function()
  _G.straps_test_calls = 0
  define("fn.provider", "fn", "test: claims tool_use but requests no tools", [==[
return function(req, ctx)
  _G.straps_test_calls = _G.straps_test_calls + 1
  ctx.await(function(resolve)
    vim.defer_fn(function()
      ctx.emit({ type = "text_delta", text = "let me look" })
      resolve()
    end, 5)
  end)
  return { stop_reason = "tool_use", content = { { type = "text", text = "let me look" } } }
end
]==])
  local bufnr = new_session_with_prompt("go")
  loop.start(bufnr)
  wait_done(bufnr)
  assert(_G.straps_test_calls == 1,
    "provider called " .. _G.straps_test_calls .. " times, expected 1")
  local text = buf_text(bufnr)
  assert(text:find("requested no tools", 1, true), "missing malformed-turn error")
  assert(not text:find("type your request", 1, true),
    "mid-run failure misdiagnosed as an empty prompt")
end)

it("steering message is delivered on the next turn", function()
  allow_all()
  _G.straps_test_calls = 0
  _G.straps_test_reqs = {}
  -- Turn 1 streams text and returns end_turn, but steers BEFORE resolving —
  -- the drain at end-of-turn must trigger a second provider call.
  define("fn.provider", "fn", "test: steer while streaming the final answer", [==[
return function(req, ctx)
  _G.straps_test_calls = _G.straps_test_calls + 1
  local n = _G.straps_test_calls
  _G.straps_test_reqs[n] = req
  ctx.await(function(resolve)
    vim.defer_fn(function()
      if n == 1 then
        ctx.emit({ type = "text_delta", text = "first answer" })
        require("straps.loop").steer(_G.straps_test_bufnr, "also do X")
      else
        ctx.emit({ type = "text_delta", text = "second answer" })
      end
      resolve()
    end, 5)
  end)
  local text = n == 1 and "first answer" or "second answer"
  return { stop_reason = "end_turn", content = { { type = "text", text = text } } }
end
]==])

  local bufnr = new_session_with_prompt("do the thing")
  _G.straps_test_bufnr = bufnr
  loop.start(bufnr)
  wait_done(bufnr)

  assert(_G.straps_test_calls == 2,
    "provider called " .. _G.straps_test_calls .. " times, want 2")

  -- turn 2's request carries the steering text as an ordinary user message
  local found = false
  for _, msg in ipairs(_G.straps_test_reqs[2].messages) do
    if msg.role == "user" then
      for _, part in ipairs(msg.content) do
        if part.type == "text" and part.text == "also do X" then
          found = true
        end
      end
    end
  end
  assert(found, "turn 2 request missing the steering user message")

  -- transcript: a user block with the steering text, then turn 2's output
  local text = buf_text(bufnr)
  local upos = text:find("\nalso do X", 1, true)
  assert(upos and require("straps.provenance").get(bufnr).latest == "also do X", "transcript missing the submitted steering user block")
  local spos = text:find("second answer", 1, true)
  assert(spos and spos > upos, "turn-2 assistant output not after the steering block")

  assert(loop.steer(bufnr, "too late") == false,
    "steer must return false once the run has finished")
end)

it("progress events fire in order with a final done", function()
  allow_all()
  define("tool.ping", "tool", "ping", [[return function() return "pong" end]])
  _G.straps_test_progress = {}
  -- Replaces any default ui hook: recording only, no extmark assertions here.
  define("hook.on_progress", "hook", "test: record event types", [[
return function(ev) _G.straps_test_progress[#_G.straps_test_progress + 1] = ev.type end
]])
  _G.straps_test_calls = 0
  define("fn.provider", "fn", "test: one tool turn then text", [==[
return function(req, ctx)
  _G.straps_test_calls = _G.straps_test_calls + 1
  local n = _G.straps_test_calls
  ctx.await(function(resolve)
    vim.defer_fn(function()
      if n == 2 then ctx.emit({ type = "text_delta", text = "done" }) end
      resolve()
    end, 5)
  end)
  if n == 1 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "t1", name = "ping", input = vim.empty_dict() },
    } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } }
end
]==])

  local bufnr = new_session_with_prompt("ping then finish")
  loop.start(bufnr)
  wait_done(bufnr)

  local seq = table.concat(_G.straps_test_progress, ",")
  assert(seq:find("start,thinking,gate,tool,tool_done,thinking", 1, true),
    "unexpected progress sequence: " .. seq)
  assert(_G.straps_test_progress[#_G.straps_test_progress] == "done",
    "progress sequence does not end with done: " .. seq)
  local phase = vim.b[bufnr].straps_phase
  assert(phase == "" or phase == nil, "straps_phase not cleared: " .. tostring(phase))
end)

it("max_turns exhaustion is loud", function()
  allow_all()
  define("tool.ping", "tool", "ping", [[return function() return "pong" end]])
  local straps = require("straps") -- config works without setup(); loop reads it lazily
  local saved_max = straps.config.max_turns
  straps.config.max_turns = 3
  _G.straps_test_progress = {}
  define("hook.on_progress", "hook", "test: record full events", [[
return function(ev) _G.straps_test_progress[#_G.straps_test_progress + 1] = ev end
]])
  _G.straps_test_calls = 0
  define("fn.provider", "fn", "test: always requests ping", [==[
return function(req, ctx)
  _G.straps_test_calls = _G.straps_test_calls + 1
  local n = _G.straps_test_calls
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  return { stop_reason = "tool_use", content = {
    { type = "tool_use", id = "t" .. n, name = "ping", input = vim.empty_dict() },
  } }
end
]==])

  local bufnr = new_session_with_prompt("ping forever")
  loop.start(bufnr)
  wait_done(bufnr)
  straps.config.max_turns = saved_max

  assert(_G.straps_test_calls == 3,
    "provider called " .. _G.straps_test_calls .. " times, want exactly max_turns=3")
  local text = buf_text(bufnr)
  assert(text:find("stopped after 3 turns", 1, true), "missing loud exhaustion note")
  assert(text:find("config.max_turns", 1, true), "note does not name config.max_turns")
  assert_harness_note(bufnr, "stopped after 3 turns")

  local done_ev
  for _, ev in ipairs(_G.straps_test_progress) do
    if ev.type == "done" then done_ev = ev end
  end
  assert(done_ev, "no done progress event")
  assert(done_ev.reason == "max_turns",
    "done reason is " .. tostring(done_ev.reason) .. ", want max_turns")
end)

it("stall detector stops an all-errors loop before max_turns", function()
  allow_all()
  -- A tool that always errors; every turn calls it, so every turn is stalled.
  define("tool.boom", "tool", "always errors",
    [[return function() error("kaboom", 0) end]])
  local straps = require("straps")
  local saved_max, saved_stall = straps.config.max_turns, straps.config.stall_limit
  straps.config.max_turns = 50
  straps.config.stall_limit = 3
  _G.straps_test_calls = 0
  define("fn.provider", "fn", "test: always requests boom", [==[
return function(req, ctx)
  _G.straps_test_calls = _G.straps_test_calls + 1
  local n = _G.straps_test_calls
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  return { stop_reason = "tool_use", content = {
    { type = "tool_use", id = "b" .. n, name = "boom", input = { attempt = n } },
  } }
end
]==])

  local bufnr = new_session_with_prompt("keep failing")
  loop.start(bufnr)
  wait_done(bufnr)
  straps.config.max_turns, straps.config.stall_limit = saved_max, saved_stall

  assert(_G.straps_test_calls == 3,
    "provider called " .. _G.straps_test_calls .. " times, want stall_limit=3 (not max_turns=50)")
  local text = buf_text(bufnr)
  assert(text:find("no apparent progress", 1, true), "missing loud stall note")
  assert(text:find("config.stall_limit=3", 1, true), "note does not name config.stall_limit")
  assert(text:find("kaboom", 1, true), "note does not quote the last error")
  assert_harness_note(bufnr, "no apparent progress")
end)

it("stall detector catches an exact-repeat loop", function()
  allow_all()
  define("tool.ping", "tool", "ping", [[return function() return "pong" end]])
  local straps = require("straps")
  local saved_max, saved_stall = straps.config.max_turns, straps.config.stall_limit
  straps.config.max_turns = 50
  straps.config.stall_limit = 3
  _G.straps_test_calls = 0
  -- Identical (tool,input) every turn: succeeds, but repeats -> stalled.
  define("fn.provider", "fn", "test: same ping input forever", [==[
return function(req, ctx)
  _G.straps_test_calls = _G.straps_test_calls + 1
  local n = _G.straps_test_calls
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  return { stop_reason = "tool_use", content = {
    { type = "tool_use", id = "p" .. n, name = "ping", input = { q = "same" } },
  } }
end
]==])

  local bufnr = new_session_with_prompt("ping the same thing")
  loop.start(bufnr)
  wait_done(bufnr)
  straps.config.max_turns, straps.config.stall_limit = saved_max, saved_stall

  -- Turn 1 is novel (resets/keeps stall 0), turns 2/3/4 repeat -> stall hits 3.
  assert(_G.straps_test_calls == 4,
    "provider called " .. _G.straps_test_calls .. " times, want 4 (1 novel + 3 repeats)")
  local text = buf_text(bufnr)
  assert(text:find("no apparent progress", 1, true), "missing loud stall note")
  assert(text:find("repeated tool calls", 1, true), "repeat stall should note repetition, not an error")
end)

it("a repeat mixed with a new call is not a stall", function()
  allow_all()
  define("tool.ping", "tool", "ping", [[return function() return "pong" end]])
  local straps = require("straps")
  local saved_max, saved_stall = straps.config.max_turns, straps.config.stall_limit
  straps.config.max_turns = 50
  straps.config.stall_limit = 3
  _G.straps_test_calls = 0
  -- Every turn repeats the SAME ping (q="same") AND issues a fresh ping with a
  -- new input. Because each turn makes a never-seen call, it is productive, so
  -- the stall detector must NOT trip on the repeat alone. Ends at turn 6.
  define("fn.provider", "fn", "test: repeat + new every turn", [==[
return function(req, ctx)
  _G.straps_test_calls = _G.straps_test_calls + 1
  local n = _G.straps_test_calls
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  if n >= 6 then
    return { stop_reason = "end_turn", content = { { type = "text", text = "stop" } } }
  end
  return { stop_reason = "tool_use", content = {
    { type = "tool_use", id = "same" .. n, name = "ping", input = { q = "same" } },
    { type = "tool_use", id = "new" .. n, name = "ping", input = { q = "fresh-" .. n } },
  } }
end
]==])

  local bufnr = new_session_with_prompt("repeat plus new")
  loop.start(bufnr)
  wait_done(bufnr)
  straps.config.max_turns, straps.config.stall_limit = saved_max, saved_stall

  assert(_G.straps_test_calls == 6,
    "provider called " .. _G.straps_test_calls .. " times, want 6 (never stalled — each turn had a new call)")
  local text = buf_text(bufnr)
  assert(not text:find("no apparent progress", 1, true),
    "stall note appeared even though every turn made a new distinct call")
end)

it("a productive turn resets the stall counter", function()
  allow_all()
  define("tool.ping", "tool", "ping", [[return function() return "pong" end]])
  define("tool.boom", "tool", "always errors", [[return function() error("boom", 0) end]])
  local straps = require("straps")
  local saved_max, saved_stall = straps.config.max_turns, straps.config.stall_limit
  straps.config.max_turns = 50
  straps.config.stall_limit = 3
  _G.straps_test_calls = 0
  -- Pattern: err, err, ok, err, err, ok, ... never 3 errors in a row, so the
  -- stall detector never trips; only max_turns/end_turn can stop it. End at 8.
  define("fn.provider", "fn", "test: never 3 stalls in a row", [==[
return function(req, ctx)
  _G.straps_test_calls = _G.straps_test_calls + 1
  local n = _G.straps_test_calls
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  if n >= 8 then
    return { stop_reason = "end_turn", content = { { type = "text", text = "stop" } } }
  end
  local name = (n % 3 == 0) and "ping" or "boom" -- ok on every 3rd turn
  return { stop_reason = "tool_use", content = {
    { type = "tool_use", id = "x" .. n, name = name, input = { attempt = n } },
  } }
end
]==])

  local bufnr = new_session_with_prompt("mixed progress")
  loop.start(bufnr)
  wait_done(bufnr)
  straps.config.max_turns, straps.config.stall_limit = saved_max, saved_stall

  assert(_G.straps_test_calls == 8,
    "provider called " .. _G.straps_test_calls .. " times, want 8 (stall reset, ran to end_turn)")
  local text = buf_text(bufnr)
  assert(not text:find("no apparent progress", 1, true),
    "stall note appeared even though errors never ran 3 in a row")
end)

it("fn.log writes structured events", function()
  allow_all()
  define("tool.ping", "tool", "ping", [[return function() return "pong" end]])
  local straps = require("straps")
  local logfile = vim.fn.tempname()
  straps.config.log_file = logfile
  _G.straps_test_calls = 0
  define("fn.provider", "fn", "test: one ping turn then text", [==[
return function(req, ctx)
  _G.straps_test_calls = _G.straps_test_calls + 1
  local n = _G.straps_test_calls
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  if n == 1 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "t1", name = "ping", input = vim.empty_dict() },
    } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } }
end
]==])

  local bufnr = new_session_with_prompt("ping then finish")
  loop.start(bufnr)
  wait_done(bufnr)
  straps.config.log_file = nil

  local lines = vim.fn.readfile(logfile)
  assert(#lines > 0, "log file is empty")
  local seen, run_end = {}, nil
  for _, line in ipairs(lines) do
    local ev = vim.json.decode(line) -- every line must be valid JSON
    assert(type(ev) == "table" and type(ev.ev) == "string", "malformed log line: " .. line)
    assert(ev.ts, "log line missing ts: " .. line)
    assert(ev.buf == bufnr, "log line missing/wrong buf: " .. line)
    seen[ev.ev] = true
    if ev.ev == "run_end" then run_end = ev end
  end
  -- The scripted stub replaces fn.provider, so no request/response events —
  -- only the loop-side events are expected here.
  for _, k in ipairs({ "run_start", "turn", "tool", "run_end" }) do
    assert(seen[k], "missing " .. k .. " event in log")
  end
  assert(run_end.reason == "ok", "run_end reason is " .. tostring(run_end.reason))
  assert(type(run_end.turns) == "number" and run_end.turns >= 2,
    "run_end turns is " .. tostring(run_end.turns) .. ", want >= 2")
end)

it("thinking event carries max", function()
  allow_all()
  local straps = require("straps")
  local saved_max = straps.config.max_turns
  straps.config.max_turns = 7
  _G.straps_test_progress = {}
  define("hook.on_progress", "hook", "test: record full events", [[
return function(ev) _G.straps_test_progress[#_G.straps_test_progress + 1] = ev end
]])
  define("fn.provider", "fn", "test: immediate end_turn", [==[
return function(req, ctx)
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  return { stop_reason = "end_turn", content = { { type = "text", text = "hi" } } }
end
]==])

  local bufnr = new_session_with_prompt("hello")
  loop.start(bufnr)
  wait_done(bufnr)
  straps.config.max_turns = saved_max

  local found = false
  for _, ev in ipairs(_G.straps_test_progress) do
    if ev.type == "thinking" then
      found = true
      assert(ev.turn == 1, "thinking turn is " .. tostring(ev.turn) .. ", want 1")
      assert(ev.max == 7, "thinking max is " .. tostring(ev.max) .. ", want config.max_turns=7")
    end
  end
  assert(found, "no thinking progress event recorded")
end)

it("provider usage is accumulated onto vim.b.straps_usage", function()
  allow_all()
  define("fn.provider", "fn", "test: provider that reports token usage", [==[
return function(req, ctx)
  ctx.await(function(resolve)
    vim.defer_fn(function()
      ctx.emit({ type = "text_delta", text = "hi" })
      resolve()
    end, 5)
  end)
  return {
    stop_reason = "end_turn",
    content = { { type = "text", text = "hi" } },
    usage = {
      input_tokens = 12000,
      output_tokens = 200,
      cache_read_input_tokens = 8000,
      cache_creation_input_tokens = 1000,
    },
  }
end
]==])

  local bufnr = new_session_with_prompt("go")
  loop.start(bufnr)
  wait_done(bufnr)

  local u = vim.b[bufnr].straps_usage
  assert(type(u) == "table", "straps_usage not set on the session buffer")
  assert(u.input == 12000, "input wrong: " .. tostring(u.input))
  assert(u.cache_read == 8000, "cache_read wrong: " .. tostring(u.cache_read))
  -- input_billed = input + cache_read + cache_creation = 21000
  assert(u.input_billed == 21000, "input_billed wrong: " .. tostring(u.input_billed))
  assert(u.requests == 1, "requests wrong: " .. tostring(u.requests))
  assert(u.output_total == 200, "output_total wrong: " .. tostring(u.output_total))
end)

it("a blank turn after a tool call is nudged, then ends loudly if still blank", function()
  allow_all()
  define("tool.ping", "tool", "ping", [[return function() return "pong" end]])
  local straps = require("straps")
  local saved = straps.config.blank_nudge_limit
  straps.config.blank_nudge_limit = 1
  _G.straps_test_progress = {}
  define("hook.on_progress", "hook", "test: record events", [[
return function(ev) _G.straps_test_progress[#_G.straps_test_progress + 1] = ev end
]])
  -- Turn 1: run a tool. Turn 2 and beyond: end_turn with NO visible text —
  -- the "runs a command then returns silence" symptom. With blank_nudge_limit=1
  -- turn 2 nudges (transcript gains a user block), turn 3 stays blank -> loud
  -- "blank" ending. So the provider is called exactly 3 times.
  _G.straps_test_calls = 0
  define("fn.provider", "fn", "test: tool then silent end_turns", [==[
return function(req, ctx)
  _G.straps_test_calls = _G.straps_test_calls + 1
  local n = _G.straps_test_calls
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  if n == 1 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "p1", name = "ping", input = vim.empty_dict() },
    } }
  end
  -- blank: end_turn, empty content (no text block at all)
  return { stop_reason = "end_turn", content = {} }
end
]==])

  local bufnr = new_session_with_prompt("do a thing")
  loop.start(bufnr)
  wait_done(bufnr)
  straps.config.blank_nudge_limit = saved

  assert(_G.straps_test_calls == 3,
    "provider called " .. _G.straps_test_calls .. " times, want 3 (tool, nudge, give up)")
  local text = buf_text(bufnr)
  assert(text:find("produced no text after the tool call", 1, true),
    "missing the nudge user block")
  assert(text:find("ending its turn silently", 1, true),
    "missing the loud blank ending note")
  assert_harness_note(bufnr, "ending its turn silently")

  local done_ev
  for _, ev in ipairs(_G.straps_test_progress) do
    if ev.type == "done" then done_ev = ev end
  end
  assert(done_ev and done_ev.reason == "blank",
    "done reason is " .. tostring(done_ev and done_ev.reason) .. ", want blank")
end)

it("a blank turn on max_tokens ends loudly with no nudge", function()
  allow_all()
  local straps = require("straps")
  _G.straps_test_progress = {}
  define("hook.on_progress", "hook", "test: record events", [[
return function(ev) _G.straps_test_progress[#_G.straps_test_progress + 1] = ev end
]])
  _G.straps_test_calls = 0
  define("fn.provider", "fn", "test: max_tokens with no text", [==[
return function(req, ctx)
  _G.straps_test_calls = _G.straps_test_calls + 1
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  return { stop_reason = "max_tokens", content = {} }
end
]==])

  local bufnr = new_session_with_prompt("go")
  loop.start(bufnr)
  wait_done(bufnr)

  assert(_G.straps_test_calls == 1,
    "provider called " .. _G.straps_test_calls .. " times, want 1 (no nudge on max_tokens)")
  local text = buf_text(bufnr)
  assert(text:find("hit max_tokens", 1, true), "missing the max_tokens blank note")
  assert_harness_note(bufnr, "hit max_tokens")

  local done_ev
  for _, ev in ipairs(_G.straps_test_progress) do
    if ev.type == "done" then done_ev = ev end
  end
  assert(done_ev and done_ev.reason == "blank",
    "done reason is " .. tostring(done_ev and done_ev.reason) .. ", want blank")
end)

it("a normal end_turn WITH text is still a clean ok (no false blank)", function()
  allow_all()
  _G.straps_test_progress = {}
  define("hook.on_progress", "hook", "test: record events", [[
return function(ev) _G.straps_test_progress[#_G.straps_test_progress + 1] = ev end
]])
  define("fn.provider", "fn", "test: end_turn with visible text", [==[
return function(req, ctx)
  ctx.await(function(resolve)
    vim.defer_fn(function() ctx.emit({ type = "text_delta", text = "here is the answer" }) resolve() end, 5)
  end)
  return { stop_reason = "end_turn", content = { { type = "text", text = "here is the answer" } } }
end
]==])

  local bufnr = new_session_with_prompt("answer me")
  loop.start(bufnr)
  wait_done(bufnr)

  local text = buf_text(bufnr)
  assert(not text:find("produced no text", 1, true), "false blank nudge on a turn that had text")
  local done_ev
  for _, ev in ipairs(_G.straps_test_progress) do
    if ev.type == "done" then done_ev = ev end
  end
  assert(done_ev and done_ev.reason == "ok",
    "done reason is " .. tostring(done_ev and done_ev.reason) .. ", want ok")
end)

it("oversized tool result truncates on a UTF-8 char boundary", function()
  allow_all()
  local straps = require("straps")
  local saved = straps.config.max_tool_result_bytes
  -- "é" is 2 bytes (0xC3 0xA9). Cap at an odd byte so the naive cut would land
  -- between the two bytes of a character; the guard must back up to a boundary.
  straps.config.max_tool_result_bytes = 101
  define("tool.big", "tool", "returns many multibyte chars",
    [[return function() return string.rep("é", 200) end]])
  define("fn.provider", "fn", "test: call big once then stop", [==[
return function(req, ctx)
  _G.straps_test_calls = (_G.straps_test_calls or 0) + 1
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  if _G.straps_test_calls == 1 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "b1", name = "big", input = {} } } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } }
end
]==])
  _G.straps_test_calls = 0
  local bufnr = new_session_with_prompt("big result")
  loop.start(bufnr)
  wait_done(bufnr)
  straps.config.max_tool_result_bytes = saved

  -- Find the tool_result content and assert it is valid UTF-8 (no split char).
  local parsed = state.parse(bufnr)
  local result
  for _, msg in ipairs(parsed.messages) do
    for _, part in ipairs(msg.content) do
      if part.type == "tool_result" then result = part.content end
    end
  end
  assert(result, "no tool_result found")
  assert(result:find("result truncated at 101 bytes", 1, true), "missing truncation note")
  local body = result:gsub("\n%[straps: result truncated.*$", "")
  assert(pcall(vim.str_utfindex, body), "truncated body is not valid UTF-8")
  -- The kept prefix must be whole 'é's: even byte count.
  assert(#body % 2 == 0, "cut landed mid-character (odd byte length): " .. #body)
end)

-- ------------------------------------------ continuing a stopped run
-- :StrapsContinue is "append a user block, loop.start the same buffer". The
-- buffer IS the run state, so a stopped run resumes with no restore step; what
-- these cases pin down is that the transcript loop.stop leaves behind is
-- actually sendable, and that the model sees the turns it already completed.
it("a stopped run continues from where it left off", function()
  allow_all()
  define("tool.slow", "tool", "test: a tool that takes a while", [[
return function(input, ctx)
  ctx.await(function(resolve) vim.defer_fn(resolve, 300) end)
  return "slow-done-" .. tostring(input.n)
end
]])
  -- Turns 1-2 call tool.slow, turn 3 answers. The counter is module-global, so
  -- the continued run advances the script instead of restarting it.
  _G.straps_test_calls = 0
  define("fn.provider", "fn", "test: two tool turns then an answer", [==[
return function(req, ctx)
  _G.straps_test_calls = _G.straps_test_calls + 1
  local n = _G.straps_test_calls
  _G.straps_test_messages = #req.messages
  -- Emit before resolve, like the real provider's stdout callbacks, so the
  -- delta lands in the assistant block instead of after the run's tail.
  ctx.await(function(resolve)
    vim.defer_fn(function()
      if n > 2 then ctx.emit({ type = "text_delta", text = "continued-answer" }) end
      resolve()
    end, 5)
  end)
  if n <= 2 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "s" .. n, name = "slow", input = { n = n } } } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "continued-answer" } } }
end
]==])

  local bufnr = new_session_with_prompt("do the multi-turn thing")
  loop.start(bufnr)
  -- Stop while turn 1's tool.slow is still in flight.
  assert(vim.wait(2000, function() return buf_text(bufnr):find("straps:tool_use", 1, true) ~= nil end, 10),
    "first tool_use never appeared")
  loop.stop(bufnr)
  wait_done(bufnr)
  local stopped = buf_text(bufnr)
  assert(stopped:find("[straps] run cancelled", 1, true), "missing cancellation note")
  assert(not stopped:find("continued-answer", 1, true), "run should have stopped before the answer")
  local turns_at_stop = _G.straps_test_calls

  local tail = state.parse(bufnr).messages
  assert.are.equal("user", tail[#tail].role)

  local from = vim.api.nvim_buf_line_count(bufnr)
  state.append(bufnr, "user", nil, "[straps] Continue where you left off.")
  _G.straps_test_messages = nil -- so the assertion below reads THIS run's value
  loop.start(bufnr)
  wait_done(bufnr)

  local text = table.concat(vim.api.nvim_buf_get_lines(bufnr, from, -1, false), "\n")
  assert(text:find("continued-answer", 1, true), "continued run did not reach the answer")
  assert(not text:find("run error", 1, true), "continued run hit an error: " .. text:sub(-400))
  assert(_G.straps_test_calls > turns_at_stop,
    "the continued run restarted the script instead of advancing it")
  -- The continued run replayed the pre-stop history, not just the new block.
  assert(type(_G.straps_test_messages) == "number", "the continued run made no provider call")
  assert(_G.straps_test_messages > 2,
    "continued run sent only " .. tostring(_G.straps_test_messages) .. " messages — history was lost")
end)

it("an interrupted transcript (tool_use, no result) is healed and continues", function()
  allow_all()
  -- Exactly the on-disk shape when Neovim dies mid-tool: persist() runs at
  -- block boundaries, so the tool_use is written and its result never is.
  local bufnr = state.new_session()
  state.append(bufnr, "user", nil, "run something slow")
  state.append(bufnr, "tool_use", { id = "k1", name = "slow" }, '{"n":1}')

  local before = state.parse(bufnr).messages
  assert(before[#before].role == "assistant", "precondition: interrupted tail is assistant-role")

  local healed = state.heal_interrupted(bufnr)
  assert(healed == 1, "expected 1 healed tool call, got " .. tostring(healed))
  local uses, results = 0, 0
  for _, m in ipairs(state.parse(bufnr).messages) do
    for _, part in ipairs(m.content) do
      if part.type == "tool_use" then uses = uses + 1 end
      if part.type == "tool_result" then results = results + 1 end
    end
  end
  assert(uses == 1 and results == 1, "heal left unpaired blocks: " .. uses .. "/" .. results)
  assert(buf_text(bufnr):find("run interrupted before this tool finished", 1, true),
    "healed result should say why it is an error")
  -- is_error is what tells the model the call did not complete: without it the
  -- model reads "run interrupted..." as the tool's successful output.
  local healed_error
  for _, m in ipairs(state.parse(bufnr).messages) do
    for _, part in ipairs(m.content) do
      if part.type == "tool_result" then healed_error = part.is_error end
    end
  end
  assert(healed_error == true, "healed result must be flagged is_error, got " .. tostring(healed_error))
  -- The tail is typeable again (heal restores the trailing user block).
  assert(last_marker(bufnr):find("straps:user", 1, true), "heal did not restore a trailing user block")
  assert(state.heal_interrupted(bufnr) == 0, "heal must be idempotent")

  -- And the healed transcript actually sends.
  define("fn.provider", "fn", "test: answer, rejecting unpaired tool_use like the API", [==[
return function(req, ctx)
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  for i, m in ipairs(req.messages) do
    if m.role == "assistant" then
      for _, p in ipairs(m.content) do
        if p.type == "tool_use" then
          local nxt, paired = req.messages[i + 1], false
          if nxt and nxt.role == "user" then
            for _, q in ipairs(nxt.content) do
              if q.type == "tool_result" and q.tool_use_id == p.id then paired = true end
            end
          end
          if not paired then error("simulated API 400: unpaired tool_use " .. tostring(p.id)) end
        end
      end
    end
  end
  ctx.emit({ type = "text_delta", text = "healed-answer" })
  return { stop_reason = "end_turn", content = { { type = "text", text = "healed-answer" } } }
end
]==])
  state.append(bufnr, "user", nil, "[straps] Continue where you left off.")
  loop.start(bufnr)
  wait_done(bufnr)
  local text = buf_text(bufnr)
  assert(text:find("healed-answer", 1, true), "healed transcript did not send cleanly: " .. text:sub(-400))
  assert(not text:find("run error", 1, true), "healed transcript still errored: " .. text:sub(-400))
end)

it("heal pairs only the unfinished calls of an interrupted batch", function()
  -- A parallel batch interrupted partway: the first call's result persisted, the
  -- second never did, and the tail is tool blocks only (no trailing user block
  -- to end the scan early) — so this is what actually exercises the per-id
  -- pairing bookkeeping rather than the trailing-block guard.
  local bufnr = state.new_session()
  state.append(bufnr, "user", nil, "read two files")
  state.append(bufnr, "tool_use", { id = "p1", name = "read_file" }, '{"path":"a"}')
  state.append(bufnr, "tool_use", { id = "p2", name = "read_file" }, '{"path":"b"}')
  state.append(bufnr, "tool_result", { id = "p1", is_error = false }, "contents of a")

  local function results_by_id(b)
    local per_id = {}
    for _, m in ipairs(state.parse(b).messages) do
      for _, part in ipairs(m.content) do
        if part.type == "tool_result" then
          per_id[part.tool_use_id] = (per_id[part.tool_use_id] or 0) + 1
        end
      end
    end
    return per_id
  end

  assert(state.heal_interrupted(bufnr) == 1, "expected exactly the unpaired call to be healed")
  local per_id = results_by_id(bufnr)
  assert(per_id.p1 == 1, "already-finished call got " .. tostring(per_id.p1) .. " results")
  assert(per_id.p2 == 1, "interrupted call got " .. tostring(per_id.p2) .. " results")
  assert(state.heal_interrupted(bufnr) == 0, "heal must be idempotent on a healed batch")
  per_id = results_by_id(bufnr)
  assert(per_id.p1 == 1 and per_id.p2 == 1, "second heal duplicated results")

  -- Same batch with the results in the other order: the orphan comes FIRST and
  -- an already-answered call follows it. Heal is per-id, not positional, so it
  -- must still add exactly one result and never duplicate the existing one.
  local rev = state.new_session()
  state.append(rev, "user", nil, "read two files")
  state.append(rev, "tool_use", { id = "r1", name = "read_file" }, '{"path":"a"}')
  state.append(rev, "tool_use", { id = "r2", name = "read_file" }, '{"path":"b"}')
  state.append(rev, "tool_result", { id = "r2", is_error = false }, "contents of b")
  assert(state.heal_interrupted(rev) == 1, "expected one healed call in the reversed batch")
  local rev_ids = results_by_id(rev)
  assert(rev_ids.r1 == 1, "orphan-first: r1 got " .. tostring(rev_ids.r1) .. " results")
  assert(rev_ids.r2 == 1, "orphan-first: answered r2 got " .. tostring(rev_ids.r2) .. " results")

  -- A batch interrupted before ANY result landed: the return value is the count
  -- resume_session reports to the user, so it must track the work done, not just
  -- be nonzero. Also pins the trailing-user restore for the batch shape.
  local both = state.new_session()
  state.append(both, "user", nil, "read two files")
  state.append(both, "tool_use", { id = "b1", name = "read_file" }, '{"path":"a"}')
  state.append(both, "tool_use", { id = "b2", name = "read_file" }, '{"path":"b"}')
  assert(state.heal_interrupted(both) == 2, "both unfinished calls should be healed")
  local both_ids = results_by_id(both)
  assert(both_ids.b1 == 1 and both_ids.b2 == 1,
    "each orphan needs exactly one result: b1=" .. tostring(both_ids.b1)
      .. " b2=" .. tostring(both_ids.b2))
  assert(last_marker(both):find("straps:user", 1, true),
    "heal did not restore a trailing user block for the batch shape")
end)

it("heal refuses to touch a session with a live run", function()
  -- A tool in flight is indistinguishable, on disk, from an interrupted one:
  -- the tool_use is written, the result is not. Resuming can reach a LIVE
  -- buffer (open_session_file reuses the loaded buffer for a path, and while a
  -- subagent runs the newest saved session is that running child — what bare
  -- :StrapsResume picks), so healing must decline, or the model is told a tool
  -- failed while it is still working AND the real result lands too.
  allow_all()
  define("tool.slow", "tool", "test: still running when we try to heal", [[
return function(input, ctx)
  ctx.await(function(resolve) vim.defer_fn(resolve, 600) end)
  return "the-real-result"
end
]])
  _G.straps_test_calls = 0
  define("fn.provider", "fn", "test: one slow tool then an answer", [==[
return function(req, ctx)
  _G.straps_test_calls = _G.straps_test_calls + 1
  local n = _G.straps_test_calls
  ctx.await(function(resolve)
    vim.defer_fn(function()
      if n > 1 then ctx.emit({ type = "text_delta", text = "live-run-done" }) end
      resolve()
    end, 5)
  end)
  if n == 1 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "L1", name = "slow", input = vim.empty_dict() } } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "live-run-done" } } }
end
]==])

  local bufnr = new_session_with_prompt("run something slow")
  loop.start(bufnr)
  assert(vim.wait(2000, function() return buf_text(bufnr):find("straps:tool_use", 1, true) ~= nil end, 10),
    "tool_use marker never appeared")
  assert(loop.running(bufnr), "precondition: the run must still be active")
  assert(state.heal_interrupted(bufnr) == 0, "heal must decline while a run is active")

  wait_done(bufnr)
  local per_id = {}
  for _, m in ipairs(state.parse(bufnr).messages) do
    for _, part in ipairs(m.content) do
      if part.type == "tool_result" then
        per_id[part.tool_use_id] = (per_id[part.tool_use_id] or 0) + 1
      end
    end
  end
  assert(per_id.L1 == 1, "the in-flight call ended up with " .. tostring(per_id.L1) .. " results")
  local text = buf_text(bufnr)
  assert(text:find("the-real-result", 1, true), "the real tool result is missing")
  assert(not text:find("run interrupted before this tool finished", 1, true),
    "heal falsely reported an in-flight tool as interrupted")
end)

it("heal leaves a hand-mangled transcript alone", function()
  -- An orphan tool_use with conversation AFTER it is not an interrupt: a result
  -- appended at the end would not pair it (the result must be in the user
  -- message right after its tool_use), so heal must not touch it — the loud
  -- failure in run_scope.lua is the correct behavior and must stay reachable.
  local bufnr = state.new_session()
  state.append(bufnr, "user", nil, "run a tool")
  state.append(bufnr, "tool_use", { id = "m1", name = "ping" }, "{}")
  state.append(bufnr, "user", nil, "and now continue")   -- user deleted the result
  local before = buf_text(bufnr)
  assert(state.heal_interrupted(bufnr) == 0, "mid-transcript orphan must not be healed")
  assert(buf_text(bufnr) == before, "heal modified a hand-mangled transcript")
end)

it("heal is a no-op on a well-formed transcript", function()
  local bufnr = state.new_session()
  state.append(bufnr, "user", nil, "hi")
  state.append(bufnr, "tool_use", { id = "w1", name = "ping" }, "{}")
  state.append(bufnr, "tool_result", { id = "w1", is_error = false }, "pong")
  state.append(bufnr, "assistant", nil, "done")
  state.ensure_trailing_user(bufnr)
  local before = buf_text(bufnr)
  assert(state.heal_interrupted(bufnr) == 0, "well-formed transcript should need no healing")
  assert(buf_text(bufnr) == before, "heal modified a well-formed transcript")
end)

describe("writing a response to the transcript", function()
  local confirm_hook = registry.get("hook.confirm")
  local syl = require("straps.since_you_left")
  local syl_ns = vim.api.nvim_create_namespace("straps.since_you_left")
  local item_ns = vim.api.nvim_create_namespace("straps.stream_item")
  after_each(function()
    _G.plan_handler, _G.plan_calls = nil, nil
    pcall(registry.remove, "tool.plan_noop")
    registry.define({ name = "hook.confirm", kind = "hook", source = confirm_hook.source, doc = confirm_hook.doc })
  end)
  local function run_with(handler, prepare)
    _G.plan_handler, _G.plan_calls = handler, 0
    define("fn.provider", "fn", "plan stub", [[return function(req, ctx)
      _G.plan_calls = _G.plan_calls + 1
      return _G.plan_handler(req, ctx, _G.plan_calls)
    end]])
    define("tool.plan_noop", "tool", "noop", [[return function() return "ok" end]])
    local bufnr = new_session_with_prompt("Zq-question")
    if prepare then prepare(bufnr) end
    loop.start(bufnr)
    wait_done(bufnr)
    return bufnr
  end
  local function drafted(bufnr) state.open_draft(bufnr) end
  local function child(bufnr) vim.b[bufnr].straps_parent = state.new_session() end
  local function shown(bufnr)
    vim.api.nvim_set_current_buf(bufnr)
    state.open_draft(bufnr)
  end
  local function tail(bufnr)
    local all = buf_text(bufnr)
    return all:sub((assert(all:find("Zq-question", 1, true))))
  end
  local function turn_lines(bufnr)
    local lines = state.transcript_lines(bufnr)
    local last = #lines
    if lines[last] == "%%[straps:user]%%" and lines[last - 1] == "" then last = last - 2 end
    return vim.list_slice(lines, vim.fn.index(lines, "Zq-question") + 3, last)
  end
  local function row_of(bufnr, line)
    return vim.fn.index(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), line)
  end
  local function delta(ctx, text, output_index, extra)
    ctx.emit(vim.tbl_extend("force", { type = "text_delta", output_index = output_index or 0, content_index = 0, text = text }, extra
      or {}))
  end
  local function flush(ctx) ctx.await(function(resolve) vim.schedule(resolve) end) end
  local function await_text(ctx, text)
    local deadline = vim.uv.hrtime() + 1000000000
    while not table.concat(turn_lines(ctx.bufnr), "\n"):find(text, 1, true) do
      if vim.uv.hrtime() > deadline then error("missing streamed text: " .. text) end
      ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
    end
  end
  local function marker_before_tool(bufnr)
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local q
    for i, l in ipairs(lines) do if l:find("Zq-question", 1, true) then q = i end end
    for i = q, #lines do
      if lines[i]:find("%%[straps:tool_use]", 1, true) == 1 then
        for j = i - 1, q, -1 do
          if lines[j]:find("%%[straps:", 1, true) == 1 then return lines[j] end
        end
        return nil
      end
    end
  end
  local tool = { type = "tool_use", id = "pn1", name = "plan_noop", input = vim.empty_dict() }
  local tool_marker = "%%[straps:tool_use]%% " .. vim.json.encode({ id = "pn1", name = "plan_noop" })
  local function text_block(text, phase) return { type = "text", text = text, phase = phase } end
  local function finished(content, stop_reason) return { complete = true, stop_reason = stop_reason or "end_turn", content = content } end
  local function finish_text() return finished({ text_block("Zq-end") }) end

  it("writes nothing for the turn before the provider emits", function()
    local before, seen
    local bufnr = run_with(function(_, ctx)
      seen = vim.api.nvim_buf_get_lines(ctx.bufnr, 0, -1, false)
      return finish_text()
    end, function(b) before = vim.api.nvim_buf_get_lines(b, 0, -1, false) end)
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
    assert.are.same(before, seen)
  end)

  it("opens an item at its first non-space text and writes the held whitespace with it", function()
    local held, opened
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "\n")
      delta(ctx, " \n")
      flush(ctx)
      held = turn_lines(ctx.bufnr)
      delta(ctx, "Zq-real")
      await_text(ctx, "Zq-real")
      opened = turn_lines(ctx.bufnr)
      return finished({ text_block("\n \nZq-real") })
    end)
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
    assert.are.same({}, held)
    assert.are.same({ "%%[straps:assistant_message]%%", "", " ", "Zq-real" }, opened)
    assert.are.same(opened, turn_lines(bufnr))
  end)

  it("writes no block for a whitespace-only item and matches the next item to the first visible text block", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "\n\n", 0)
      delta(ctx, "Zq-real", 1)
      flush(ctx)
      return finished({ text_block("Zq-real more") })
    end)
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-real more" }, turn_lines(bufnr))
  end)

  it("writes two streamed items as two blocks in order and adds nothing when the content equals them", function()
    local streamed
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-item-one", 0, { phase = "commentary" })
      delta(ctx, "Zq-item-two", 1, { phase = "final_answer" })
      await_text(ctx, "Zq-item-two")
      streamed = turn_lines(ctx.bufnr)
      return finished({ text_block("Zq-item-one", "commentary"), text_block("Zq-item-two", "final_answer") })
    end)
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
    assert.are.same({ "%%[straps:assistant_commentary]%%", "Zq-item-one", "", "%%[straps:assistant_final_answer]%%", "Zq-item-two" },
      streamed)
    assert.are.same(streamed, turn_lines(bufnr))
    assert.are.same({}, vim.api.nvim_buf_get_extmarks(bufnr, item_ns, 0, -1, {}))
  end)

  it("writes the parts of one output item to one block in arrival order", function()
    local bufnr = run_with(function(_, ctx)
      ctx.emit({ type = "text_delta", output_index = 0, content_index = 0, text = "Zq-zero. " })
      ctx.emit({ type = "text_delta", output_index = 0, content_index = 1, text = "Zq-one." })
      flush(ctx)
      return finished({ text_block("Zq-zero. Zq-one.") })
    end)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-zero. Zq-one." }, turn_lines(bufnr))
  end)

  it("appends a block whose output_index was not streamed after a later item that was streamed", function()
    allow_all()
    local bufnr = run_with(function(_, ctx, n)
      if n > 1 then return finish_text() end
      delta(ctx, "Zq-beta", 2)
      flush(ctx)
      return finished({ { type = "text", text = "Zq-alpha", output_index = 1 }, { type = "text", text = "Zq-beta", output_index = 2 },
        tool }, "tool_use")
    end)
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-beta", "", "%%[straps:assistant_message]%%", "Zq-alpha", "", tool_marker,
      "{}" },
      vim.list_slice(turn_lines(bufnr), 1, 8))
    local _, betas = buf_text(bufnr):gsub("Zq%-beta", "")
    assert.are.equal(1, betas)
  end)

  it("matches items streamed out of index order to the blocks with their output_index", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-beta", 2)
      delta(ctx, "Zq-al", 0)
      flush(ctx)
      return finished({ { type = "text", text = "Zq-alpha", output_index = 0 }, { type = "text", text = "Zq-beta", output_index = 2 } })
    end)
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-beta", "", "%%[straps:assistant_message]%%", "Zq-alpha" }, turn_lines(bufnr))
  end)

  it("matches a block without output_index to the first streamed item that no indexed block names", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-one", 5)
      delta(ctx, "Zq-tw", 7)
      flush(ctx)
      return finished({ text_block("Zq-two"), { type = "text", text = "Zq-one", output_index = 5 } })
    end)
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-one", "", "%%[straps:assistant_message]%%", "Zq-two" }, turn_lines(bufnr))
  end)

  it("appends the second of two blocks that name one output_index", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-one", 0)
      flush(ctx)
      return finished({ { type = "text", text = "Zq-one", output_index = 0 }, { type = "text", text = "Zq-again", output_index = 0 } })
    end)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-one", "", "%%[straps:assistant_message]%%", "Zq-again" }, turn_lines(bufnr))
  end)

  it("appends the content tail when the stream stopped short", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-line1\nZq-li")
      flush(ctx)
      return finished({ text_block("Zq-line1\nZq-line2\nZq-line3") })
    end)
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-line1", "Zq-line2", "Zq-line3" }, turn_lines(bufnr))
  end)

  it("leaves streamed text that differs from the content and writes the content nowhere", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-streamed")
      flush(ctx)
      return finished({ text_block("Zq-other") })
    end)
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-streamed" }, turn_lines(bufnr))
  end)

  it("writes a delta for an earlier item at the end of that item's block after a later item opened", function()
    local streamed
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-one", 0)
      delta(ctx, "Zq-two", 1)
      delta(ctx, " Zq-late\nZq-later", 0)
      await_text(ctx, "Zq-later")
      streamed = turn_lines(ctx.bufnr)
      return finished({ text_block("Zq-one Zq-late\nZq-later"), text_block("Zq-two") })
    end)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-one Zq-late", "Zq-later", "", "%%[straps:assistant_message]%%", "Zq-two" },
      streamed)
    assert.are.same(streamed, turn_lines(bufnr))
  end)

  it("writes the content tail of an earlier item at the end of that item's block", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-one\n", 0)
      delta(ctx, "Zq-two", 1)
      flush(ctx)
      return finished({ text_block("Zq-one\nZq-more\nZq-most"), text_block("Zq-two") })
    end)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-one", "Zq-more", "Zq-most", "", "%%[straps:assistant_message]%%", "Zq-two" },
      turn_lines(bufnr))
  end)

  it("keeps a cursor and a since-you-left divider on a later block on their lines when an earlier block gets its tail", function()
    syl.setup(true)
    finally(function()
      vim.cmd("only")
      syl.setup(false)
    end)
    local reader, before
    local function lines_at(bufnr)
      local divider = vim.api.nvim_buf_get_extmarks(bufnr, syl_ns, 0, -1, {})
      local cursor = vim.api.nvim_win_get_cursor(reader)
      local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      return { dividers = #divider, divider = divider[1] and lines[divider[1][2] + 1], above = divider[1] and lines[divider[1][2]],
        cursor = lines[cursor[1]], col = cursor[2], row = cursor[1] }
    end
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-one", 0)
      await_text(ctx, "Zq-one")
      vim.api.nvim_win_set_cursor(0, { row_of(ctx.bufnr, "Zq-one"), 0 })
      syl.reset_reading()
      vim.api.nvim_win_set_cursor(0, { state.draft_row(ctx.bufnr) + 2, 0 })
      vim.cmd("doautocmd CursorMoved")
      delta(ctx, "Zq-two", 1, { phase = "final_answer" })
      await_text(ctx, "Zq-two")
      vim.api.nvim_win_set_cursor(reader, { row_of(ctx.bufnr, "Zq-two") + 1, 3 })
      before = lines_at(ctx.bufnr)
      return finished({ text_block("Zq-one\nZq-more\nZq-most"), text_block("Zq-two", "final_answer") })
    end, function(b)
      shown(b)
      vim.cmd("split")
      reader = vim.api.nvim_get_current_win()
      vim.cmd("wincmd p")
      vim.api.nvim_win_set_cursor(0, { state.draft_row(b) + 2, 0 })
    end)
    local after = lines_at(bufnr)
    assert.are.same({ dividers = 1, divider = "Zq-two", above = "%%[straps:assistant_final_answer]%%", cursor = "Zq-two", col = 3,
      row = before.row }, before)
    assert.are.equal(before.row + 2, after.row)
    after.row = before.row
    assert.are.same(before, after)
  end)

  it("corrects the markers of two streamed items after a line is inserted above the turn", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-one", 0, { phase = "commentary" })
      delta(ctx, "Zq-two", 1, { phase = "commentary" })
      await_text(ctx, "Zq-two")
      local row = row_of(ctx.bufnr, "Zq-question")
      vim.api.nvim_buf_set_lines(ctx.bufnr, row, row, false, { "Zq-inserted" })
      return finished({ text_block("Zq-one", "final_answer"), text_block("Zq-two", "final_answer") })
    end)
    assert.are.same({ "%%[straps:assistant_final_answer]%%", "Zq-one", "", "%%[straps:assistant_final_answer]%%", "Zq-two" },
      turn_lines(bufnr))
  end)

  it("opens a new assistant block for later deltas when the item's marker line was replaced during a stream", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-first")
      await_text(ctx, "Zq-first")
      local row = row_of(ctx.bufnr, "Zq-first") - 1
      vim.api.nvim_buf_set_text(ctx.bufnr, row, 0, row, #"%%[straps:assistant_message]%%", { "%%[straps:user]%%" })
      delta(ctx, " Zq-more")
      flush(ctx)
      return finished({ text_block("Zq-first Zq-more") })
    end)
    assert.are.same({ "%%[straps:user]%%", "Zq-first", "", "%%[straps:assistant_message]%%", " Zq-more" }, turn_lines(bufnr))
  end)

  for _, case in ipairs({
    { "no phase", nil, "commentary", "assistant_commentary" },
    { "a null phase", vim.NIL, vim.NIL, "assistant_null" },
    { "the wrong phase", "commentary", "final_answer", "assistant_final_answer" },
  }) do
    it("corrects in place the marker of an item streamed under " .. case[1], function()
      syl.setup(true)
      finally(function() syl.setup(false) end)
      local streamed, mark
      local bufnr = run_with(function(_, ctx)
        delta(ctx, "Zq-working", 0, { phase = case[2] })
        await_text(ctx, "Zq-working")
        streamed = state.transcript_lines(ctx.bufnr)
        mark = vim.api.nvim_buf_get_extmarks(ctx.bufnr, syl_ns, 0, -1, {})
        return finished({ text_block("Zq-working", case[3]) })
      end, function(b)
        shown(b)
        vim.api.nvim_win_set_cursor(0, { state.draft_row(b) + 2, 0 })
      end)
      assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
      local first = case[2] == "commentary" and "assistant_commentary" or "assistant_message"
      local row = vim.fn.index(streamed, "%%[straps:" .. first .. "]%%")
      assert.is_true(row >= 0)
      streamed[row + 1] = "%%[straps:" .. case[4] .. "]%%"
      assert.are.same(streamed, vim.list_slice(state.transcript_lines(bufnr), 1, #streamed))
      assert.are.equal(1, #mark)
      assert.are.equal(row + 1, mark[1][2])
      assert.are.same(mark, vim.api.nvim_buf_get_extmarks(bufnr, syl_ns, 0, -1, {}))
    end)
  end

  it("appends un-streamed text and tool_use blocks after the streamed text in content order", function()
    allow_all()
    local marks
    local bufnr = run_with(function(_, ctx, n)
      if n > 1 then
        marks = vim.api.nvim_buf_get_extmarks(ctx.bufnr, item_ns, 0, -1, {})
        return finish_text()
      end
      delta(ctx, "Zq-before")
      flush(ctx)
      return finished({ text_block("Zq-before"), tool, text_block("Zq-after") }, "tool_use")
    end)
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-before", "", tool_marker, "{}", "", "%%[straps:assistant_message]%%",
      "Zq-after" },
      vim.list_slice(turn_lines(bufnr), 1, 8))
    assert.are.same({}, marks)
  end)

  it("appends a tool_use that the content lists before streamed text after that text and writes no empty marker", function()
    allow_all()
    local streamed
    local bufnr = run_with(function(_, ctx, n)
      if n > 1 then return finish_text() end
      delta(ctx, "Zq-message", 1)
      await_text(ctx, "Zq-message")
      streamed = turn_lines(ctx.bufnr)
      return finished({ tool, text_block("Zq-message") }, "tool_use")
    end)
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-message" }, streamed)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-message", "", tool_marker, "{}" }, vim.list_slice(turn_lines(bufnr), 1, 5))
    assert.is_nil(("\n" .. tail(bufnr) .. "\n"):find("\n%%[straps:assistant]%%\n", 1, true))
  end)

  for _, case in ipairs({
    { "tool-only", function() return { tool } end },
    { "tool_use then text", function() return { tool, text_block("Zq-after") } end },
  }) do
    it("puts an empty assistant marker before the first tool_use: " .. case[1], function()
      local bufnr = run_with(function(_, _, n)
        if n > 1 then return finish_text() end
        return finished(case[2](), "tool_use")
      end)
      assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
      assert.are.equal("%%[straps:assistant]%%", marker_before_tool(bufnr))
    end)
  end

  it("writes no empty assistant marker when text comes first", function()
    local bufnr = run_with(function(_, _, n)
      if n > 1 then return finish_text() end
      return finished({ text_block("Zq-before"), tool }, "tool_use")
    end)
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
    assert.are.equal("%%[straps:assistant_message]%%", marker_before_tool(bufnr))
    assert.is_nil(("\n" .. tail(bufnr) .. "\n"):find("\n%%[straps:assistant]%%\n", 1, true))
  end)

  local function without_nudge(fn)
    local straps = require("straps")
    local saved = straps.config.blank_nudge_limit
    straps.config.blank_nudge_limit = 0
    finally(function() straps.config.blank_nudge_limit = saved end)
    return fn()
  end

  it("writes an empty assistant marker when the content holds no visible block", function()
    without_nudge(function()
      local bufnr = run_with(function() return finished({ text_block(" \n") }) end)
      assert.are.equal("blank", vim.b[bufnr].straps_run_reason)
      local markers = vim.iter(vim.split(tail(bufnr),
        "\n")):filter(function(line) return line:find("^%%%%%[straps:assistant") end):totable()
      assert.are.same({ "%%[straps:assistant]%%" }, markers, buf_text(bufnr))
    end)
  end)

  it("ends a response of declaration lines alone as blank", function()
    without_nudge(function()
      local decl = '[[straps-evidence]] {"claim":"x","quote":"y"}'
      local bufnr = run_with(function() return finished({ text_block(decl) }) end)
      assert.are.equal("blank", vim.b[bufnr].straps_run_reason)
    end)
  end)

  it("ends a response whose streamed text has no content block as ok", function()
    without_nudge(function()
      local bufnr = run_with(function(_, ctx)
        delta(ctx, "Zq-streamed")
        flush(ctx)
        return finished({})
      end)
      assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
      assert.are.same({ "%%[straps:assistant_message]%%", "Zq-streamed" }, turn_lines(bufnr))
    end)
  end)

  it("treats a response whose content is nil as a turn with no blocks", function()
    local bufnr = run_with(function() return { complete = true, stop_reason = "end_turn" } end)
    assert.are.equal("blank", vim.b[bufnr].straps_run_reason)
  end)

  it("keeps a window that follows the transcript end on the end as the turn grows", function()
    local bufnr = run_with(function(_, ctx)
      for i = 1, 3 do
        delta(ctx, "Zq-line" .. i .. "\n")
        await_text(ctx, "Zq-line" .. i .. "\n")
      end
      return finished({ text_block("Zq-line1\nZq-line2\nZq-line3\nZq-line4\nZq-line5\n") })
    end, function(b)
      shown(b)
      vim.api.nvim_win_set_cursor(0, { state.transcript_end(b), 0 })
    end)
    assert.are.equal(state.transcript_end(bufnr), vim.api.nvim_win_get_cursor(0)[1], buf_text(bufnr))
  end)

  local rows = {}
  for i = 1, 60 do rows[i] = "Zq-row" .. i end
  local long = table.concat(rows, "\n")

  for _, case in ipairs({
    { "the content equals the stream", function() return finished({ text_block(long) }) end },
    { "the content adds a tail", function() return finished({ text_block(long .. "\nZq-tail") }) end },
    { "the content differs", function() return finished({ text_block("Zq-short") }) end },
    { "the request fails", function() error("Zq-boom", 0) end },
    { "the content is malformed", function() return finished({ "bad" }) end },
    { "the provider reports a cancelled request", function() return { complete = false, stop_reason = "cancelled", content = {} } end },
  }) do
    it("leaves a cursor, a top line and a since-you-left divider inside streamed text where they were when " .. case[1], function()
      syl.setup(true)
      finally(function()
        vim.cmd("only")
        syl.setup(false)
      end)
      local reader, before
      local function views(bufnr)
        return {
          lines = vim.list_slice(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), 1, row_of(bufnr, "Zq-row60") + 1),
          cursor = vim.api.nvim_win_get_cursor(reader),
          top = vim.api.nvim_win_call(reader, vim.fn.winsaveview).topline,
          divider = vim.api.nvim_buf_get_extmarks(bufnr, syl_ns, 0, -1, {}),
        }
      end
      local bufnr = run_with(function(_, ctx)
        delta(ctx, long)
        await_text(ctx, "Zq-row60")
        vim.api.nvim_win_call(reader, function()
          vim.fn.winrestview({ topline = row_of(ctx.bufnr, "Zq-row40") + 1 })
          vim.api.nvim_win_set_cursor(reader, { row_of(ctx.bufnr, "Zq-row42") + 1, 3 })
        end)
        before = views(ctx.bufnr)
        return case[2]()
      end, function(b)
        shown(b)
        vim.cmd("split")
        reader = vim.api.nvim_get_current_win()
        vim.cmd("wincmd p")
        vim.api.nvim_win_set_cursor(0, { state.draft_row(b) + 2, 0 })
      end)
      assert.are.equal("Zq-row40", before.lines[before.top])
      assert.are.equal("Zq-row42", before.lines[before.cursor[1]])
      assert.are.equal(1, #before.divider)
      assert.are.equal("Zq-row1", before.lines[before.divider[1][2] + 1])
      assert.are.same(before, views(bufnr))
    end)
  end

  it("keeps a since-you-left divider set on an earlier turn of the run when a later turn streams", function()
    syl.setup(true)
    finally(function() syl.setup(false) end)
    allow_all()
    local bufnr = run_with(function(_, ctx, n)
      if n == 1 then return finished({ text_block("Zq-t1"), tool }, "tool_use") end
      delta(ctx, "Zq-t2")
      flush(ctx)
      return finished({ text_block("Zq-t2\nZq-t2b") })
    end, function(b)
      shown(b)
      vim.api.nvim_win_set_cursor(0, { state.draft_row(b) + 2, 0 })
    end)
    assert.are.equal(2, _G.plan_calls)
    local marks = vim.api.nvim_buf_get_extmarks(bufnr, syl_ns, 0, -1, {})
    assert.are.equal(1, #marks)
    assert.are.equal("Zq-t1", vim.api.nvim_buf_get_lines(bufnr, marks[1][2], marks[1][2] + 1, false)[1])
  end)

  it("sets no since-you-left divider when the reader follows the transcript end", function()
    syl.setup(true)
    finally(function() syl.setup(false) end)
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-p1\nZq-p2")
      flush(ctx)
      return finished({ text_block("Zq-p1\nZq-p2\nZq-p3") })
    end, function(b)
      vim.api.nvim_set_current_buf(b)
      vim.api.nvim_win_set_cursor(0, { state.transcript_end(b), 0 })
    end)
    assert.are.same({}, vim.api.nvim_buf_get_extmarks(bufnr, syl_ns, 0, -1, {}))
  end)

  local endings = {
    { "the request fails", function() error("Zq-boom", 0) end, "error", "Zq-partial\nstraps: run error: Zq-boom" },
    { "the content is malformed", function() return finished({ "bad" }) end, "error",
      "Zq-partial\nstraps: run error: fn.provider content must be a list of blocks" },
    { "the result is not a table", function() return "bad" end, "error", "Zq-partial\nstraps: run error: fn.provider must return a table" },
    { "the provider reports a cancelled request", function() return { complete = false, stop_reason = "cancelled", content = {} } end,
      "cancelled", "Zq-partial" },
    { "the run is stopped", function(ctx)
      vim.schedule(function() loop.stop(ctx.bufnr) end)
      ctx.await(function(resolve) vim.defer_fn(resolve, 50) end)
      return finished({ text_block("Zq-late") })
    end, "cancelled", "Zq-partial" },
  }
  for _, case in ipairs(endings) do
    it("keeps streamed text and answers a child with it when " .. case[1], function()
      local streamed
      local bufnr = run_with(function(_, ctx)
        delta(ctx, "Zq-partial")
        await_text(ctx, "Zq-partial")
        streamed = state.transcript_lines(ctx.bufnr)
        return case[2](ctx)
      end, child)
      assert.are.equal(case[3], vim.b[bufnr].straps_run_reason)
      assert.are.same({ "%%[straps:assistant_message]%%", "Zq-partial" }, vim.list_slice(streamed, #streamed - 1))
      assert.are.same(streamed, vim.list_slice(state.transcript_lines(bufnr), 1, #streamed))
      assert.are.equal(case[4], require("straps.call_report").answer(bufnr))
      assert.is_nil(buf_text(bufnr):find("Zq-late", 1, true))
      assert.are.same({}, vim.api.nvim_buf_get_extmarks(bufnr, item_ns, 0, -1, {}))
    end)
  end

  for _, case in ipairs({
    { "the run is stopped before any delta", false, function(ctx)
      vim.schedule(function() loop.stop(ctx.bufnr) end)
      ctx.await(function(resolve) vim.defer_fn(resolve, 50) end)
      return finished({ text_block("Zq-late") })
    end, "Zq-turn1-prose" },
    { "the run is stopped after a delta", true, function(ctx)
      vim.schedule(function() loop.stop(ctx.bufnr) end)
      ctx.await(function(resolve) vim.defer_fn(resolve, 50) end)
      return finished({ text_block("Zq-late") })
    end, "Zq-partial" },
    { "the provider reports a cancelled request before any delta", false,
      function() return { complete = false, stop_reason = "cancelled", content = {} } end, "Zq-turn1-prose" },
  }) do
    it("answers a child whose later request ends when " .. case[1] .. " with " .. case[4], function()
      allow_all()
      local bufnr = run_with(function(_, ctx, n)
        if n == 1 then return finished({ text_block("Zq-turn1-prose"), tool }, "tool_use") end
        if case[2] then
          delta(ctx, "Zq-partial")
          await_text(ctx, "Zq-partial")
        end
        return case[3](ctx)
      end, child)
      assert.are.equal("cancelled", vim.b[bufnr].straps_run_reason)
      assert.are.equal(2, _G.plan_calls)
      assert.are.equal(case[4], require("straps.call_report").answer(bufnr))
    end)
  end

  it("names the provider in the note of a request the provider cancelled", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-partial")
      flush(ctx)
      return { content = {}, stop_reason = "cancelled", complete = false }
    end)
    assert.are.equal("cancelled", vim.b[bufnr].straps_run_reason)
    assert.are.equal(1, _G.plan_calls)
    assert.is_truthy(buf_text(bufnr):find("[straps] run cancelled by the provider", 1, true))
    assert.is_falsy(buf_text(bufnr):find(":StrapsStop)", 1, true))
  end)

  it("drops a delta that is still queued when the run is stopped", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-written")
      await_text(ctx, "Zq-written")
      delta(ctx, " Zq-queued")
      loop.stop(ctx.bufnr)
      ctx.await(function(resolve) vim.defer_fn(resolve, 50) end)
      return finished({ text_block("Zq-written Zq-queued") })
    end)
    assert.are.equal("cancelled", vim.b[bufnr].straps_run_reason)
    assert.is_truthy(buf_text(bufnr):find("Zq-written\n", 1, true), buf_text(bufnr))
    assert.is_nil(buf_text(bufnr):find("Zq-queued", 1, true), buf_text(bufnr))
  end)

  for _, case in ipairs({ { "with bytes queued", "Zq-€ remaining" }, { "with an empty queue", "Zq-\226" } }) do
    it("discards a partial UTF-8 character on stop " .. case[1], function()
      local schedule, hrtime, frame = vim.schedule, vim.uv.hrtime
      finally(function() vim.schedule, vim.uv.hrtime = schedule, hrtime end)
      local bufnr = run_with(function(_, ctx)
        vim.uv.hrtime, vim.schedule = function() return 0 end, function(fn) frame = fn end
        delta(ctx, case[2])
        vim.schedule = schedule
        frame()
        vim.uv.hrtime = hrtime; loop.stop(ctx.bufnr)
        return finish_text()
      end, child)
      assert.are.equal("cancelled", vim.b[bufnr].straps_run_reason)
      assert.are.equal("Zq-", require("straps.call_report").answer(bufnr))
      assert.are.equal("Zq-", turn_lines(bufnr)[2])
    end)
  end

  it("ignores a scheduled frame from an earlier turn while the next turn has text queued", function()
    allow_all()
    local schedule, stale, before, after = vim.schedule
    finally(function() vim.schedule = schedule end)
    local bufnr = run_with(function(_, ctx, n)
      if n == 1 then
        vim.schedule = function(fn) stale = fn end
        delta(ctx, "Zq-old")
        vim.schedule = schedule
        return finished({ text_block("Zq-old"), tool }, "tool_use")
      end
      delta(ctx, "Zq-new")
      before = tail(ctx.bufnr)
      stale()
      after = tail(ctx.bufnr)
      await_text(ctx, "Zq-new")
      return finished({ text_block("Zq-new") })
    end)
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
    assert.are.equal(before, after)
    assert.are.equal("Zq-new", turn_lines(bufnr)[#turn_lines(bufnr)])
  end)

  it("reports a scheduled write failure when the provider returns", function()
    local append_text, resumed = state.append_text
    finally(function() state.append_text = append_text end)
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-a")
      await_text(ctx, "Zq-a")
      state.append_text = function() error("Zq-frame-failed", 0) end
      delta(ctx, "Zq-b")
      flush(ctx)
      state.append_text = append_text
      resumed = true
      return finish_text()
    end)
    assert.is_true(resumed)
    assert.are.equal("error", vim.b[bufnr].straps_run_reason)
    assert.is_truthy(tail(bufnr):find("straps: run error: Zq-frame-failed", 1, true))
  end)

  it("writes turn hook text before the provider starts and discards its incomplete character", function()
    define("hook.on_turn_start.emit", "hook", "emit before dispatch", [[return function(ctx)
      ctx.emit({ type = "text_delta", text = " Zq-hook\226" })
    end]])
    finally(function() registry.remove("hook.on_turn_start.emit") end)
    local before
    local bufnr = run_with(function(_, ctx)
      before = tail(ctx.bufnr)
      delta(ctx, "Zq-end")
      return finish_text()
    end)
    assert.are.equal("Zq-question Zq-hook", before)
    assert.is_nil(tail(bufnr):find("\226", 1, true))
    assert.is_truthy(tail(bufnr):find("%%[straps:assistant_message]%%\nZq-end", 1, true))
  end)

  it("clears item marks after a thinking hook emits and invalidates a continuation", function()
    local is_default, progress = registry.is_default, registry.get("hook.on_progress")
    local rollover = require("straps.rollover")
    local eligible = rollover.eligible
    finally(function()
      rollover.eligible = eligible
      registry.is_default = is_default
      define("hook.on_progress", "hook", progress.doc, progress.source)
    end)
    rollover.eligible = function() return false end
    registry.is_default = function(name) return name == "fn.provider" or is_default(name) end
    define("hook.on_progress", "hook", "edit before continuation", [[return function(ev, ctx)
      if ev.type == "thinking" and ev.turn == 2 then
        ctx.emit({ type = "text_delta", text = "Zq-hook" })
        require("straps.state").append_text(ctx.bufnr, " Zq-edit")
      end
    end]])
    local bufnr = run_with(function(_, ctx, n)
      if n > 1 then return finish_text() end
      local providers, config = require("straps.provider"), require("straps").config
      local p = providers.resolve_provider(ctx.bufnr, config)
      local response = finished({ text_block("Zq-progress", "commentary") })
      response.progress_only = true
      response.continue_route = { provider = p, model = providers.resolve_model(p, ctx.bufnr, config) }
      return response
    end)
    assert.are.equal(1, _G.plan_calls)
    assert.is_truthy(tail(bufnr):find("Zq-hook", 1, true), tail(bufnr))
    assert.are.same({}, vim.api.nvim_buf_get_extmarks(bufnr, item_ns, 0, -1, {}))
  end)

  local function run_edited(edit, prepare)
    return run_with(function(_, ctx)
      delta(ctx, "Zq-first")
      await_text(ctx, "Zq-first")
      edit(ctx.bufnr)
      delta(ctx, " Zq-more")
      flush(ctx)
      return finished({ text_block("Zq-first Zq-more Zq-tail") })
    end, prepare)
  end

  it("keeps a line inserted above the turn during a stream and goes on appending to the item's block", function()
    local bufnr = run_edited(function(b)
      local row = row_of(b, "Zq-question")
      vim.api.nvim_buf_set_lines(b, row, row, false, { "Zq-inserted" })
    end)
    assert.is_truthy(buf_text(bufnr):find("Zq-inserted\nZq-question", 1, true), buf_text(bufnr))
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-first Zq-more Zq-tail" }, turn_lines(bufnr))
  end)

  it("keeps text typed in the draft during a stream and goes on appending to the item's block", function()
    local bufnr = run_edited(function(b)
      local row = state.draft_row(b)
      vim.api.nvim_buf_set_lines(b, row + 1, row + 2, false, { "Zq-typed" })
    end, drafted)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-first Zq-more Zq-tail" }, turn_lines(bufnr))
    assert.are.same({ "Zq-typed" }, vim.api.nvim_buf_get_lines(bufnr, state.draft_row(bufnr) + 1, -1, false))
  end)

  it("keeps text typed inside the streamed block", function()
    local bufnr = run_edited(function(b)
      local row = row_of(b, "Zq-first")
      vim.api.nvim_buf_set_lines(b, row, row, false, { "Zq-in-turn" })
    end)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-in-turn", "Zq-first Zq-more Zq-tail" }, turn_lines(bufnr))
  end)

  it("opens a new assistant block for later deltas when the item's block was removed during a stream", function()
    local bufnr = run_edited(function(b)
      vim.api.nvim_buf_set_lines(b, row_of(b, "Zq-question") + 1, state.transcript_end(b), false, {})
    end)
    assert.are.same({ "%%[straps:assistant_message]%%", " Zq-more Zq-tail" }, turn_lines(bufnr))
    assert.is_truthy(buf_text(bufnr):find("%%[straps:user]%%\nZq-question\n\n%%[straps:assistant_message]%%", 1, true), buf_text(bufnr))
  end)

  it("writes every delta after a user block was appended during the stream into the item's block", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-B1")
      await_text(ctx, "Zq-B1")
      local last = state.transcript_end(ctx.bufnr)
      vim.api.nvim_buf_set_lines(ctx.bufnr, last, last, false, { "", "%%[straps:user]%%", "Zq-typed-block" })
      delta(ctx, "b")
      flush(ctx)
      delta(ctx, "b")
      flush(ctx)
      return finished({ text_block("Zq-B1bb-tail") })
    end)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-B1bb-tail", "", "%%[straps:user]%%", "Zq-typed-block" }, turn_lines(bufnr))
  end)

  local function delete_first_block(bufnr)
    local row = row_of(bufnr, "Zq-A1") - 1
    vim.api.nvim_buf_set_lines(bufnr, row, row + 3, false, {})
  end

  it("corrects only the surviving block's marker after the first of two streamed blocks was deleted", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-A1", 0)
      delta(ctx, "Zq-B1", 1)
      await_text(ctx, "Zq-B1")
      delete_first_block(ctx.bufnr)
      return finished({ text_block("Zq-A1", "commentary"), text_block("Zq-B1", "final_answer") })
    end)
    assert.are.same({ "%%[straps:assistant_final_answer]%%", "Zq-B1" }, turn_lines(bufnr))
  end)

  it("appends the tail of a deleted first block as a new block and leaves the second block as it was", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-A1", 0, { phase = "commentary" })
      delta(ctx, "Zq-B1", 1, { phase = "commentary" })
      await_text(ctx, "Zq-B1")
      delete_first_block(ctx.bufnr)
      delta(ctx, " Zq-late", 0)
      flush(ctx)
      return finished({ text_block("Zq-A1 Zq-late", "commentary"), text_block("Zq-B1", "commentary") })
    end)
    assert.are.same({ "%%[straps:assistant_commentary]%%", "Zq-B1", "", "%%[straps:assistant_commentary]%%", " Zq-late" },
      turn_lines(bufnr))
  end)

  it("finds a deleted block again after the deletion is undone", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-A1", 0)
      delta(ctx, "Zq-B1", 1)
      await_text(ctx, "Zq-B1")
      vim.api.nvim_buf_call(ctx.bufnr, function()
        vim.cmd("let &l:undolevels = &l:undolevels")
        delete_first_block(ctx.bufnr)
        vim.cmd("let &l:undolevels = &l:undolevels")
        vim.cmd("silent undo")
      end)
      return finished({ text_block("Zq-A1 Zq-tail", "commentary"), text_block("Zq-B1", "final_answer") })
    end, function(b) vim.api.nvim_set_current_buf(b) end)
    assert.are.same({ "%%[straps:assistant_commentary]%%", "Zq-A1 Zq-tail", "", "%%[straps:assistant_final_answer]%%", "Zq-B1" },
      turn_lines(bufnr))
  end)

  it("opens a new block under a phase that arrives after the item's marker line was replaced", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-first")
      await_text(ctx, "Zq-first")
      local row = row_of(ctx.bufnr, "Zq-first") - 1
      vim.api.nvim_buf_set_text(ctx.bufnr, row, 0, row, #"%%[straps:assistant_message]%%", { "%%[straps:user]%%" })
      delta(ctx, " Zq-more", 0, { phase = "commentary" })
      flush(ctx)
      error("Zq-boom", 0)
    end)
    assert.are.same({ "%%[straps:user]%%", "Zq-first", "", "%%[straps:assistant_commentary]%%", " Zq-more" },
      vim.list_slice(turn_lines(bufnr), 1, 5))
  end)

  it("keeps the newline before a delta when a user block was typed directly under text that ends in a newline", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-A1\n")
      await_text(ctx, "Zq-A1\n")
      local last = state.transcript_end(ctx.bufnr)
      vim.api.nvim_buf_set_lines(ctx.bufnr, last, last, false, { "%%[straps:user]%%", "Zq-typed-block" })
      delta(ctx, "Zq-A2")
      flush(ctx)
      return finished({ text_block("Zq-A1\nZq-A2") })
    end)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-A1", "Zq-A2", "%%[straps:user]%%", "Zq-typed-block" }, turn_lines(bufnr))
  end)

  it("keeps an earlier exchange restored by :edit! during a stream", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-first")
      await_text(ctx, "Zq-first")
      local b = ctx.bufnr
      vim.api.nvim_buf_call(b, function() vim.cmd("silent write! " .. vim.fn.fnameescape(vim.fn.tempname())) end)
      vim.api.nvim_buf_set_lines(b, row_of(b, "Zq-old-answer") - 2, row_of(b, "Zq-first") - 2, false, {})
      vim.api.nvim_buf_call(b, function() vim.cmd("silent edit!") end)
      return finished({ text_block("Zq-first Zq-tail") })
    end, function(b)
      state.append(b, "assistant", nil, "Zq-old-answer")
      state.append(b, "user", nil, "Zq-question2")
    end)
    local text = buf_text(bufnr)
    assert.is_truthy(text:find("Zq-old-answer", 1, true), text)
    assert.is_truthy(text:find("Zq-question2\n\n%%[straps:assistant_message]%%\n\n%%[straps:assistant_message]%%\n Zq-tail", 1, true), text)
  end)

  it("adds nothing when the content equals two deltas written before the provider returns", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-a")
      flush(ctx)
      delta(ctx, " Zq-b")
      await_text(ctx, "Zq-a Zq-b")
      return finished({ text_block("Zq-a Zq-b") })
    end)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-a Zq-b" }, turn_lines(bufnr))
  end)

  it("adds nothing when longer content does not start with the streamed text", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-streamed")
      flush(ctx)
      return finished({ text_block("Zq-other-and-much-longer") })
    end)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-streamed" }, turn_lines(bufnr))
  end)

  it("appends a block whose output_index names an item that held only whitespace", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "\n", 0)
      flush(ctx)
      return finished({ { type = "text", text = "\nZq-real", output_index = 0 } })
    end)
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason, buf_text(bufnr))
    assert.are.same({ "%%[straps:assistant_message]%%", "", "Zq-real" }, turn_lines(bufnr))
  end)

  local function replace_marker(bufnr, text, kind)
    local row = row_of(bufnr, text) - 1
    vim.api.nvim_buf_set_text(bufnr, row, 0, row, #("%%[straps:" .. kind .. "]%%"), { "%%[straps:user]%%" })
  end

  it("drops a delta for an earlier item whose marker line was replaced", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-one", 0)
      delta(ctx, "Zq-two", 1)
      await_text(ctx, "Zq-two")
      replace_marker(ctx.bufnr, "Zq-one", "assistant_message")
      delta(ctx, " Zq-late", 0)
      flush(ctx)
      error("Zq-boom", 0)
    end)
    assert.is_nil(buf_text(bufnr):find("Zq-late", 1, true), buf_text(bufnr))
  end)

  it("writes a tail for an item whose marker line was replaced into a new block under the content block's phase", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-first", 0, { phase = "commentary" })
      await_text(ctx, "Zq-first")
      replace_marker(ctx.bufnr, "Zq-first", "assistant_commentary")
      return finished({ text_block("Zq-first Zq-tail", "final_answer") })
    end)
    assert.are.same({ "%%[straps:user]%%", "Zq-first", "", "%%[straps:assistant_final_answer]%%", " Zq-tail" }, turn_lines(bufnr))
  end)

  local evidence_ns = vim.api.nvim_create_namespace("straps.evidence")

  it("binds a declaration in a tail written to a new block", function()
    allow_all()
    local bufnr = run_with(function(_, ctx, n)
      if n == 1 then return finished({ text_block("Zq-t1"), tool }, "tool_use") end
      delta(ctx, "The tool ")
      await_text(ctx, "The tool ")
      replace_marker(ctx.bufnr, "The tool ", "assistant_message")
      local declaration = '[[straps-evidence]] {"claim":"It said ok twice.","quote":"ok"}'
      return finished({ text_block("The tool said ok.\nIt said ok twice.\n" .. declaration) })
    end)
    assert.is_true(#vim.api.nvim_buf_get_extmarks(bufnr, evidence_ns, 0, -1, {}) > 0, buf_text(bufnr))
  end)

  it("binds the declarations of a response that stops for a tool call", function()
    allow_all()
    local bufnr = run_with(function(_, _, n)
      if n == 1 then return finished({ text_block("Zq-t1"), tool }, "tool_use") end
      if n == 2 then
        return finished({ text_block('The tool said ok.\n[[straps-evidence]] {"claim":"The tool said ok.","quote":"ok"}'),
          { type = "tool_use", id = "pn2", name = "plan_noop", input = vim.empty_dict() } }, "tool_use")
      end
      return finish_text()
    end)
    assert.is_true(#vim.api.nvim_buf_get_extmarks(bufnr, evidence_ns, 0, -1, {}) > 0, buf_text(bufnr))
  end)

  it("writes a delta after a draft edit on the trailing empty line of the last block", function()
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-a\n")
      await_text(ctx, "Zq-a\n")
      local row = state.draft_row(ctx.bufnr)
      vim.api.nvim_buf_set_lines(ctx.bufnr, row + 1, row + 2, false, { "Zq-typed" })
      delta(ctx, "Zq-b")
      flush(ctx)
      return finished({ text_block("Zq-a\nZq-b") })
    end, drafted)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-a", "Zq-b" }, turn_lines(bufnr))
  end)

  for _, case in ipairs({ { "with no other buffer change", false }, { "after a draft edit", true } }) do
    it("sets the since-you-left divider for a later delta that arrives after the reader left, " .. case[1], function()
      syl.setup(true)
      finally(function() syl.setup(false) end)
      local marks
      run_with(function(_, ctx)
        delta(ctx, "Zq-a\n")
        await_text(ctx, "Zq-a\n")
        local before = #vim.api.nvim_buf_get_extmarks(ctx.bufnr, syl_ns, 0, -1, {})
        local row = state.draft_row(ctx.bufnr)
        vim.api.nvim_win_set_cursor(0, { row + 2, 0 })
        vim.cmd("doautocmd CursorMoved")
        if case[2] then vim.api.nvim_buf_set_lines(ctx.bufnr, row + 1, row + 2, false, { "Zq-typed" }) end
        delta(ctx, "Zq-b")
        await_text(ctx, "Zq-b")
        marks = { before = before, after = #vim.api.nvim_buf_get_extmarks(ctx.bufnr, syl_ns, 0, -1, {}) }
        return finished({ text_block("Zq-a\nZq-b") })
      end, function(b)
        shown(b)
        vim.api.nvim_win_set_cursor(0, { state.transcript_end(b), 0 })
      end)
      assert.are.same({ before = 0, after = 1 }, marks)
    end)
  end

  for _, case in ipairs({ { "in the same flush", false }, { "in a later flush", true } }) do
    it("names the block by a phase that arrives on a later delta " .. case[1], function()
      local lines
      run_with(function(_, ctx)
        delta(ctx, "Zq", 0)
        if case[2] then flush(ctx) end
        delta(ctx, "-b", 0, { phase = "commentary" })
        await_text(ctx, "Zq-b")
        lines = turn_lines(ctx.bufnr)
        return finished({ text_block("Zq-b", "commentary") })
      end)
      assert.are.same({ "%%[straps:assistant_commentary]%%", "Zq-b" }, lines)
    end)
  end

  it("keeps the first phase when two deltas of one item carry different phases", function()
    for _, split in ipairs({ false, true }) do
      local lines
      run_with(function(_, ctx)
        delta(ctx, "Zq", 0, { phase = "commentary" })
        if split then flush(ctx) end
        delta(ctx, "-b", 0, { phase = "final_answer" })
        await_text(ctx, "Zq-b")
        lines = turn_lines(ctx.bufnr)
        return finished({ text_block("Zq-b", "commentary") })
      end)
      assert.are.same({ "%%[straps:assistant_commentary]%%", "Zq-b" }, lines)
    end
  end)

  it("keeps the phase of a held whitespace delta when the item's first text carries another phase", function()
    local lines
    run_with(function(_, ctx)
      delta(ctx, "\n", 0, { phase = "commentary" })
      flush(ctx)
      delta(ctx, "Zq-a", 0, { phase = "final_answer" })
      await_text(ctx, "Zq-a")
      lines = turn_lines(ctx.bufnr)
      return finished({ text_block("\nZq-a", "commentary") })
    end)
    assert.are.same({ "%%[straps:assistant_commentary]%%", "", "Zq-a" }, lines)
  end)

  it("typing in the draft during a text, tool_use, text response keeps both texts and the typed line", function()
    allow_all()
    local bufnr = run_with(function(_, ctx, n)
      if n > 1 then return finish_text() end
      delta(ctx, "Zq-before")
      await_text(ctx, "Zq-before")
      local row = state.draft_row(ctx.bufnr)
      vim.api.nvim_buf_set_lines(ctx.bufnr, row + 1, row + 2, false, { "Zq-typed" })
      return finished({ text_block("Zq-before"), tool, text_block("Zq-after") }, "tool_use")
    end, drafted)
    local t = tail(bufnr)
    local before, use, after = t:find("Zq-before", 1, true), t:find("%%[straps:tool_use]%%", 1, true), t:find("Zq-after", 1, true)
    assert.is_truthy(before and use and after, buf_text(bufnr))
    assert.is_true(before < use and use < after, buf_text(bufnr))
    assert.is_nil(t:find("Zq-before", before + 1, true), buf_text(bufnr))
    assert.are.same({ "Zq-typed" }, vim.api.nvim_buf_get_lines(bufnr, state.draft_row(bufnr) + 1, -1, false))
  end)

  it("opens no draft separator for a request in a buffer without one", function()
    local seen
    local bufnr = run_with(function(_, ctx)
      seen = state.draft_row(ctx.bufnr)
      return finished({ text_block("Zq-only") })
    end, function(b)
      local draft = state.draft_row(b)
      if draft then vim.api.nvim_buf_set_lines(b, draft, -1, false, {}) end
      assert.is_nil(state.draft_row(b))
    end)
    assert.is_nil(seen)
    assert.is_truthy(tail(bufnr):find("Zq-only", 1, true), buf_text(bufnr))
  end)

  it("fails the run when writing streamed text raises", function()
    local append_text = state.append_text
    finally(function() state.append_text = append_text end)
    local bufnr = run_with(function(_, ctx)
      delta(ctx, "Zq-streamed")
      await_text(ctx, "Zq-streamed")
      state.append_text = function() error("Zq-write-failed", 0) end
      delta(ctx, " Zq-more")
      return finished({ text_block("Zq-real") })
    end)
    state.append_text = append_text
    assert.are.equal("error", vim.b[bufnr].straps_run_reason, buf_text(bufnr))
    assert.is_truthy(tail(bufnr):find("Zq-write-failed", 1, true), buf_text(bufnr))
  end)

  it("ignores text blocks without string text", function()
    local bufnr = run_with(function() return finished({ { type = "text" }, { type = "text", text = 42 }, text_block("Zq-only") }) end)
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
    assert.is_truthy(tail(bufnr):find("Zq-only", 1, true))
  end)

  it("ignores a text delta whose text is not a string", function()
    local messages = {}
    local notify = vim.notify
    vim.notify = function(msg) messages[#messages + 1] = msg end
    finally(function() vim.notify = notify end)
    local streamed
    local bufnr = run_with(function(_, ctx)
      ctx.emit({ type = "text_delta", text = 42 })
      ctx.emit({ type = "text_delta", text = "Zq-shown" })
      await_text(ctx, "Zq-shown")
      streamed = tail(ctx.bufnr)
      return finished({ text_block("Zq-shown") })
    end)
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
    assert.is_truthy(streamed:find("Zq-shown", 1, true), streamed)
    assert.is_nil(streamed:find("42", 1, true), streamed)
    assert.are.same({}, messages)
  end)

  it("does not resolve the provider for a progress continuation when fn.provider is redefined", function()
    local pref = registry.get("fn.provider_pref")
    define("fn.provider_pref", "fn", "raises", [[return function() error("Zq-pref-read") end]])
    finally(function() registry.define({ name = "fn.provider_pref", kind = "fn", doc = pref.doc, source = pref.source }) end)
    local bufnr = run_with(function()
      return { complete = true, stop_reason = "end_turn", progress_only = true, continue_route = { provider = "openai", model = "m" },
        content = { text_block("Zq-progress") } }
    end)
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
    assert.are.equal(1, _G.plan_calls)
  end)

  it("writes text from a provider that never emits", function()
    local bufnr = run_with(function() return finished({ text_block("Zq-silent") }) end)
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
    assert.are.same({ "%%[straps:assistant_message]%%", "Zq-silent" }, turn_lines(bufnr))
  end)
end)

it("drops a delta emitted after the run ended", function()
  local late
  _G.straps_test_provider = function(_, ctx)
    late = ctx
    ctx.emit({ type = "text_delta", text = "final answer" })
    return { stop_reason = "end_turn", content = { { type = "text", text = "final answer" } } }
  end
  define("fn.provider", "fn", "test: keep the run's context", "return function(...) return _G.straps_test_provider(...) end")
  local bufnr = new_session_with_prompt("answer")
  loop.start(bufnr)
  wait_done(bufnr)
  local ended = buf_text(bufnr)
  assert(ended:find("final answer", 1, true), ended)
  late.emit({ type = "text_delta", text = "stale bytes" })
  vim.wait(200, function() return buf_text(bufnr) ~= ended end, 10)
  assert.are.equal(ended, buf_text(bufnr))
end)

it("cancels a run once when its session buffer is wiped", function()
  local cancelled, run_ctx, release = 0, nil, nil
  _G.straps_test_provider = function(_, ctx)
    run_ctx = ctx
    ctx.await(function(resolve)
      release = resolve
      ctx.on_cancel(function() cancelled = cancelled + 1; resolve() end)
    end)
    return { stop_reason = "end_turn", content = {} }
  end
  define("fn.provider", "fn", "test: wait for a cancel", "return function(...) return _G.straps_test_provider(...) end")
  define("tool.after_wipe", "tool", "test: must not run", "return function() return 'ran' end")
  local bufnr = new_session_with_prompt("wait")
  loop.start(bufnr)
  assert(release, "provider did not start")
  vim.api.nvim_buf_delete(bufnr, { force = true })
  assert.are.equal(1, cancelled)
  loop.stop(bufnr)
  release()
  wait_done(bufnr)
  assert.are.equal(1, cancelled)
  assert.is_true(run_ctx.cancelled())
  local _, _, execute = registry.gate_tool("after_wipe", {}, run_ctx)
  assert.are.same({ false, "execution cancelled" }, { execute(run_ctx) })
end)
