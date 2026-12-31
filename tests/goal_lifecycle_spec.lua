local count = 0
local function check(value)
  count = count + 1
  if tonumber(os.getenv("GOAL_CF")) == count then value = not value end
  assert.is_true(value, "goal assertion " .. count)
end

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
local tmp = vim.fn.tempname()
require("straps").setup({ provider = "openai", openai_model = "goal-test", session_dir = tmp, render = false,
  blank_nudge_limit = 0, stop_backstop_ms = 10, max_turns = 6 })
local state = require("straps.state")
local loop = require("straps.loop")
local steering = require("straps.steering")
local registry = require("straps.registry")
local rollover = require("straps.rollover")
local api = vim.api
local call, prepare = registry.call, rollover.prepare
local route = { provider = "openai", model = "goal-test", credential = "fixture" }
local supported = { status = "supported", reason = "tests passed" }
local again = { status = "continue", reason = "missing regression test" }
local buf, requests, claims, provider, decide

local function answer(text, fields)
  return vim.tbl_extend("force", { complete = true, stop_reason = "end_turn", content = { { type = "text", text = text } } }, fields or {})
end

local function review(ctx, claim, current)
  claims[#claims + 1] = claim
  return decide(ctx, current, #claims)
end

local function start(limit)
  return steering.start_goal(buf, "Fix the parser", review, limit or 1)
end

local function reason()
  return vim.b[buf].straps_run_reason
end

local function has(text)
  return table.concat(state.transcript_lines(buf), "\n"):find(text, 1, true) ~= nil
end

local function idle()
  return vim.wait(2000, function() return not loop.running(buf) end, 5)
end

local function refused()
  local before = api.nvim_buf_get_changedtick(buf)
  local ready, why = steering.goal_ready(buf)
  local started, err = start()
  check(ready == nil and type(why) == "string" and why:find("%S") ~= nil)
  check(started == nil and type(err) == "string" and err:find("%S") ~= nil)
  check(api.nvim_buf_get_changedtick(buf) == before)
end

local function draft()
  state.open_draft(buf)
  api.nvim_buf_set_lines(buf, state.draft_row(buf) + 1, -1, false, { "unsent" })
end

local function save()
  local tick = api.nvim_buf_get_changedtick(buf)
  vim.bo[buf].modified = true
  api.nvim_buf_call(buf, function() vim.cmd("silent write") end)
  assert.is_true(api.nvim_buf_get_changedtick(buf) > tick)
end

local function edit_text()
  api.nvim_buf_set_lines(buf, 1, 2, false, { "EDITED TRANSCRIPT" })
  save()
end

local function reload()
  api.nvim_buf_call(buf, function() vim.cmd("silent edit!") end)
end

local function open_session()
  buf = state.new_session()
  vim.b[buf].straps_session = true
  requests, claims = {}, {}
  provider = function(_, n) return answer("claim " .. n) end
  decide = function() return supported end
  registry.call = function(name, req, ctx, ...)
    if name ~= "fn.provider" then return call(name, req, ctx, ...) end
    requests[#requests + 1] = vim.deepcopy(req.messages)
    return provider(ctx, #requests)
  end
end

local function close_session()
  registry.call, rollover.prepare = call, prepare
  if loop.running(buf) then loop.stop(buf); idle() end
  api.nvim_buf_delete(buf, { force = true })
end

describe("goal runs", function()
  before_each(open_session)
  after_each(close_session)

  it("leaves drafts and queued input intact", function()
    check(steering.goal_ready(buf) == true)
    draft()
    refused()
    check(state.draft_text(buf) == "unsent")
    state.clear_draft(buf)
    vim.b[buf].straps_steering = { { text = "waiting", source = "user" } }
    refused()
    check(vim.b[buf].straps_steering[1].text == "waiting")
    check(#requests == 0)
  end)

  it("leaves an unsent user block intact", function()
    state.seed_user(buf, "unsent")
    refused()
    check(state.last_user_text(buf) == "unsent")
  end)

  it("refuses pending images", function()
    local images = require("straps.images")
    local backend = require("straps.provider")
    local destination = backend.image_destination
    local empty = api.nvim_buf_get_lines(buf, 0, -1, false)
    api.nvim_set_current_buf(buf)
    state.seed_user(buf, "describe the image")
    backend.image_destination = function() return {} end
    images.register_command("GoalCapture", "fixture", function() end)
    finally(function()
      backend.image_destination = destination
      api.nvim_del_user_command("GoalCapture")
      images.cancel(buf)
    end)
    vim.cmd("GoalCapture")
    api.nvim_buf_set_lines(buf, 0, -1, false, empty)
    check(images.pending(buf))
    refused()
    images.cancel(buf)
    check(not images.pending(buf) and steering.goal_ready(buf) == true)
  end)

  for _, change in ipairs({ { "saved", function() save() end, "ok" }, { "saved after straps.state was reloaded", function()
    local loaded = package.loaded["straps.state"]
    package.loaded["straps.state"] = nil
    require("straps.state")
    package.loaded["straps.state"] = loaded
    save()
  end, "ok" }, { "edited", function() edit_text() end, "unverified" },
    { "edited after a reload", function() reload(); edit_text() end, "unverified" } }) do
    for _, point in ipairs({ "before the answer", "between two parts of the answer", "after the answer", "during the review" }) do
      it(("reports %s when the session is %s %s"):format(change[3], change[1], point), function()
        provider = function(ctx)
          local function pause() ctx.await(function(resolve) vim.schedule(resolve) end) end
          if point == "before the answer" then change[2]() end
          ctx.emit({ type = "text_delta", text = "claim " })
          pause()
          if point == "between two parts of the answer" then change[2]() end
          ctx.emit({ type = "text_delta", text = "one" })
          pause()
          if point == "after the answer" then change[2]() end
          return answer("claim one")
        end
        decide = function()
          if point == "during the review" then change[2]() end
          return supported
        end
        assert(start())
        assert.is_true(idle())
        assert.are.equal(change[3], reason())
        assert.are.equal(change[3] == "ok", has("goal supported: tests passed"))
      end)
    end
  end

  it("refuses a pending stop after the run ends", function()
    local stop_then, pending = loop.stop_then
    finally(function() loop.stop_then = stop_then end)
    loop.stop_then = function(_, deliver) pending = deliver end
    provider = function(ctx) return ctx.await(function() end) end
    start()
    draft()
    steering.send(buf, true)
    state.clear_draft(buf)
    loop.stop(buf)
    check(idle() and type(pending) == "function")
    refused()
    steering.cancel(buf)
    check(steering.goal_ready(buf) == true)
  end)

  it("excludes children and gated sessions", function()
    vim.b[buf].straps_parent = 1
    refused()
    vim.b[buf].straps_parent = nil
    registry.grant(buf, "spawn:gated")
    refused()
    check(#requests == 0)
  end)

  it("reviews the visible claim in the active run and expires the guard on return", function()
    local guard, active, live
    provider = function()
      return answer(nil, { content = { { type = "thinking", thinking = "private" }, { type = "text", text = "first" },
        { type = "text", text = "second" } } })
    end
    decide = function(ctx, current)
      active, live, guard = ctx.bufnr == buf and loop.running(buf), current(), current
      return supported
    end
    check(start() == true)
    check(active == true and live == true)
    check(vim.deep_equal(claims, { "first\nsecond" }))
    check(vim.inspect(requests[1]):find("Fix the parser", 1, true) ~= nil)
    check(reason() == "ok" and not loop.running(buf))
    check(has("[straps] goal supported: tests passed"))
    local valid, why = guard()
    check(valid == false and type(why) == "string")
  end)

  it("continues in the same run and reviews the replacement claim", function()
    local first, same
    decide = function(ctx, _, n)
      if n == 1 then first = ctx; return again end
      same = first == ctx
      return supported
    end
    start(1)
    check(reason() == "ok" and same == true)
    check(vim.deep_equal(claims, { "claim 1", "claim 2" }))
    local messages = requests[2]
    check(messages[#messages].role == "user")
    check(vim.inspect(messages[#messages]):find("[straps] goal review", 1, true) ~= nil)
    check(vim.inspect(messages[#messages]):find(again.reason, 1, true) ~= nil)
  end)

  it("rejects a limit that cannot decrement", function()
    check(start(2 ^ 54) == nil and #requests == 0)
  end)
  for _, limit in ipairs({ 0, 2 }) do
    it("permits " .. limit .. " extra continuations", function()
      decide = function() return again end
      start(limit)
      check(#requests == limit + 1 and #claims == limit + 1)
      check(reason() == "unverified" and has("[straps] goal unverified:"))
    end)
  end

  it("reports a blocked decision", function()
    decide = function() return { status = "blocked", reason = "no evidence" } end
    start()
    check(reason() == "unverified" and #requests == 1)
    check(has("[straps] goal unverified: blocked: no evidence"))
  end)

  for _, case in ipairs({
    { "error", function() error("review failed") end },
    { "missing decision", function() end },
    { "unknown status", function() return { status = "ok", reason = "passed" } end },
    { "empty reason", function() return { status = "supported", reason = "  " } end },
    { "non-string reason", function() return { status = "continue", reason = 1 } end },
  }) do
    it("ends unverified on " .. case[1], function()
      decide = case[2]
      start()
      check(#claims == 1 and #requests == 1)
      check(reason() == "unverified" and has("[straps] goal unverified:"))
    end)
  end

  it("waits for the review and rejects another goal while it runs", function()
    local resume
    decide = function(ctx) return ctx.await(function(done) resume = done end) end
    start()
    check(loop.running(buf) and reason() == nil)
    refused()
    resume(supported)
    check(idle() and reason() == "ok" and has("[straps] goal supported:"))
  end)

  it("discards a review if steering arrives during the wait", function()
    local resume, guard
    decide = function(ctx, current, n)
      if n > 1 then return supported end
      guard = current
      return ctx.await(function(done) resume = done end)
    end
    start(0)
    loop.steer(buf, "also fix imports", true)
    local valid, why = guard()
    check(valid == false and type(why) == "string")
    resume({ status = "blocked", reason = "obsolete decision" })
    check(idle() and reason() == "ok")
    check(vim.deep_equal(claims, { "claim 1", "claim 2" }))
    check(vim.inspect(requests[2]):find("also fix imports", 1, true) ~= nil)
    check(not has("obsolete decision"))
  end)

  it("rejects a decision after an edit", function()
    local resume, guard
    decide = function(ctx, current)
      guard = current
      return ctx.await(function(done) resume = done end)
    end
    start()
    draft()
    local valid, why = guard()
    check(valid == false and type(why) == "string")
    resume(supported)
    check(idle() and reason() == "unverified")
    check(not has("[straps] goal supported:"))
  end)

  it("ignores a late decision after cancellation and a new run", function()
    local resume, guard, cancelled
    decide = function(ctx, current)
      guard = current
      ctx.on_cancel(function() cancelled = true end)
      ctx.await(function(done) resume = done end)
      return supported
    end
    start()
    loop.stop(buf)
    local valid, why = guard()
    check(valid == false and type(why) == "string" and cancelled == true)
    check(idle() and reason() == "cancelled")
    state.append_text(buf, "ordinary request")
    loop.start(buf)
    local tick, processed = api.nvim_buf_get_changedtick(buf), false
    resume(supported)
    vim.schedule(function() processed = true end)
    check(vim.wait(1000, function() return processed end, 5))
    check(api.nvim_buf_get_changedtick(buf) == tick and reason() == "ok")
    check(#claims == 1 and #requests == 2 and not has("[straps] goal supported:"))
  end)

  it("continues progress before invoking the reviewer", function()
    local guarded
    provider = function(ctx, n)
      if n == 1 then return answer("checking", { progress_only = true, continue_route = route }) end
      guarded = ctx.continue_guard(route)
      return answer("finished")
    end
    start(0)
    check(guarded == true and reason() == "ok")
    check(vim.deep_equal(claims, { "finished" }))
  end)

  for _, case in ipairs({
    { "invalid progress route", { progress_only = true, continue_route = {} } },
    { "incomplete answer", { complete = false } },
    { "truncation", { stop_reason = "max_tokens" } },
    { "refusal", { refused = true } },
    { "refusal stop", { stop_reason = "refusal" } },
    { "thinking alone", { content = { { type = "thinking", thinking = "private" } } }, "blank" },
  }) do
    it("skips review on " .. case[1], function()
      provider = function() return answer("partial", case[2]) end
      start()
      check(#requests == 1 and #claims == 0)
      check(reason() == (case[3] or "unverified") and has("[straps] goal unverified:"))
    end)
  end

  it("stops if progress loses its continuation before dispatch", function()
    local build, changed = registry.call, false
    registry.call = function(name, ...)
      if name == "fn.build_tools" and #requests == 1 then
        draft()
        changed = true
      end
      return build(name, ...)
    end
    provider = function() return answer("checking", { progress_only = true, continue_route = route }) end
    start()
    check(changed and #requests == 1 and #claims == 0)
    check(reason() == "unverified")
  end)

  it("skips review when the final turn requests a tool", function()
    _G.goal_dispatches = 0
    registry.define({ name = "tool.goal_probe", kind = "tool", capability = "read", input_schema = { type = "object" }, source = "return function() _G.goal_dispatches = _G.goal_dispatches + 1; return 'ok' end" }, { scope = buf })
    registry.define({ name = "hook.confirm", kind = "hook", source = "return function() return true end" }, { scope = buf })
    provider = function()
      return answer(nil, { content = { { type = "text", text = "done" },
        { type = "tool_use", id = "request", name = "goal_probe", input = {} } } })
    end
    start()
    check(#requests == 1 and #claims == 0)
    check(reason() == "unverified")
    local dispatched = _G.goal_dispatches
    _G.goal_dispatches = nil
    check(dispatched == 0)
  end)

  it("passes the active goal to rollover and reviews the next response", function()
    local prepared
    rollover.prepare = function(_, _, _, _, _, goal) prepared = goal end
    start()
    check(prepared.text == "Fix the parser")
    check(reason() == "ok" and #claims == 1)
  end)

  it("preserves ordinary runs after a goal", function()
    start()
    state.append_text(buf, "another task")
    loop.start(buf)
    check(reason() == "ok" and #requests == 2)
    check(vim.deep_equal(claims, { "claim 1" }) and has("claim 2"))
  end)
end)

dofile("tests/strict_observation.lua")(check, it)

local ATTACH = [[return function(input, ctx)
  local attach, steering = _G.goal_attach, require("straps.steering")
  local results = attach.results
  results[#results + 1] = { steering.attach_goal(ctx.bufnr, "Attached outcome", attach.review, attach.limit) }
  results[#results].parallel = ctx.parent_ctx ~= nil
  if input.again then results[#results + 1] = { steering.attach_goal(ctx.bufnr, "Attached outcome", attach.review, attach.limit) } end
  if input.stop then require("straps.loop").stop(ctx.bufnr) end
  return "attached"
end]]

local function tool_call(name, input, fields, text)
  local content = { text and { type = "text", text = text } or nil }
  content[#content + 1] = { type = "tool_use", id = "call" .. #requests, name = name, input = input or { step = 1 } }
  return vim.tbl_extend("force", { complete = true, stop_reason = "tool_use", content = content }, fields or {})
end

local function define_tool(name, source, read)
  registry.define({ name = "tool." .. name, kind = "tool", capability = "read", read = read, input_schema = { type = "object" }, source = source },
    { scope = buf })
end

local function attach_first(input, fields, text)
  provider = function(_, n)
    if n == 1 then return tool_call("goal_attach", input, fields, text) end
    return answer("claim " .. n)
  end
end

local function run()
  state.append_text(buf, "ordinary request")
  loop.start(buf)
  return idle()
end

local function attached()
  local results = _G.goal_attach.results
  return results[1] ~= nil and results[1][1] == true
end

local function refusal(result, why)
  return result[1] == nil and result[2] == why
end

describe("attached goals", function()
  before_each(function()
    open_session()
    _G.goal_attach = { results = {}, review = review, limit = 1 }
    define_tool("goal_attach", ATTACH)
    define_tool("goal_probe", "return function() return 'ok' end")
    registry.define({ name = "hook.confirm", kind = "hook", source = "return function() return true end" }, { scope = buf })
  end)

  after_each(function()
    close_session()
    _G.goal_attach = nil
  end)

  it("reviews the answer that follows the attaching tool call", function()
    attach_first()
    check(run() and attached())
    check(vim.deep_equal(claims, { "claim 2" }))
    check(reason() == "ok" and has("[straps] goal supported: tests passed"))
    check(requests[2][#requests[2]].role == "user" and vim.inspect(requests[2][#requests[2]]):find("tool_result", 1, true) ~= nil)
    check(not has("Attached outcome"))
  end)

  it("continues an attached goal in the same run", function()
    attach_first()
    decide = function(_, _, n) return n == 1 and again or supported end
    check(run() and reason() == "ok")
    check(vim.deep_equal(claims, { "claim 2", "claim 3" }))
  end)

  it("applies the attached continuation limit", function()
    _G.goal_attach.limit = 0
    attach_first()
    decide = function() return again end
    check(run() and reason() == "unverified")
    check(vim.deep_equal(claims, { "claim 2" }) and #requests == 2)
  end)

  for _, progress_only in ipairs({ false, true }) do
    it("continues past an attaching turn that reports end_turn" .. (progress_only and " as progress" or ""), function()
      attach_first(nil, { stop_reason = "end_turn", progress_only = progress_only or nil }, "early text")
      check(run() and attached())
      check(vim.deep_equal(claims, { "claim 2" }))
      check(reason() == "ok" and #requests == 2)
    end)
  end

  for _, case in ipairs({
    { "a refused response", { stop_reason = "end_turn", refused = true }, "provider refused the request" },
    { "an incomplete response", { complete = false }, "incomplete response: tool_use" },
    { "a response cut off at max_tokens", { stop_reason = "max_tokens" }, "incomplete response: max_tokens" },
  }) do
    it("ends unverified when the attaching turn has " .. case[1], function()
      attach_first(nil, case[2])
      check(run() and attached())
      check(reason() == "unverified" and #claims == 0 and #requests == 1)
      check(has("[straps] goal unverified: " .. case[3]))
    end)
  end

  it("refuses a direct request without a run and inside a goal run", function()
    local goal = { text = "Attached outcome", review = review, remaining = 1 }
    local idle_result = { pcall(loop.attach_goal, buf, goal) }
    local active
    provider = function(_, n)
      active = { pcall(loop.attach_goal, buf, goal) }
      return answer("claim " .. n)
    end
    start()
    check(idle_result[1] == true and idle_result[2] == nil and idle_result[3] == "no active run")
    check(active[1] == true and active[2] == nil and active[3] == "goal already active")
    check(vim.deep_equal(claims, { "claim 1" }))
  end)

  it("ends at max_turns when the last turn attaches", function()
    vim.b[buf].straps_max_turns = 1
    provider = function() return tool_call("goal_attach") end
    check(run() and attached())
    check(reason() == "max_turns" and #claims == 0)
    check(has("[straps] goal unverified: max_turns"))
  end)

  it("ends stalled when the attaching turn reaches the stall limit", function()
    local config = require("straps").config
    local limit = config.stall_limit
    config.stall_limit = 2
    finally(function() config.stall_limit, _G.goal_flaky = limit, nil end)
    define_tool("goal_flaky", [[return function(input, ctx)
      if not _G.goal_flaky then _G.goal_flaky = true; error("declined") end
      local attach = _G.goal_attach
      attach.results[1] = { require("straps.steering").attach_goal(ctx.bufnr, "Attached outcome", attach.review, attach.limit) }
      return "attached"
    end]])
    provider = function() return tool_call("goal_flaky") end
    check(run() and attached())
    check(reason() == "stalled" and #claims == 0 and #requests == 2)
    check(has("[straps] goal unverified: stalled"))
  end)

  it("adopts a goal requested in a parallel batch", function()
    define_tool("goal_attach", ATTACH, true)
    define_tool("goal_probe", "return function() return 'ok' end", true)
    provider = function(_, n)
      if n > 1 then return answer("claim " .. n) end
      return { complete = true, stop_reason = "tool_use", content = { { type = "tool_use", id = "first", name = "goal_probe", input = {} },
        { type = "tool_use", id = "second", name = "goal_attach", input = { step = 1 } } } }
    end
    check(run() and attached() and _G.goal_attach.results[1].parallel == true)
    check(vim.deep_equal(claims, { "claim 2" }) and reason() == "ok")
  end)

  it("drops the request when the attaching tool phase is stopped", function()
    attach_first({ stop = true })
    check(run() and attached())
    check(reason() == "cancelled" and #claims == 0)
    check(not has("[straps] goal"))
  end)

  it("drops the request when a permission hook raises later in the attaching tool phase", function()
    registry.define({ name = "hook.confirm", kind = "hook",
      source = "return function(name) if name == 'goal_probe' then error('hook fixture') end return true end" }, { scope = buf })
    registry.define({ name = "fn.starts_segment", kind = "fn", source = "return function(name) return name == 'goal_probe' end" }, { scope = buf })
    provider = function(_, n)
      if n > 1 then return answer("claim " .. n) end
      return { complete = true, stop_reason = "tool_use", content = { { type = "tool_use", id = "first", name = "goal_attach", input = { step = 1 } },
        { type = "tool_use", id = "second", name = "goal_probe", input = {} } } }
    end
    check(run() and attached())
    check(reason() == "error" and #claims == 0 and #requests == 1)
    check(not has("[straps] goal"))
  end)

  it("drops a request made in a turn without tool calls", function()
    local got
    provider = function(_, n)
      got = { steering.attach_goal(buf, "Attached outcome", review, 1) }
      return answer("claim " .. n)
    end
    check(run() and got[1] == true)
    check(reason() == "ok" and #claims == 0 and #requests == 1)
    check(not has("[straps] goal"))
  end)

  it("adopts a request made outside a tool call when the turn runs tools", function()
    local got
    provider = function(_, n)
      if n > 1 then return answer("claim " .. n) end
      got = { steering.attach_goal(buf, "Attached outcome", review, 1) }
      return tool_call("goal_probe")
    end
    check(run() and got[1] == true)
    check(vim.deep_equal(claims, { "claim 2" }) and reason() == "ok")
  end)

  it("leaves the next run ordinary", function()
    attach_first()
    check(run())
    state.append_text(buf, "another task")
    loop.start(buf)
    check(idle() and reason() == "ok" and #requests == 3)
    check(vim.deep_equal(claims, { "claim 2" }) and has("claim 3"))
  end)

  it("refuses a second request before and after adoption", function()
    provider = function(_, n)
      if n == 1 then return tool_call("goal_attach", { again = true }) end
      if n == 2 then return tool_call("goal_attach", { step = 2 }) end
      return answer("claim " .. n)
    end
    check(run() and attached())
    local results = _G.goal_attach.results
    check(refusal(results[2], "goal already active"))
    check(refusal(results[3], "goal already active"))
    check(vim.deep_equal(claims, { "claim 3" }))
  end)

  it("validates the goal before it checks the run", function()
    check(refusal({ steering.attach_goal(buf, " ", review, 1) }, "empty goal"))
    check(refusal({ steering.attach_goal(buf, "Attached outcome", nil, 1) }, "goal review requires a function"))
    check(refusal({ steering.attach_goal(buf, "Attached outcome", review, -1) }, "expected a nonnegative integer continuation limit"))
    check(refusal({ steering.attach_goal(buf, "Attached outcome", review, 1.5) }, "expected a nonnegative integer continuation limit"))
    check(refusal({ steering.attach_goal(buf, "Attached outcome", review, 1) }, "no active run"))
  end)

  it("refuses sessions that cannot hold a goal", function()
    check(refusal({ steering.goal_attachable(buf) }, "no active run"))
    vim.b[buf].straps_session = nil
    check(refusal({ steering.goal_attachable(buf) }, "open a Straps session"))
    vim.b[buf].straps_session = true
    vim.b[buf].straps_parent = 1
    check(refusal({ steering.goal_attachable(buf) }, "child session"))
    vim.b[buf].straps_parent = nil
    registry.grant(buf, "spawn:gated")
    check(refusal({ steering.goal_attachable(buf) }, "permission-gated session"))
    local child = state.new_session()
    finally(function() api.nvim_buf_delete(child, { force = true }) end)
    vim.b[child].straps_session = true
    registry.ensure_scope(child, buf)
    check(vim.b[child].straps_parent == nil and refusal({ steering.goal_attachable(child) }, "child session"))
  end)

  it("refuses while a stop is pending", function()
    local stop_then = loop.stop_then
    finally(function() loop.stop_then = stop_then end)
    loop.stop_then = function() end
    provider = function(ctx) return ctx.await(function() end) end
    state.append_text(buf, "ordinary request")
    loop.start(buf)
    check(steering.goal_attachable(buf) == true)
    draft()
    steering.send(buf, true)
    check(refusal({ steering.goal_attachable(buf) }, "stop pending"))
    check(refusal({ steering.attach_goal(buf, "Attached outcome", review, 1) }, "stop pending"))
    state.clear_draft(buf)
    steering.cancel(buf)
  end)

  it("refuses a cancelled run", function()
    provider = function(ctx) return ctx.await(function() end) end
    state.append_text(buf, "ordinary request")
    loop.start(buf)
    loop.stop(buf)
    check(loop.running(buf) and refusal({ steering.goal_attachable(buf) }, "no active run"))
    check(idle())
  end)

  it("refuses a run that has ended", function()
    registry.define({ name = "hook.on_run_end.goal_probe", kind = "hook", source = [[return function(ctx)
      _G.goal_attach.ended = { require("straps.steering").goal_attachable(ctx.bufnr) }
      _G.goal_attach.running = require("straps.loop").running(ctx.bufnr)
    end]] }, { scope = buf })
    attach_first()
    check(run() and vim.deep_equal(claims, { "claim 2" }))
    check(_G.goal_attach.running == true and refusal(_G.goal_attach.ended, "no active run"))
  end)
end)

teardown(function()
  vim.fn.delete(tmp, "rf")
  print("GOAL_ASSERTIONS=" .. count)
end)
