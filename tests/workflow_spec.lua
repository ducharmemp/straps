local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local tmp = vim.fn.tempname()
vim.env.XDG_CONFIG_HOME = tmp .. "/config"
vim.env.XDG_DATA_HOME = tmp .. "/data"
vim.env.XDG_STATE_HOME = tmp .. "/state"
require("straps").setup({ provider = "anthropic", model = "fixture", session_dir = tmp .. "/sessions",
  models = { { id = "fixture" } }, max_spawn_depth = 2, spawn_notify = false })
require("straps.delegation").resolve_route = function()
  return { provider = "anthropic", base = "https://anthropic.invalid", endpoint = "https://anthropic.invalid/v1",
    auth = "none", definitions = {}, transport = { curl = { "/stub/curl", 0, 0, 0, 0, 0 } } }
end
local state = require("straps.state")
local registry = require("straps.registry")
local loop = require("straps.loop")
local dock = require("straps.dock")
local journals = vim.fn.stdpath("state") .. "/straps/workflows/"
local parent, requests, child, answer, pending, prompts, checks, path, held
local confirm, choose, stop = dock.confirm, vim.fn.confirm, loop.stop
local schema = { type = "object", required = { "count" }, properties = { count = { type = "integer" } } }

local function call(name, input)
  return { type = "tool_use", name = name, input = input }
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

local function offered(b, name)
  for _, tool in ipairs(requests[b][1].tools) do
    if tool.name == name then return tool.input_schema end
  end
end

_G.workflow_provider = function(req, ctx)
  local b = ctx.bufnr
  requests[b] = requests[b] or {}
  local turn = #requests[b] + 1
  requests[b][turn] = req
  local action
  if b == parent then
    action, pending = pending, nil
  else
    child = b
    action = answer(vim.b[b].straps_task, turn, ctx)
  end
  if action then action.id = "action_" .. b .. "_" .. turn end
  return { content = { action or { type = "text", text = "done" } }, stop_reason = action and "tool_use" or "end_turn",
    usage = { input_tokens = 7, output_tokens = 3 } }
end

