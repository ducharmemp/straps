local root = vim.fn.getcwd()
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local tmp = vim.fn.tempname()
vim.env.XDG_CONFIG_HOME, vim.env.XDG_DATA_HOME, vim.env.XDG_STATE_HOME = tmp .. "/config", tmp .. "/data", tmp .. "/state"
local cfg = require("straps").setup({ provider = "anthropic", model = "cheap", session_dir = tmp .. "/sessions",
  models = { { id = "cheap" }, { id = "strong" } }, max_spawn_depth = 2, spawn_notify = false, run_records = false }).config
require("straps.delegation").resolve_route = function()
  return { provider = "anthropic", base = "https://anthropic.invalid", endpoint = "https://anthropic.invalid/v1",
    auth = "none", definitions = {}, transport = { curl = { "/stub/curl", 0, 0, 0, 0, 0 } } }
end
local state = require("straps.state")
local registry = require("straps.registry")
local loop = require("straps.loop")
local finish = require("straps.workflow_finish")
local observe = require("straps.workflow_observe")
local fixtures = root .. "/tests/eval/worker/"
local cases = dofile(fixtures .. "cases.lua")
local runner = dofile("tests/eval/worker.lua")
local parent, children, answer, pending, args, dir, env, system

local function snapshot()
  local files = {}
  for _, name in ipairs(vim.fn.readdir(fixtures)) do
    files[name] = vim.fn.readfile(fixtures .. name, "b")
  end
  return files
end

local function result(b)
  local found
  for _, message in ipairs(state.parse(b).messages) do
    for _, part in ipairs(message.content) do
      if part.type == "tool_result" then found = part end
    end
  end
  return found
end

local function call(name, input)
  return { type = "tool_use", name = name, input = input }
end

