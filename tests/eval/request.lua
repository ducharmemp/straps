local here = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
local root = vim.fn.fnamemodify(here, ":h:h:h")
local M = {}
local outcomes = { "correct", "wrong", "invalid" }

local function read(path)
  return table.concat(vim.fn.readfile(path, "b"), "\n")
end

local function save(path, data, flags)
  assert(vim.fn.writefile({ vim.json.encode(data) }, path, flags or "") == 0, "Cannot write " .. path)
end

local function check_case(c)
  local schema = require("straps.schema")
  assert(type(c.instruction) == "string" and c.instruction:find("%S"), "Missing instruction")
  assert(c.input ~= nil and c.input ~= vim.NIL, "Missing input")
  assert(c.split == "tune" or c.split == "held_out", "Unknown split")
  assert(schema.check(c.schema))
  local props = c.schema.properties
  assert(c.schema.type == "object" and schema.is_object(props), "Expected an object schema with properties")
  assert(schema.is_object(c.expected) and next(c.expected), "Missing expected values")
  local sample = {}
  for field, allowed in pairs(c.expected) do
    assert(props[field] and schema.is_list(allowed) and #allowed > 0, "Invalid expected values for " .. field)
    for _, value in ipairs(allowed) do
      assert(type(value) == "string" and schema.validate(props[field], value, field), "Invalid expected value for " .. field)
    end
    sample[field] = allowed[1]
  end
  for field in pairs(props) do assert(sample[field], "Missing expected value for " .. field) end
  assert(schema.validate(c.schema, sample, "$"))
end

function M.load_case(path)
  local ok, result = pcall(function()
    local c = vim.json.decode(read(path))
    check_case(c)
    c.id = vim.fn.fnamemodify(path, ":t:r")
    c.type = c.id:match("^(%a+)%-")
    return c
  end)
  if not ok then error(path .. ": " .. tostring(result), 0) end
  return result
end

function M.cases()
  local cases = {}
  for _, kind in ipairs({ "log", "grep", "quote" }) do
    for i = 1, 20 do
      cases[#cases + 1] = M.load_case((root .. "/tests/eval/request/%s-%02d.json"):format(kind, i))
    end
  end
  return cases
end

function M.plan(cases, models)
  assert(vim.islist(models) and #models > 0, "List at least one model")
  local plan = {}
  for index, model in ipairs(models) do
    for _, c in ipairs(cases) do
      local opts = { provider = model.provider, model = model.model, effort = model.effort,
        instruction = c.instruction, input = c.input, schema = c.schema }
      for attempt = 1, 3 do
        plan[#plan + 1] = { id = ("%d:%s:%d"):format(index, c.id, attempt), case = c.id, attempt = attempt,
          type = c.type, split = c.split, provider = model.provider, model = model.model, effort = model.effort,
          request = opts, expected = c.expected }
      end
    end
  end
  return plan
end

function M.score(c, reply)
  if not reply.ok or type(reply.value) ~= "table" then return "invalid" end
  if vim.tbl_count(reply.value) ~= vim.tbl_count(c.expected) then return "invalid" end
  for field in pairs(c.expected) do
    if reply.value[field] == nil then return "invalid" end
  end
  for field, allowed in pairs(c.expected) do
    if not vim.tbl_contains(allowed, reply.value[field]) then return "wrong" end
  end
  return "correct"
end

local function group_for(report, groups, item)
  local key = vim.json.encode({ item.provider, item.model, item.effort or "", item.type, item.split })
  if not groups[key] then
    local group = { provider = item.provider, model = item.model, effort = item.effort, type = item.type, split = item.split,
      correct = 0, wrong = 0, invalid = 0, failed = 0, cut_off = 0, completed = 0, missing = 0, times = {},
      input_tokens = 0, output_tokens = 0, unknown_usage = 0 }
    groups[key] = group
    report.groups[#report.groups + 1] = group
  end
  return groups[key]
end

local function count(group, row)
  group.completed = group.completed + 1
  group.missing = group.missing - 1
  group[row.outcome] = group[row.outcome] + 1
  if row.kind == "failed" or row.kind == "cut_off" then group[row.kind] = group[row.kind] + 1 end
  group.times[#group.times + 1] = row.ms
  local usage = row.usage
  if type(usage) == "table" and type(usage.input) == "number" and type(usage.output) == "number" then
    group.input_tokens = group.input_tokens + usage.input
    group.output_tokens = group.output_tokens + usage.output
  else
    group.unknown_usage = group.unknown_usage + 1
  end
end

local function summarize(group)
  local times, n = group.times, group.completed
  group.times = nil
  table.sort(times)
  group.median_ms = n > 0 and (times[math.ceil(n / 2)] + times[math.floor(n / 2) + 1]) / 2 or vim.NIL
  for _, outcome in ipairs(outcomes) do
    group[outcome .. "_percent"] = n > 0 and 100 * group[outcome] / n or vim.NIL
  end
end

function M.report(out)
  local plan = vim.json.decode(read(out .. "/plan.json"))
  local report = { planned = #plan, completed = 0, groups = {}, ignored = 0 }
  local pending, groups = {}, {}
  for _, item in ipairs(plan) do
    assert(not pending[item.id], "Duplicate attempt in plan")
    local group = group_for(report, groups, item)
    pending[item.id] = group
    group.missing = group.missing + 1
  end
  local path = out .. "/attempts.jsonl"
  local rows = vim.fn.filereadable(path) == 1 and read(path) or ""
  for line in rows:gmatch("([^\n]*)\n") do
    local row = vim.json.decode(line)
    local group = assert(pending[row.id], "Unknown or duplicate attempt: " .. tostring(row.id))
    assert(vim.tbl_contains(outcomes, row.outcome) and type(row.ms) == "number" and row.ms >= 0, "Invalid row: " .. row.id)
    pending[row.id] = nil
    count(group, row)
    report.completed = report.completed + 1
  end
  if rows ~= "" and rows:sub(-1) ~= "\n" then report.ignored = report.ignored + 1 end
  report.missing = #plan - report.completed
  for _, group in ipairs(report.groups) do summarize(group) end
  return report
end

local function execute(out, plan, ctx)
  local infer = require("straps.infer")
  save(out .. "/plan.json", plan)
  for _, item in ipairs(plan) do
    assert(not ctx.cancelled(), "Request interrupted")
    local approval = assert(infer.approve(ctx, item.request), "Model request denied")
    local start = vim.uv.hrtime()
    local reply = assert(infer.send(approval, item.request), "Request interrupted")
    local ms = (vim.uv.hrtime() - start) / 1e6
    save(out .. "/attempts.jsonl", { id = item.id, outcome = M.score(item, reply), ms = ms,
      usage = reply.usage, status = reply.status, kind = reply.kind }, "a")
  end
  local report = M.report(out)
  save(out .. "/report.json", report)
  return report
end

local function self_test()
  local c = { expected = { answer = { "none" } } }
  assert(M.score(c, { ok = true, value = { answer = "yes" } }) == "wrong", "Wrong value")
  assert(M.score(c, { ok = true, value = vim.empty_dict() }) == "invalid", "Missing field")
  assert(M.score(c, { ok = false, kind = "invalid" }) == "invalid", "Invalid reply")
  assert(M.score(c, { ok = true, value = { answer = "none" } }) == "correct", "Correct none")
  return "self-test passed"
end

local function run_models(path)
  local run = vim.json.decode(read(path))
  assert(type(run) == "table" and vim.tbl_count(run) == 1 and vim.islist(run.models), "Expected a models array")
  local seen = {}
  for _, m in ipairs(run.models) do
    assert(type(m) == "table" and vim.tbl_contains({ "anthropic", "openai", "llamacpp" }, m.provider), "Unknown provider")
    assert(type(m.model) == "string" and m.model ~= "" and not m.model:find("[%s%c]"), "Invalid model")
    assert(m.effort == nil or (type(m.effort) == "string" and m.effort:find("%S")), "Invalid effort")
    assert(vim.tbl_count(m) == (m.effort and 3 or 2), "Unknown model option")
    local key = vim.json.encode({ m.provider, m.model, m.effort })
    assert(not seen[key], "Duplicate model")
    seen[key] = true
  end
  return run.models
end

function M.run(ctx, args)
  if #args == 1 and args[1] == "--self-test" then return self_test() end
  if #args == 2 and args[1] == "--report" and args[2]:sub(1, 2) ~= "--" then return vim.json.encode(M.report(args[2])) end
  local usage = "Use --self-test, --dry-run --out DIR, --report DIR or --live --run FILE --out DIR"
  local live = args[1] == "--live"
  assert(live or args[1] == "--dry-run", usage)
  if live then assert(vim.env.STRAPS_REQUEST_EVAL_LIVE == "1", "Set STRAPS_REQUEST_EVAL_LIVE=1 for live requests") end
  local paths = {}
  for i = 2, #args, 2 do
    local flag, path = args[i], args[i + 1]
    assert(flag == "--out" or (live and flag == "--run"), usage)
    assert(not paths[flag] and path and path:find("%S") and path:sub(1, 2) ~= "--", usage)
    paths[flag] = path
  end
  local out = vim.fn.fnamemodify(assert(paths["--out"], usage), ":p")
  assert(not live or paths["--run"], usage)
  assert(vim.uv.fs_mkdir(out, 448), "Choose a new output directory: " .. out)
  local models = live and run_models(paths["--run"]) or { { provider = "offline", model = "offline" } }
  local plan = M.plan(M.cases(), models)
  if live then return vim.json.encode(execute(out, plan, ctx)) end
  local path = out .. "/plan.json"
  save(path, plan)
  return path
end
return M
