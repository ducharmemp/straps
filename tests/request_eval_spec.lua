local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local runner = root .. "/tests/eval/request.lua"
vim.opt.rtp:prepend(root)
local eval = dofile(runner)
local models = { { provider = "anthropic", model = "test" } }
local dir, out, run
local ctx, infer, original, live, args

before_each(function()
  original, live = package.loaded["straps.infer"], vim.env.STRAPS_REQUEST_EVAL_LIVE
  vim.env.STRAPS_REQUEST_EVAL_LIVE = nil
  ctx = { cancelled = function() return false end }
  infer = { approve = function() error("unexpected approval") end, send = function() error("unexpected send") end }
  package.loaded["straps.infer"] = infer
  dir = vim.fn.tempname()
  vim.fn.mkdir(dir)
  out, run = dir .. "/out", dir .. "/run.json"
  vim.fn.writefile({ vim.json.encode({ models = models }) }, run)
  args = { "--live", "--run", run, "--out", out }
end)

after_each(function()
  package.loaded["straps.infer"], vim.env.STRAPS_REQUEST_EVAL_LIVE = original, live
  vim.fn.delete(dir, "rf")
end)

local function offline(flags)
  return eval.run(ctx, flags)
end

it("checks wrong values, missing fields, invalid replies and a correct none offline", function()
  assert.matches("self%-test passed", offline({ "--self-test" }))
  local case = { expected = { label = { "none" } }, schema = { type = "object", properties = { label = { type = "string" } },
    required = { "label" }, additionalProperties = false } }
  assert.equals("wrong", eval.score(case, { ok = true, value = { label = "error" } }))
  assert.equals("invalid", eval.score(case, { ok = true, value = vim.empty_dict() }))
  assert.equals("invalid", eval.score(case, { ok = true, value = { other = "none" } }))
  assert.equals("invalid", eval.score(case, { ok = false, kind = "invalid" }))
  assert.equals("correct", eval.score(case, { ok = true, value = { label = "none" } }))
end)

