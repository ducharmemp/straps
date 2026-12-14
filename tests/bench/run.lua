local here = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h")
local root = vim.fn.fnamemodify(here, ":h:h")
package.path = root .. "/tests/?.lua;" .. package.path

local rtp = {}
if vim.env.STRAPS_BENCH_PARSERS then rtp[#rtp + 1] = vim.env.STRAPS_BENCH_PARSERS end

local code = require("bench.runner").main({
  root = root,
  cases_module = "bench.cases",
  known_slow = require("bench.known_slow"),
  rtp = rtp,
  path_prepend = root .. "/tests/bench/stubs/bin",
  args = _G.arg or {},
  report_path = vim.env.STRAPS_BENCH_REPORT,
})
os.exit(code)
