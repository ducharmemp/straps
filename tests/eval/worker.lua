local here = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
local root = vim.fn.fnamemodify(here, ":h:h:h")
local fixtures = root .. "/tests/eval/worker/"
local cases = dofile(fixtures .. "cases.lua")
local modes = { "cheap", "strong" }
local returns = { type = "object", properties = { answer = { type = "string" } }, required = { "answer" }, additionalProperties = false }
local M = {}

local function save(path, data, flags)
  assert(vim.fn.writefile({ vim.json.encode(data) }, path, flags or "") == 0)
end

local function load_json(path)
  return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
end

local function authorize(args)
  local usage = "Use --self-test, --dry-run --out DIR or --live --run FILE --out DIR"
  assert(#args == 5 and args[1] == "--live" and args[2] == "--run" and args[4] == "--out", usage)
  for _, path in ipairs({ args[3], args[5] }) do assert(path:find("%S") and not path:match("^%-%-"), usage) end
  assert(vim.env.STRAPS_REQUEST_EVAL_LIVE == "1", "Set STRAPS_REQUEST_EVAL_LIVE=1 for live workers")
  local run = load_json(args[3])
  assert(type(run) == "table" and vim.tbl_count(run) == 3 and type(run.provider) == "string", "Expected provider, cheap and strong")
  for _, name in ipairs(modes) do
    assert(type(run[name]) == "string" and run[name]:match("^[^%s%c]+$"), "Invalid " .. name .. " model")
  end
  assert(run.cheap ~= run.strong, "Choose distinct models")
  return run
end

local function session(ctx, run)
  local parent = ctx and ctx.bufnr
  assert(type(parent) == "number" and parent > 0 and vim.api.nvim_buf_is_loaded(parent) and vim.b[parent].straps_session
    and not vim.b[parent].straps_parent and not require("straps.registry").scope_parent(parent), "Use a parentless Straps session")
  assert(require("straps.provider").resolve_provider(parent, require("straps").config) == run.provider,
    "Choose the session provider")
  assert(not ctx.cancelled(), "Worker evaluation cancelled")
end

local function grade(case, value)
  if not value or type(value.answer) ~= "string" then return "error" end
  return value.answer == case.expected and "passed" or "failed"
end

function M.attempt(ctx, run, case, mode)
  session(ctx, run)
  local loop, delegation = require("straps.loop"), require("straps.delegation")
  local observe, finish = require("straps.workflow_observe"), require("straps.workflow_finish")
  local row = { id = case.id, mode = mode, provider = run.provider, status = "error", tokens = vim.empty_dict() }
  local state = { evaluation = true, returns = vim.deepcopy(returns) }
  local child, closing
  local function release()
    if loop.running(child) then return vim.defer_fn(release, 50) end
    observe.detach(child)
    finish.clear(child)
  end
  local function cancel()
    if closing or not child then return end
    closing = true
    pcall(loop.stop, child)
    vim.schedule(release)
  end
  function state.child(buf)
    child = buf
    vim.b[child].straps_max_turns = case.max_turns
    observe.attach(child, state)
  end
  function state.usage(_, model, input, output)
    local tokens = row.tokens[model] or { input = 0, output = 0 }
    tokens.input, tokens.output = tokens.input + input, tokens.output + output
    row.tokens[model] = tokens
  end
  function state.stopped(buf, reason)
    if buf ~= child then return end
    row.reason = reason
    if not vim.api.nvim_buf_is_valid(buf) then return end
    vim.uv.update_time()
    local vars = vim.b[buf]
    if vim.uv.now() - vars.straps_spawn_started_ms >= vars.straps_spawn_timeout_ms then state.timeout() end
  end
  function state.timeout() row.status = "timeout" end
  local start = vim.uv.hrtime()
  local unregister = ctx.on_cancel(cancel, true)
  local ok, err = pcall(function()
    local call = vim.tbl_extend("force", ctx, { workflow = state })
    loop.workflow_call("spawn", {
      task = case.task, readonly = true, tools = { "finish" }, timeout_ms = case.timeout_ms, provider = run.provider,
      model = assert(run[mode], "Unknown worker mode"),
    }, call)
    assert(child, "Worker did not start")
    local result = delegation.wait(call, { child }, { check = true, workflow = true, on_timeout = state.timeout })
    assert(not result.stop_pending and not result.early and not loop.running(child), "Worker failed to stop")
    local stopped = assert(result.children[1])
    row.reason = row.reason or stopped.reason
    if row.status == "timeout" or row.reason == "timeout" then
      row.status = "timeout"
    elseif row.reason == "ok" and stopped.status == "finished" then
      row.check = grade(case, finish.result(child))
      row.status = row.check
    end
  end)
  if unregister then unregister() end
  if child and not closing then
    if loop.running(child) then cancel() else release() end
  end
  assert(not ctx.cancelled(), "Worker evaluation cancelled")
  assert(not closing, "Worker failed to stop")
  if not child then error(err, 0) end
  if not ok then row.status = "error" end
  row.elapsed_ms = (vim.uv.hrtime() - start) / 1e6
  return row
end

function M.report(rows)
  local report = {}
  for _, row in ipairs(rows) do
    local group = report[row.mode] or { count = 0, passed = 0, failed = 0, error = 0, timeout = 0, tokens = vim.empty_dict(), elapsed_ms = 0 }
    report[row.mode] = group
    group.count, group[row.status] = group.count + 1, group[row.status] + 1
    group.elapsed_ms = group.elapsed_ms + row.elapsed_ms
    for model, usage in pairs(row.tokens) do
      local total = group.tokens[model] or { input = 0, output = 0 }
      total.input, total.output = total.input + usage.input, total.output + usage.output
      group.tokens[model] = total
    end
  end
  return report
end

function M.run(ctx, args)
  if #args == 1 and args[1] == "--self-test" then
    assert(#cases == 15)
    for _, case in ipairs(cases) do
      assert(grade(case, { answer = case.expected }) == "passed")
      assert(grade(case, { answer = "wrong" }) == "failed")
      assert(grade(case, nil) == "error")
    end
    return true
  end
  if #args == 3 and args[1] == "--dry-run" and args[2] == "--out" then
    local plan = { cases = cases, modes = modes }
    vim.fn.mkdir(args[3], "p")
    save(args[3] .. "/plan.json", plan)
    return plan
  end
  local run = authorize(args)
  session(ctx, run)
  local out = vim.fn.fnamemodify(args[5], ":p")
  vim.fn.mkdir(out, "p")
  assert(#vim.fn.readdir(out) == 0, "Choose an empty output directory")
  save(out .. "/run.json", run)
  local rows = {}
  for _, case in ipairs(cases) do
    for _, mode in ipairs(modes) do
      local row = M.attempt(ctx, run, case, mode)
      rows[#rows + 1] = row
      save(out .. "/attempts.jsonl", row, "a")
    end
  end
  local report = M.report(rows)
  save(out .. "/report.json", report)
  return report
end

return M
