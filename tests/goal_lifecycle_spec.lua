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

describe("goal runs", function()
  before_each(function()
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
  end)

  after_each(function()
    registry.call, rollover.prepare = call, prepare
    if loop.running(buf) then loop.stop(buf); idle() end
    api.nvim_buf_delete(buf, { force = true })
  end)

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

teardown(function()
  vim.fn.delete(tmp, "rf")
  print("GOAL_ASSERTIONS=" .. count)
end)
