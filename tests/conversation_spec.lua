local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.runtimepath:prepend(root)
vim.env.ANTHROPIC_API_KEY = "synthetic-key"
require("straps").setup({
  session_dir = vim.fn.tempname(), render = false, blank_nudge_limit = 0, provider = "anthropic", model = "conversation-fixture",
  models = { { id = "conversation-fixture", context = 128000, max_output = 4096 } }, max_tokens = 4096,
})
local state, loop = require("straps.state"), require("straps.loop")
local registry, steering = require("straps.registry"), require("straps.steering")
local relay = require("straps.relay")
local call, message = registry.call, relay.message
local test = it or function(_, run) run() end

local function check(name, actual, expected)
  local function compare(value)
    assert(vim.deep_equal(actual, value), name .. ": " .. vim.inspect(actual))
  end
  compare(expected)
  if vim.env.STRAPS_CONVERSATION_COUNTERFACTUAL then
    local ok, err = pcall(compare, { wrong = name })
    if ok or not tostring(err):find(name .. ":", 1, true) then error("missed counterfactual: " .. name) end
    print("counterfactual fired: " .. name)
  end
end

local function exercise(run)
  local buf, events = state.new_session(), {}
  relay.message = function(b, role, text) events[#events + 1] = { b, role, text } end
  local ok, err = pcall(run, buf, events)
  registry.call, relay.message = call, message
  vim.api.nvim_buf_delete(buf, { force = true })
  if not ok then error(err) end
end

local function provider(handler)
  registry.call = function(name, req, ctx, ...)
    if name ~= "fn.provider" or ctx.context_prepare then return call(name, req, ctx, ...) end
    return handler(ctx)
  end
end

local function finish(buf)
  if not vim.wait(3000, function() return not loop.running(buf) end) then error("run timed out") end
end

test("relays the instruction without attached data and each assistant item once", function()
  exercise(function(buf, events)
    state.seed_user(buf, "question\n\nprivate attachment", "question")
    provider(function(ctx)
      ctx.emit({ type = "text_delta", output_index = 0, text = "start" })
      ctx.emit({ type = "text_delta", output_index = 1, text = "unmatched" })
      return { stop_reason = "end_turn", content = {
        { type = "text", output_index = 0, text = "started" }, { type = "text", output_index = 2, text = "final" },
      } }
    end)
    steering.send(buf)
    finish(buf)
    check("submission", events, {
      { buf, "user", "question" }, { buf, "assistant", "started" }, { buf, "assistant", "final" }, { buf, "assistant", "unmatched" },
    })
  end)
end)

test("relays a partial cancellation once without copying transcript history", function()
  exercise(function(buf, events)
    state.seed_user(buf, "history")
    provider(function(ctx)
      ctx.emit({ type = "text_delta", text = "partial" })
      local deadline = vim.uv.hrtime() + 2e9
      repeat
        ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
      until state.transcript_lines(buf)[#state.transcript_lines(buf)] == "partial" or vim.uv.hrtime() >= deadline
      loop.stop(buf)
      return { stop_reason = "cancelled" }
    end)
    loop.start(buf)
    finish(buf)
    check("cancel", events, { { buf, "assistant", "partial" } })
  end)
end)

test("preserves child grants and omits both idle and running phone messages", function()
  exercise(function(buf, events)
    local parent = state.new_session()
    registry.ensure_scope(parent)
    registry.ensure_scope(buf, parent)
    vim.b[buf].straps_parent = parent
    registry.grant(buf, "spawn:gated")
    local grants, results, turns = registry.granted(buf), {}, 0
    local function report(status) results[#results + 1] = status end
    local agent = state.agent_message("sender", parent, "follow up")
    provider(function()
      turns = turns + 1
      if turns == 1 then
        steering.deliver(buf, "phone steering", report)
        loop.steer(buf, "local steering", { quiet = true })
        loop.steer(buf, agent, { source = "agent", quiet = true })
        loop.steer(buf, "notice", { source = "harness", quiet = true })
      end
      return { stop_reason = "end_turn", content = { { type = "text", text = "answer " .. turns } } }
    end)
    steering.deliver(buf, "phone start", report)
    finish(buf)
    table.sort(results)
    check("phone", results, { "started", "steered" })
    check("grants", registry.granted(buf), grants)
    check("parent", registry.scope_parent(buf), parent)
    check("steering", events, {
      { buf, "assistant", "answer 1" }, { buf, "user", "local steering" }, { buf, "agent", agent }, { buf, "assistant", "answer 2" },
    })
    vim.api.nvim_buf_delete(parent, { force = true })
  end)
end)