it("plans three requests per case without sending them", function()
  assert.equals(out .. "/plan.json", offline({ "--dry-run", "--out", out }))
  local plan = vim.json.decode(table.concat(vim.fn.readfile(out .. "/plan.json"), "\n"))
  assert.equals(180, #plan)
  local attempts = {}
  for _, entry in ipairs(plan) do
    assert.is_string(entry.request.instruction)
    assert.is_nil(entry.request.expected)
    attempts[entry.case] = attempts[entry.case] or {}
    attempts[entry.case][entry.attempt] = true
  end
  assert.equals(60, vim.tbl_count(attempts))
  for _, seen in pairs(attempts) do assert.same({ true, true, true }, seen) end
  assert.equals(0, vim.fn.filereadable(out .. "/attempts.jsonl"))
end)

it("refuses incomplete live runs, offline run files and reused output directories before sending", function()
  local function refused(flags, enabled, reason)
    vim.env.STRAPS_REQUEST_EVAL_LIVE = enabled and "1" or nil
    local ok, text = pcall(eval.run, ctx, flags)
    assert.is_false(ok)
    assert.matches(reason, text, 1, true)
  end
  refused({ "--live", "--run", run, "--out", out }, false, "STRAPS_REQUEST_EVAL_LIVE")
  refused({ "--live", "--run", run }, true, "--out")
  refused({ "--live", "--out", out }, true, "--run")
  refused({ "--dry-run", "--out", out, "--run", run }, true, "--run")
  assert.equals(0, vim.fn.isdirectory(out))
  vim.fn.mkdir(out)
  refused({ "--live", "--run", dir .. "/absent.json", "--out", out }, true, "Choose a new output directory")
end)

it("names the case file when its schema is malformed or expected is missing", function()
  local path = vim.fn.glob(root .. "/tests/eval/request/*.json", false, true)[1]
  local copy = dir .. "/" .. vim.fs.basename(path)
  local case = vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
  for _, field in ipairs({ "schema", "expected" }) do
    local broken = vim.deepcopy(case)
    broken[field] = field == "schema" and { type = "unknown" } or nil
    vim.fn.writefile({ vim.json.encode(broken) }, copy)
    local ok, err = pcall(eval.load_case, copy)
    assert.is_false(ok)
    assert.matches(vim.fs.basename(copy), err, 1, true)
  end
end)

local function three_attempts()
  vim.fn.mkdir(out)
  return eval.plan({ eval.cases()[1] }, models)
end

it("reports separate outcomes for tune and held_out", function()
  vim.fn.mkdir(out)
  local cases = eval.cases()
  local plan = eval.plan({ cases[1], cases[11] }, models)
  vim.fn.writefile({ vim.json.encode(plan) }, out .. "/plan.json")
  local rows = {}
  for _, item in ipairs(plan) do
    local outcome = item.split == "tune" and "correct" or "wrong"
    rows[#rows + 1] = vim.json.encode({ id = item.id, outcome = outcome, ms = 1 })
  end
  vim.fn.writefile(rows, out .. "/attempts.jsonl")
  local counts = {}
  for _, group in ipairs(eval.report(out).groups) do counts[group.split] = { group.correct, group.wrong } end
  assert.same({ tune = { 3, 0 }, held_out = { 0, 3 } }, counts)
end)
it("counts each planned ID once and rejects unknown and duplicate IDs", function()
  local plan = three_attempts()
  vim.fn.writefile({ vim.json.encode(plan) }, out .. "/plan.json")
  local rows = {}
  for i, outcome in ipairs({ "wrong", "correct", "invalid" }) do
    rows[i] = vim.json.encode({ id = plan[i].id, outcome = outcome, ms = ({ 7, 2, 18 })[i],
      usage = i < 3 and { input = 10 * i, output = i } or nil })
  end
  local path = out .. "/attempts.jsonl"
  vim.fn.writefile(rows, path)
  local report = vim.json.decode(offline({ "--report", out }))
  assert.same({ 3, 3, 0 }, { report.planned, report.completed, report.missing })
  local g = report.groups[1]
  assert.same({ 1, 1, 1 }, { g.correct, g.wrong, g.invalid })
  assert.same({ 7, 30, 3, 1 }, { g.median_ms, g.input_tokens, g.output_tokens, g.unknown_usage })
  for _, id in ipairs({ "unknown", plan[1].id }) do
    rows[3] = vim.json.encode({ id = id, outcome = "correct", ms = 1 })
    vim.fn.writefile(rows, path)
    local ok, err = pcall(eval.report, out)
    assert.is_false(ok)
    assert.matches("Unknown or duplicate attempt: " .. id, err, 1, true)
  end
end)

it("keeps completed attempts after interruption and counts a torn final row as missing", function()
  vim.env.STRAPS_REQUEST_EVAL_LIVE = "1"
  local approved, sent = {}, {}
  infer.approve = function(session, request)
    approved[#approved + 1] = { session = session, request = request }
    return approved[#approved]
  end
  infer.send = function(token, request)
    sent[#sent + 1] = { token = token, request = request }
    if #sent == 2 then return nil end
    return { ok = false, kind = "failed" }
  end
  local ok, err = pcall(eval.run, ctx, args)
  assert.equals(2, #approved)
  for i, token in ipairs(approved) do
    assert.equals(token, sent[i].token)
    assert.equals(ctx, token.session)
    assert.equals(token.request, sent[i].request)
  end
  assert.is_false(ok)
  assert.matches("interrupted", err)
  local path = out .. "/attempts.jsonl"
  local rows = vim.fn.readfile(path)
  assert.equals(1, #rows)
  assert.equals("1:log-01:1", vim.json.decode(rows[1]).id)
  vim.fn.writefile({ '{"id":' }, path, "ab")
  local report = vim.json.decode(offline({ "--report", out }))
  assert.same({ 1, 179, 1 }, { report.completed, report.missing, report.ignored })
  assert.equals(1, report.groups[1].invalid)
end)

it("stops before sending when approval is denied", function()
  vim.env.STRAPS_REQUEST_EVAL_LIVE = "1"
  local sends = 0
  infer.approve = function() error("Model request denied") end
  infer.send = function() sends = sends + 1 end
  local ok, err = pcall(eval.run, ctx, args)
  assert.is_false(ok)
  assert.matches("Model request denied", err)
  assert.equals(0, sends)
  assert.equals(180, eval.report(out).missing)
end)

it("checks cancellation before asking for the next approval", function()
  vim.env.STRAPS_REQUEST_EVAL_LIVE = "1"
  ctx.cancelled = function() return true end
  local ok, err = pcall(eval.run, ctx, args)
  assert.is_false(ok)
  assert.matches("Request interrupted", err)
end)

it("keeps relative output in the original directory when a send changes cwd", function()
  vim.env.STRAPS_REQUEST_EVAL_LIVE = "1"
  args[5] = "out"
  infer.approve = function() return {} end
  infer.send = function()
    vim.api.nvim_set_current_dir(out)
    return { ok = false, kind = "failed" }
  end
  local cwd = vim.fn.getcwd()
  vim.api.nvim_set_current_dir(dir)
  local ok, result = pcall(eval.run, ctx, args)
  vim.api.nvim_set_current_dir(cwd)
  assert.is_true(ok, result)
  local report = vim.json.decode(result)
  assert.equals(180, report.completed)
  assert.same(report, vim.json.decode(vim.fn.readfile(out .. "/report.json")[1]))
end)