_G.workflow_check = function(ctx)
  checks[#checks + 1] = ctx.bufnr
  if path and vim.fn.readfile(path)[1] ~= "changed" then error("wrong file contents") end
  return "verified"
end

local function wait_for(predicate)
  assert.is_true(vim.wait(6000, predicate, 5), "workflow fixture timed out")
end

local function input(source, overrides)
  return vim.tbl_extend("force", { source = source, args = { schema = schema }, models = { "fixture" }, allow = {}, max_tokens = 1000 },
    overrides or {})
end

local function start(options)
  pending = call("workflow", options)
  state.append_text(parent, "run the workflow")
  loop.start(parent)
end

local function run(options, failure)
  start(options)
  wait_for(function() return not loop.running(parent) end)
  local reply = result(parent)
  assert.equals(failure ~= nil, reply.is_error == true, reply.content)
  if failure then
    assert.matches(failure, reply.content)
  else
    return vim.json.decode(reply.content)
  end
end

local function finish()
  return call("finish", { count = 3 })
end

local typed = [[return step.spawn("count", { task = "count", tools = { "read_file" }, returns = args.schema })]]
local parallel = [[
  return step.each("jobs", { { id = "left" }, { id = "right" } }, function(item)
    return step.spawn(item.id, { task = item.id, allow = { "edit" } })
  end)
]]
local write = [[
  local answer = step.spawn("write", { task = "write", timeout_ms = 500, allow = { "edit" }, returns = args.schema })
  return { answer = answer, check = step.check("verify", { tool = "workflow_verify" }) }
]]

local function failed_write(id)
  for _, line in ipairs(vim.fn.readfile(journals .. id .. "/journal.jsonl")) do
    local row = vim.json.decode(line)
    if row.name == "write" and row.status == "failed" then return row end
  end
end

local function new_id()
  local before = vim.fn.glob(journals .. "*", false, true)
  return function()
    for _, dir in ipairs(vim.fn.glob(journals .. "*", false, true)) do
      if not vim.tbl_contains(before, dir) then return vim.fn.fnamemodify(dir, ":t") end
    end
  end
end

local function pause(ctx)
  ctx.await(function(resolve)
    held[ctx.bufnr] = resolve
    ctx.on_cancel(resolve)
  end)
  held[ctx.bufnr] = nil
end

describe("workflow children", function()
  before_each(function()
    requests, held, prompts, checks = {}, {}, {}, {}
    path, child, answer = nil, nil, function() end
    dock.confirm = function() return 1 end
    vim.fn.confirm = function(text)
      prompts[#prompts + 1] = text
      return text:match("^Rerun") and 1 or 2
    end
    registry.define({ name = "fn.provider", kind = "fn", source = [[return function(...) return _G.workflow_provider(...) end]] })
    registry.define({ name = "tool.workflow_verify", kind = "tool", capability = "read", doc = "Verify the file",
      input_schema = { type = "object", properties = {} }, source = [[return function(_, ctx) return _G.workflow_check(ctx) end]] })
    parent = state.new_session()
    registry.grant(parent, "cap:spawn")
    registry.grant(parent, "cap:lua")
  end)

  after_each(function()
    dock.confirm, vim.fn.confirm, loop.stop = confirm, choose, stop
    for _, b in ipairs(loop.running_sessions()) do loop.stop(b) end
    for _, release in pairs(held) do release() end
    wait_for(function() return #loop.running_sessions() == 0 end)
  end)

  it("offers finish to the filtered child alone and accepts its answer without another turn", function()
    answer = finish
    assert.same({ count = 3 }, run(input(typed)).result)
    assert.same(schema, offered(child, "finish"))
    assert.is_nil(offered(parent, "finish"))
    assert.equals(1, #requests[child])
    assert.same({ ["spawn:gated"] = true }, registry.granted(child))
  end)

  it("names the wrong field before accepting the correction", function()
    answer = function(_, turn)
      if turn == 1 then return call("finish", { count = "three" }) end
      return finish()
    end
    assert.same({ count = 3 }, run(input(typed)).result)
    local messages = requests[child][2].messages
    local failure = messages[#messages].content[1]
    assert.is_true(failure.is_error)
    assert.matches("count", failure.content)
  end)

  it("asks once for finish and fails after a second plain answer", function()
    assert.equals("error", run(input(typed)).result.status)
    assert.equals(2, #requests[child])
    local messages = requests[child][2].messages
    assert.matches("Call finish", vim.inspect(messages[#messages]))
  end)

  it("starts both writers before either finishes", function()
    answer = function(task, turn, ctx)
      if turn == 1 then return call("write_file", { path = tmp .. "/" .. task, content = task }) end
      pause(ctx)
    end
    start(input(parallel, { allow = { "edit" } }))
    wait_for(function() return vim.tbl_count(held) == 2 end)
    for _, task in ipairs({ "left", "right" }) do assert.equals(task, vim.fn.readfile(tmp .. "/" .. task)[1]) end
    for _, release in pairs(held) do release() end
    wait_for(function() return not loop.running(parent) end)
    assert.is_not_true(result(parent).is_error)
  end)

  it("stops both children on cancellation and resumes the journal", function()
    local id = new_id()
    answer = function(_, _, ctx) pause(ctx) end
    local options = input(parallel, { allow = { "edit" } })
    start(options)
    wait_for(function() return vim.tbl_count(held) == 2 end)
    loop.stop(parent)
    wait_for(function() return #loop.running_sessions() == 0 end)
    options.resume = id()
    assert.is_string(options.resume)
    local tasks = {}
    answer = function(task) tasks[task] = true end
    assert.equals(options.resume, run(options).id)
    assert.same({ left = true, right = true }, tasks)
  end)

  for _, reason in ipairs({ "error", "timeout" }) do
    it("checks the file after a writer stops with " .. reason .. " and asks before repeating the write", function()
      path = vim.fn.tempname()
      local id, at_stop = new_id()
      loop.stop = function(b, ...)
        if b == child and at_stop == nil then at_stop = failed_write(id()) or false end
        return stop(b, ...)
      end
      answer = function(_, turn, ctx)
        if turn == 1 then return call("write_file", { path = path, content = "changed" }) end
        if reason == "error" then error("provider failed", 0) end
        pause(ctx)
      end
      local options = input(write, { allow = { "edit" } })
      local out = run(options)
      assert.equals(reason, out.result.answer.status)
      assert.equals("passed", out.result.check.status)
      assert.matches("verified", out.result.check.text)
      assert.same({ parent }, checks)
      assert.equals(2, #requests[child])
      assert.is_table(failed_write(out.id))
      if reason == "timeout" then
        assert.is_table(at_stop)
        assert.equals("timeout", at_stop.reason)
      end
      options.resume, answer = out.id, finish
      assert.same({ count = 3 }, run(options).result.answer)
      assert.is_truthy(prompts[#prompts]:find(path, 1, true))
    end)
  end

  it("ends without checking while a writer ignores stop", function()
    local now, elapsed = vim.uv.now, 0
    finally(function() vim.uv.now = now end)
    loop.stop = function(b, ...)
      if b ~= child then return stop(b, ...) end
      vim.uv.now = function() elapsed = elapsed + 1000; return now() + elapsed end
    end
    answer = function(_, _, ctx) pause(ctx) end
    run(input(write, { allow = { "edit" } }), "failed to stop")
    assert.is_true(elapsed >= 10000)
    assert.is_true(loop.running(child))
    assert.same({}, checks)
  end)

  for _, grant in ipairs({ "lua", "workflow" }) do
    it("refuses a gated caller with " .. grant, function()
      answer = function(_, turn)
        if turn == 1 then return call("workflow", input("return 42")) end
      end
      local source = [[return step.spawn("try", { task = "try", allow = args.grants })]]
      run(input(source, { allow = { grant }, args = { grants = { grant } } }))
      assert.is_true(result(child).is_error)
      assert.matches("gated", result(child).content)
      assert.equals(1, #prompts)
    end)
  end

  it("lets a child check its own child while the workflow waits", function()
    local worker
    answer = function(task, turn, ctx)
      if task ~= "worker" then return end
      worker = ctx.bufnr
      if turn == 1 then return call("spawn", { task = "grandchild", allow = {} }) end
      if turn == 2 then
        local buffer = tonumber(result(worker).content:match("buffer (%d+)"))
        return call("spawn_wait", { buffers = { buffer }, check = "workflow_verify" })
      end
    end
    local source = [[return step.spawn("worker", { task = "worker", allow = { "spawn" } })]]
    run(input(source, { allow = { "spawn" } }))
    assert.matches("check workflow_verify: passed", result(worker).content)
    assert.same({ worker }, checks)
  end)

  for _, case in ipairs({
    { "spawn", [[task = "try", model = "other"]], "undeclared model" },
    { "spawn", [[task = "try", allow = { "exec" }]], "undeclared grant" },
    { "spawn", [[task = "try", check = "workflow_verify"]], "use step.check" },
    { "fanout", [[instruction = "try"]], "undeclared grant: edit" },
    { "fanout", [[instruction = "try", check = "workflow_verify"]], "use step.check" },
  }) do
    it("rejects " .. case[1] .. " with " .. case[2], function()
      run(input('return step.' .. case[1] .. '("try", { ' .. case[2] .. ' })'), case[3])
      assert.is_nil(child)
    end)
  end

  it("stops before the next step at the reported token limit", function()
    local tasks = {}
    answer = function(task) tasks[#tasks + 1] = task end
    run(input([[
      step.spawn("first", { task = "first" })
      return step.spawn("second", { task = "second" })
    ]], { max_tokens = 10 }), "max_tokens")
    assert.same({ "first" }, tasks)
  end)
end)

dofile("tests/workflow_replay.lua")(describe, it, before_each, after_each, assert)
dofile("tests/workflow_script.lua")(describe, it, assert)
dofile("tests/workflow_fanout.lua")(describe, it, before_each, after_each, assert)
