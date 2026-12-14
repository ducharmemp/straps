local rules = require("bench.rules")
local driver = require("bench.driver")

local M = {}

M.REPEATS = 3
M.KNOWN_SLOW_BAND = 0.25
M.REMOVAL_MARGIN = 0.25

local function read_mode(path)
  local f = io.open(path)
  if not f then return "report" end
  local mode = vim.trim(f:read("*a"))
  f:close()
  assert(mode == "report" or mode == "enforce", path .. " must contain report or enforce, not " .. mode)
  return mode
end

local function log(fmt, ...)
  io.stdout:write(fmt:format(...) .. "\n")
  io.stdout:flush()
end

local function build_fixture(case, root, size)
  if not case.fixture then return nil end
  local dir = ("%s/%s/%d"):format(root, case.name, size)
  if vim.fn.isdirectory(dir) == 0 then
    vim.fn.mkdir(dir, "p")
    case.fixture(dir, size)
  end
  return dir
end

local function points(case)
  local list = { { axis = "base", size = 1, n = 1, m = 0 } }
  if M.quick() then return list end
  if case.n then
    list[#list + 1] = { axis = "input", size = case.n, n = case.n, m = 0 }
    list[#list + 1] = { axis = "input", size = 4 * case.n, n = 4 * case.n, m = 0 }
  end
  if case.m then
    list[#list + 1] = { axis = "transcript", size = case.m, n = 1, m = case.m }
    list[#list + 1] = { axis = "transcript", size = 4 * case.m, n = 1, m = 4 * case.m }
  end
  return list
end

local function key(p) return p.axis .. ":" .. p.size end

function M.quick() return vim.env.STRAPS_BENCH_QUICK == "1" end

M.RETRIES = 2

function M.names(opts)
  local home = vim.fn.tempname()
  vim.fn.mkdir(home, "p")
  local chan = driver.spawn(opts, home)
  local ok, out = pcall(vim.fn.rpcrequest, chan, "nvim_exec_lua", "return require('bench.child').names(...)",
    { { state = home .. "/state" } })
  driver.stop(chan, home)
  assert(ok, "listing registry names failed: " .. tostring(out))
  return out
end

function M.completeness(opts, cases)
  local names = M.names(opts)
  local before = {}
  for _, n in ipairs(names.before) do before[n] = true end
  local covered = {}
  for _, c in ipairs(cases.list) do if c.tool then covered["tool." .. c.tool] = true end end
  for name in pairs(cases.exempt or {}) do covered["tool." .. name] = true end
  local missing, added = {}, {}
  for _, n in ipairs(names.after) do
    if not before[n] then
      added[#added + 1] = n
      if not covered[n] then missing[#missing + 1] = n end
    end
  end
  return missing, added, names.before
end

local function evaluate(case, reduced, known)
  local failures = {}
  local base = reduced["base:1"]
  local passes_margin = true
  if not case.n and not case.m then
    vim.list_extend(failures, rules.check_ceiling(base))
    passes_margin = rules.ceiling_within_margin(base, M.REMOVAL_MARGIN)
  end
  local per_axis = {}
  for _, axis in ipairs({ "input", "transcript" }) do
    local size
    if axis == "input" then size = case.n else size = case.m end
    if size then
      local at_n, at_4n = reduced[axis .. ":" .. size], reduced[axis .. ":" .. 4 * size]
      local class = axis == "input" and case.class or (case.transcript_class or "linear")
      local axis_failures = rules.check_axis(class, base, at_n, at_4n, case.slack, size)
      per_axis[axis] = { n = at_n, ["4n"] = at_4n }
      if not rules.within_margin(class, base, at_n, at_4n, case.slack, M.REMOVAL_MARGIN, size) then passes_margin = false end
      for _, f in ipairs(axis_failures) do failures[#failures + 1] = axis .. " axis " .. f end
    end
  end
  if known then
    local timing = {}
    if known.stored then
      for axis, stored in pairs(known.stored) do
        if per_axis[axis] then vim.list_extend(timing, rules.worse_than(stored, per_axis[axis], M.KNOWN_SLOW_BAND)) end
      end
    end
    if #failures == 0 and passes_margin then
      timing[#timing + 1] = "known-slow entry passes every rule with a 25% margin: remove it from known_slow.lua"
    end
    return timing, failures
  end
  return failures, {}
end

function M.main(opts)
  local args = opts.args or {}
  local mode = read_mode(opts.root .. "/tests/bench/mode")
  local cases = require(opts.cases_module)
  local known_slow = opts.known_slow or {}
  local selected = {}
  local wanted = {}
  for _, a in ipairs(args) do wanted[a] = true end
  for _, c in ipairs(cases.list) do
    if next(wanted) == nil or wanted[c.name] then selected[#selected + 1] = c end
  end

  local hard, timing = {}, {}
  for name in pairs(wanted) do
    if not cases.by_name[name] then hard[#hard + 1] = ("no case named %s"):format(name) end
  end
  for name in pairs(known_slow) do
    if not cases.by_name[name] then hard[#hard + 1] = ("known_slow.lua names %s, which is not a case"):format(name) end
  end
  if next(wanted) == nil then
    local missing, added, before = M.completeness(opts, cases)
    log("completeness: %d tools added by setup, %d present before setup", #added, #before)
    for _, n in ipairs(missing) do hard[#hard + 1] = ("completeness: %s has no bench case and no exemption"):format(n) end
    local added_set = {}
    for _, n in ipairs(added) do added_set[n] = true end
    for name in pairs(cases.exempt or {}) do
      if not added_set["tool." .. name] then hard[#hard + 1] = ("exempt names %s, which setup() does not register"):format(name) end
    end
    for name, reason in pairs(cases.exempt or {}) do log("exempt  %-22s %s", name, reason) end
  end

  local fixture_root = vim.fn.tempname()
  vim.fn.mkdir(fixture_root, "p")
  local report = { mode = mode, cases = {} }
  local started = vim.uv.hrtime()
  for _, case in ipairs(selected) do
    local plist = points(case)
    local samples = {}
    local case_hard = {}
    for r = 1, M.quick() and 1 or M.REPEATS do
      local order = {}
      for i = 1, #plist do order[i] = plist[r % 2 == 1 and i or (#plist - i + 1)] end
      for _, p in ipairs(order) do
        local sample
        for _ = 0, M.RETRIES do
          sample = driver.measure(opts, {
            case = case.name, axis = p.axis, size = p.size, n = p.n, m = p.m,
            fixture = build_fixture(case, fixture_root, p.n),
          })
          if sample.ok or not sample.retry then break end
          log("retry   %-26s %s: %s", case.name, key(p), tostring(sample.why))
        end
        samples[key(p)] = samples[key(p)] or {}
        table.insert(samples[key(p)], sample)
        if not sample.ok then
          case_hard[#case_hard + 1] = ("%s at %s: %s"):format(case.name, key(p), tostring(sample.why))
        elseif sample.direct_ok == false then
          case_hard[#case_hard + 1] = ("%s at %s: direct assertion: %s"):format(case.name, key(p), tostring(sample.direct_why))
        end
      end
      if #case_hard > 0 then break end
    end
    local entry = { name = case.name, tool = case.tool, unit = case.unit, class = case.class, points = {} }
    if #case_hard > 0 then
      vim.list_extend(hard, case_hard)
      entry.error = case_hard
      log("ERROR   %-26s %s", case.name, case_hard[1])
    else
      local reduced = {}
      for k, list in pairs(samples) do reduced[k] = rules.reduce(list) end
      local case_timing, known_failures = {}, {}
      if not M.quick() then case_timing, known_failures = evaluate(case, reduced, known_slow[case.name]) end
      for k, v in pairs(reduced) do entry.points[k] = v end
      entry.failures = case_timing
      entry.known_slow_failures = known_slow[case.name] and known_failures or nil
      for _, f in ipairs(case_timing) do timing[#timing + 1] = case.name .. ": " .. f end
      local parts = {}
      for _, p in ipairs(plist) do
        local v = reduced[key(p)]
        parts[#parts + 1] = ("%s=%.1f/%d"):format(key(p), v.gap, v.slow)
      end
      local status = #case_timing > 0 and "FAIL" or (known_slow[case.name] and "SLOW" or "ok")
      log("%-7s %-26s %s", status, case.name, table.concat(parts, "  "))
      for _, f in ipairs(case_timing) do log("          %s", f) end
      if known_slow[case.name] then
        log("          known slow: %s", known_slow[case.name].reason)
        for _, f in ipairs(known_failures) do log("          (known-slow) %s", f) end
      end
    end
    report.cases[#report.cases + 1] = entry
  end
  vim.fn.delete(fixture_root, "rf")
  report.total_s = (vim.uv.hrtime() - started) / 1e9
  report.hard, report.timing = hard, timing
  if opts.report_path then
    local f = assert(io.open(opts.report_path, "w"))
    f:write(vim.json.encode(report))
    f:close()
  end
  log("bench: %d cases in %.0f s, mode %s, %d hard failures, %d timing failures",
    #selected, report.total_s, mode, #hard, #timing)
  for _, h in ipairs(hard) do log("HARD    %s", h) end
  if #hard > 0 then return 1 end
  if #timing > 0 and mode == "enforce" then return 1 end
  return 0
end

return M
