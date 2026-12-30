local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
package.path = root .. "/tests/?.lua;" .. package.path

local rules = require("bench.rules")
local driver = require("bench.driver")
local runner = require("bench.runner")

local opts = { root = root, cases_module = "bench.synthetic", rtp = {} }

local function measure(name)
  local sample = driver.measure(opts, { case = name, axis = "base", size = 1, n = 1, m = 0 })
  assert(sample.ok, name .. ": " .. tostring(sample.why))
  return sample
end

describe("bench rules", function()
  it("summarizes latencies into the longest block and the count of slow runs", function()
    local s = rules.summarize({ 1, 60, 55, 2, 70, 3, 40 })
    assert.are.equal(70, s.gap)
    assert.are.equal(2, s.slow)
  end)

  it("pairs keys sent from the trigger on with the times they were handled", function()
    assert.same({ 3, 1 }, rules.latencies({ 1e6, 5e6, 9e6 }, { 2e6, 8e6, 10e6 }, 5e6))
  end)

  it("takes the median of each dimension", function()
    local r = rules.reduce({ { gap = 9, slow = 0 }, { gap = 3, slow = 2 }, { gap = 5, slow = 1 } })
    assert.are.equal(5, r.gap)
    assert.are.equal(1, r.slow)
  end)

  it("applies the scaling rule only to freezes longer than the slow threshold", function()
    assert.same({}, rules.check_axis("constant", { gap = 5, slow = 0 }, { gap = 10, slow = 0 }, { gap = 45, slow = 0 }))
    assert.are.equal(1, #rules.check_axis("constant", { gap = 5, slow = 0 }, { gap = 15, slow = 0 }, { gap = 60, slow = 0 }))
  end)

  it("passes a constant cost whose noise puts gap(n) below the base", function()
    assert.same({}, rules.check_axis("constant", { gap = 94, slow = 0 }, { gap = 90, slow = 0 }, { gap = 98, slow = 0 }))
  end)

  it("fails linear growth in a constant case and passes it in a linear case", function()
    local base, at_n, at_4n = { gap = 5, slow = 0 }, { gap = 25, slow = 0 }, { gap = 85, slow = 0 }
    assert.are.equal(1, #rules.check_axis("constant", base, at_n, at_4n))
    assert.same({}, rules.check_axis("linear", base, at_n, at_4n))
  end)

  it("scales the linear allowance to the measured sizes 1, n and 4n", function()
    assert.are.equal(4.5 * 7 / 4, rules.factor("linear", 2))
    assert.is_true(math.abs(rules.factor("linear", 400) - 4.5) < 0.02)
    assert.are.equal(2, rules.factor("constant", 2))
    local base, at_n, at_4n = { gap = 10, slow = 0 }, { gap = 30, slow = 0 }, { gap = 140, slow = 1 }
    assert.same({}, rules.check_axis("linear", base, at_n, at_4n, nil, 2))
    assert.are.equal(1, #rules.check_axis("linear", base, at_n, at_4n, nil, 400))
  end)

  it("fails superlinear growth in a linear case", function()
    assert.are.equal(1, #rules.check_axis("linear", { gap = 1, slow = 0 }, { gap = 9, slow = 0 }, { gap = 129, slow = 0 }))
  end)

  it("fails a rise in slow slices and a gap over the ceiling", function()
    local f = rules.check_axis("constant", { gap = 1, slow = 0 }, { gap = 140, slow = 0 }, { gap = 160, slow = 2 })
    assert.are.equal(2, #f)
    assert.truthy(f[1]:find("slow slices", 1, true))
    assert.truthy(f[2]:find("ceiling", 1, true))
  end)

  it("flags a known-slow tool that got worse than its stored gaps", function()
    local stored = { n = { gap = 100, slow = 1 }, ["4n"] = { gap = 400, slow = 1 } }
    assert.same({}, rules.worse_than(stored, { n = { gap = 110, slow = 1 }, ["4n"] = { gap = 480, slow = 1 } }, 0.25))
    assert.are.equal(1, #rules.worse_than(stored, { n = { gap = 110, slow = 1 }, ["4n"] = { gap = 520, slow = 1 } }, 0.25))
  end)
end)

describe("bench keystroke measurement", function()
  it("records a busy loop", function()
    local gap = measure("busy50").gap
    assert.is_true(gap >= 45 and gap < 90, tostring(gap))
  end)

  it("records a vim.system wait once", function()
    local gap = measure("system_wait").gap
    assert.is_true(gap >= 180 and gap < 400, tostring(gap))
  end)

  it("records vim.wait, a loop of short waits, :sleep and vim.fn.wait", function()
    for name, low in pairs({ vim_wait = 180, wait_loop = 250, sleep_cmd = 180, fn_wait = 180 }) do
      local gap = measure(name).gap
      assert.is_true(gap >= low and gap < low + 150, name .. " " .. tostring(gap))
    end
  end)

  it("does not record paced work as one block", function()
    local s = measure("paced")
    for _ = 1, 2 do
      if s.gap < 100 then break end
      local again = measure("paced")
      if again.gap < s.gap then s = again end
    end
    assert.is_true(s.gap < 100, tostring(s.gap))
  end)

  it("counts each slow slice of paced work", function()
    assert.are.equal(4, measure("paced140").slow)
  end)

  it("records a block that runs after the turn ends", function()
    local gap = measure("after_turn").gap
    assert.is_true(gap >= 55 and gap < 130, tostring(gap))
  end)

  it("fails a case whose call was denied", function()
    local sample = driver.measure(opts, { case = "denied", axis = "base", size = 1, n = 1, m = 0 })
    assert.is_false(sample.ok)
    assert.truthy(tostring(sample.why):find("error", 1, true), tostring(sample.why))
  end)
end)

describe("bench runner", function()
  local report_path = vim.fn.tempname()
  local report

  local repeats = runner.REPEATS

  teardown(function() runner.REPEATS = repeats end)

  setup(function()
    runner.REPEATS = 1
    runner.main(vim.tbl_extend("force", opts, {
      args = { "linear", "constant_plus_linear", "linear_ok", "quadratic", "flat" },
      report_path = report_path,
    }))
    report = vim.json.decode(table.concat(vim.fn.readfile(report_path), "\n"))
  end)

  local function failures(name)
    for _, c in ipairs(report.cases) do if c.name == name then return c.failures or {} end end
    error("no case " .. name)
  end

  local function fails_scaling(name)
    assert.truthy(table.concat(failures(name), "\n"):find("input axis scaling", 1, true), name .. ": " .. vim.inspect(failures(name)))
  end

  it("fails linear cost in a constant case", function()
    fails_scaling("linear")
  end)

  it("fails linear cost hidden under a large constant cost", function()
    fails_scaling("constant_plus_linear")
  end)

  it("passes linear cost in a linear case and fails quadratic cost there", function()
    assert.same({}, failures("linear_ok"))
    fails_scaling("quadratic")
  end)

  it("passes flat cost", function()
    assert.same({}, failures("flat"))
  end)
end)