_G.worker_provider = function(req, ctx)
  local b, action = ctx.bufnr
  if b == parent then
    action, pending = pending, nil
  else
    local tools = {}
    for _, tool in ipairs(req.tools) do tools[tool.name] = tool.input_schema end
    local child = children[b] or { task = state.parse(b).messages[1].content[1].text, tools = tools, models = {} }
    children[b] = child
    table.insert(child.models, vim.b[b].straps_model)
    action = answer(child, ctx)
  end
  if action then action.id = "action_" .. b .. "_" .. (children[b] and #children[b].models or 1) end
  return { content = { action or { type = "text", text = "done" } }, stop_reason = action and "tool_use" or "end_turn",
    usage = { input_tokens = 7, output_tokens = 3 } }
end

local function start(argv)
  pending = call("worker_trial", { args = argv })
  state.append_text(parent, "run worker evaluation")
  loop.start(parent)
end

local function wait_for(predicate)
  assert.is_true(vim.wait(15000, predicate, 5), "worker test timed out")
end

local function run(argv)
  start(argv)
  wait_for(function() return not loop.running(parent) end)
  return result(parent)
end

before_each(function()
  dir, children, env, system = vim.fn.tempname(), {}, vim.fn.environ(), vim.system
  vim.fn.mkdir(dir)
  args = { "--live", "--run", dir .. "/run.json", "--out", dir .. "/out" }
  vim.fn.writefile({ '{"provider":"anthropic","cheap":"cheap","strong":"strong"}' }, args[3])
  vim.env.STRAPS_REQUEST_EVAL_LIVE, vim.env.ANTHROPIC_API_KEY = "1", "offline"
  vim.system = function() error("unexpected subprocess") end
  registry.define({ name = "fn.provider", kind = "fn", source = [[return function(...) return _G.worker_provider(...) end]] })
  registry.define({ name = "tool.worker_trial", kind = "tool", capability = "lua", doc = "Compare workers",
    input_schema = { type = "object", properties = { args = { type = "array", items = { type = "string" } } } },
    source = [[return function(input, ctx) return _G.worker_trial(ctx, input.args) end]] })
  _G.worker_trial = runner.run
  parent = state.new_session()
  registry.grant(parent, "cap:lua")
  registry.grant(parent, "cap:spawn")
end)

after_each(function()
  for _, b in ipairs(loop.running_sessions()) do loop.stop(b) end
  vim.system = system
  vim.env.STRAPS_REQUEST_EVAL_LIVE, vim.env.ANTHROPIC_API_KEY = env.STRAPS_REQUEST_EVAL_LIVE, env.ANTHROPIC_API_KEY
  vim.fn.delete(dir, "rf")
end)

it("requires the live arguments and opt-in before starting any workers", function()
  assert.matches("%-%-live", run({ "--run", args[3], "--out", args[5] }).content)
  vim.env.STRAPS_REQUEST_EVAL_LIVE = nil
  assert.matches("STRAPS_REQUEST_EVAL_LIVE", run(args).content)
  assert.same({}, children)
  assert.equals(0, vim.fn.isdirectory(args[5]))
end)

it("aborts the trial on the first denied spawn", function()
  local confirm, requests = registry.call, 0
  registry.call = function(name, tool, ...)
    if name == "hook.confirm" and tool == "spawn" then
      requests = requests + 1
      return false, "spawn denied"
    end
    return confirm(name, tool, ...)
  end
  local ok, reply = pcall(run, args)
  registry.call = confirm
  assert.equals(1, requests)
  assert.is_true(ok and reply.is_error)
  assert.matches("spawn denied", reply.content)
  assert.equals(0, vim.fn.filereadable(args[5] .. "/attempts.jsonl"))
end)
local function pause(ctx)
  ctx.await(function(resolve) ctx.on_cancel(resolve) end)
end

it("stops the active worker and removes its observer and finish tool on cancellation", function()
  answer = function(_, ctx) pause(ctx) end
  start(args)
  wait_for(function() return next(children) ~= nil end)
  local child = next(children)
  assert.is_true(finish.owns(child))
  loop.stop(parent)
  wait_for(function() return #loop.running_sessions() == 0 end)
  assert.equals(1, vim.tbl_count(children))
  assert.is_false(finish.owns(child))
  assert.is_nil(observe.find(child))
end)

local function attempt(mode, overrides, respond)
  local case = vim.tbl_extend("force", cases[1], overrides)
  answer = respond
  _G.worker_trial = function(ctx)
    return runner.attempt(ctx, { provider = "anthropic", cheap = "cheap", strong = "strong" }, case, mode)
  end
  local reply = run(args)
  assert.is_not_true(reply.is_error, reply.content)
  return vim.json.decode(reply.content)
end

it("9 denies an unadvertised read and accepts only the typed answer", function()
  local denied
  local row = attempt("cheap", {}, function(child, ctx)
    if #child.models == 1 then return call("read_file", { path = fixtures .. "imports.txt" }) end
    denied = result(ctx.bufnr)
    return call("finish", { answer = cases[1].expected })
  end)
  local child = children[next(children)]
  assert.same({ "finish" }, vim.tbl_keys(child.tools))
  assert.equals("string", child.tools.finish.properties.answer.type)
  assert.matches("import React from 'react'", child.task)
  assert.is_true(denied.is_error)
  assert.matches("worker evaluation: read_file is not allowed", denied.content)
  assert.equals("passed", row.status)
  assert.same({ input = 14, output = 6 }, row.tokens.cheap)
end)

it("9 distinguishes a wrong answer from a timeout", function()
  local wrong = attempt("cheap", {}, function() return call("finish", { answer = "wrong" }) end)
  local timeout = attempt("cheap", { timeout_ms = 300 }, function(_, ctx) pause(ctx) end)
  assert.equals("failed", wrong.status)
  assert.equals("timeout", timeout.status)
  assert.is_true(timeout.elapsed_ms >= 250)
  assert.same({}, loop.running_sessions())
end)

it("counts a correct finish after the deadline but before the next poll as a timeout", function()
  local row = attempt("cheap", { timeout_ms = 500 }, function(_, ctx)
    local child = vim.b[ctx.bufnr]
    child.straps_spawn_started_ms = vim.uv.now() - child.straps_spawn_timeout_ms - 1
    return call("finish", { answer = cases[1].expected })
  end)
  assert.equals("ok", row.reason)
  assert.equals("timeout", row.status)
  assert.is_nil(row.check)
end)

it("9 counts a worker that reaches its turn limit as an error with run records off", function()
  local stopped = attempt("strong", { max_turns = 1 }, function() return call("finish", { answer = 1 }) end)
  assert.is_false(cfg.run_records)
  assert.equals("max_turns", stopped.reason)
  assert.equals("error", stopped.status)
  assert.same({ input = 7, output = 3 }, stopped.tokens.strong)
end)

it("10 compares all 15 fixtures in each mode and preserves the environment and inputs", function()
  local before, cwd, environment = snapshot(), vim.fn.getcwd(), vim.fn.environ()
  answer = function(child)
    for i, case in ipairs(cases) do
      if child.task:find(case.task, 1, true) then
        local wrong = i == 1 and child.models[1] == "cheap"
        return call("finish", { answer = wrong and "wrong" or case.expected })
      end
    end
    error("unexpected worker task")
  end
  local reply = run(args)
  assert.is_not_true(reply.is_error, reply.content)
  local report = vim.json.decode(vim.fn.readfile(args[5] .. "/report.json")[1])
  assert.equals(2, vim.tbl_count(report))
  assert.same({ 14, 1, 15 }, { report.cheap.passed, report.cheap.failed, report.strong.passed })
  assert.equals(30, #vim.fn.readfile(args[5] .. "/attempts.jsonl"))
  assert.same(before, snapshot())
  assert.equals(cwd, vim.fn.getcwd())
  assert.is_true(vim.deep_equal(environment, vim.fn.environ()))
end)
