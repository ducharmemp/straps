local rules = require("bench.rules")

local M = {}

M.KEY_INTERVAL_MS = 2
M.LEAD_MS = 30
M.SETTLE_KEYS = 25
M.SETTLE_MS = 5
M.SETTLE_TIMEOUT_MS = 10000
M.QUIET_MS = 300
M.TURN_TIMEOUT_MS = 60000

local function child_env(opts, home)
  local env = {
    HOME = home,
    XDG_CONFIG_HOME = home .. "/config",
    XDG_STATE_HOME = home .. "/state",
    XDG_DATA_HOME = home .. "/data",
    XDG_CACHE_HOME = home .. "/cache",
    STRAPS_BENCH_ROOT = opts.root,
    STRAPS_BENCH_RTP = table.concat(opts.rtp or {}, ":"),
    ANTHROPIC_API_KEY = "bench-key-not-real",
    OPENAI_API_KEY = "",
    LLAMA_API_KEY = "",
    LLAMACPP_API_KEY = "",
    NVIM_LOG_FILE = home .. "/nvim.log",
  }
  if opts.path_prepend then env.PATH = opts.path_prepend .. ":" .. (vim.env.PATH or "") end
  return env
end

function M.spawn(opts, home)
  for _, d in ipairs({ "config", "state", "data", "cache" }) do vim.fn.mkdir(home .. "/" .. d, "p") end
  local cmd = { vim.v.progpath, "--embed", "-i", "NONE", "-n", "-u", opts.root .. "/tests/bench/init.lua" }
  local stderr = {}
  local chan = vim.fn.jobstart(cmd, {
    rpc = true,
    env = child_env(opts, home),
    cwd = home,
    on_stderr = function(_, data) for _, l in ipairs(data or {}) do if l ~= "" then stderr[#stderr + 1] = l end end end,
  })
  assert(chan > 0, "could not start the bench nvim")
  local ok, err = pcall(vim.fn.rpcrequest, chan, "nvim_ui_attach", 160, 50, { rgb = true })
  if not ok then
    M.stop(chan, home)
    error(("the bench nvim did not start: %s\n%s"):format(err, table.concat(stderr, "\n")), 0)
  end
  return chan, stderr
end

local function exec(chan, code, ...)
  return vim.fn.rpcrequest(chan, "nvim_exec_lua", code, { ... })
end

function M.stop(chan, home)
  pcall(vim.fn.jobstop, chan)
  vim.fn.jobwait({ chan }, 2000)
  vim.fn.delete(home, "rf")
end

function M.measure(opts, spec)
  local home = vim.fn.tempname()
  vim.fn.mkdir(home, "p")
  local sample = { case = spec.case, axis = spec.axis, size = spec.size }
  local started, chan, stderr = pcall(M.spawn, opts, home)
  if not started then
    sample.ok, sample.why = false, tostring(chan)
    return sample
  end
  spec.parent = vim.fn.rpcrequest(chan, "nvim_get_api_info")[1]
  spec.work = home .. "/work"
  spec.state = home .. "/state"
  spec.root = opts.root
  spec.cases_module = opts.cases_module
  local ok, err = pcall(exec, chan, "return require('bench.child').prepare(...)", spec)
  if not ok then
    M.stop(chan, home)
    sample.ok, sample.why = false, "prepare failed: " .. tostring(err) .. "\n" .. table.concat(stderr, "\n")
    return sample
  end

  local done, done_err = false, nil
  _G.bench_turn_done = function(e)
    done = true
    if e ~= vim.NIL then done_err = e end
  end
  local sent = {}
  local lost = nil
  local function send()
    if lost then return end
    sent[#sent + 1] = vim.uv.hrtime()
    local okn, e = pcall(vim.rpcnotify, chan, "nvim_input", "<F12>")
    if not okn then lost = e end
  end
  local settled = false
  local settle_deadline = vim.uv.hrtime() + M.SETTLE_TIMEOUT_MS * 1e6
  while not settled and vim.uv.hrtime() < settle_deadline do
    local round_until = vim.uv.hrtime() + M.LEAD_MS * 1e6
    while vim.uv.hrtime() < round_until do
      send()
      vim.wait(M.KEY_INTERVAL_MS, function() return false end, 1)
    end
    local okh, tail = pcall(exec, chan,
      "local h, k = _G.bench_handled, ... local out = {} for i = math.max(1, #h - k + 1), #h do out[#out + 1] = h[i] end return { #h, out }",
      M.SETTLE_KEYS)
    local count, keys = okh and tail[1], okh and tail[2]
    if okh and count >= #sent - 2 and count >= M.SETTLE_KEYS then
      settled = true
      for j, at in ipairs(keys) do
        local i = count - #keys + j
        if (at - sent[i]) / 1e6 > M.SETTLE_MS then settled = false end
      end
    end
    if lost then break end
  end
  if not settled then
    M.stop(chan, home)
    sample.ok, sample.why = false, ("the editor did not go idle within %d ms after prepare"):format(M.SETTLE_TIMEOUT_MS)
    sample.retry = not lost
    return sample
  end
  local trigger = vim.uv.hrtime()
  vim.rpcnotify(chan, "nvim_exec_lua", "require('bench.child').start()", {})
  local deadline = trigger + M.TURN_TIMEOUT_MS * 1e6
  while not done and not lost and vim.uv.hrtime() < deadline do
    send()
    vim.wait(M.KEY_INTERVAL_MS, function() return done end, 1)
  end
  local finished = vim.uv.hrtime()
  sample.wall_ms = (finished - trigger) / 1e6
  if not done and not lost then
    M.stop(chan, home)
    sample.ok, sample.why = false, ("turn did not finish within %d ms"):format(M.TURN_TIMEOUT_MS)
    return sample
  end
  local quiet_until = finished + M.QUIET_MS * 1e6
  while vim.uv.hrtime() < quiet_until do
    send()
    vim.wait(M.KEY_INTERVAL_MS, function() return false end, 1)
  end
  local drained = vim.wait(30000, function()
    local okc, count = pcall(exec, chan, "return require('bench.child').handled_count()")
    return okc and count >= #sent
  end, 10)
  local okf, out = pcall(exec, chan, "return require('bench.child').finish()")
  M.stop(chan, home)
  if lost then
    sample.ok, sample.why = false, "the editor under test exited: " .. tostring(lost) .. "\n" .. table.concat(stderr, "\n")
    return sample
  end

  if done_err then
    sample.ok, sample.why = false, "run raised: " .. done_err
    return sample
  end
  if not okf then
    sample.ok, sample.why = false, "finish failed: " .. tostring(out)
    return sample
  end
  if not drained or #out.handled < #sent then
    sample.ok, sample.why = false, ("measurement error: %d keys sent, %d handled"):format(#sent, #out.handled)
    sample.retry = true
    return sample
  end
  local summary = rules.summarize(rules.latencies(sent, out.handled, trigger))
  sample.gap, sample.slow = summary.gap, summary.slow
  if vim.env.STRAPS_BENCH_TRACE == "1" then
    local trace = {}
    for i = 1, #sent do
      local l = (out.handled[i] - sent[i]) / 1e6
      if l > 5 then trace[#trace + 1] = ("%+.0f:%.0f"):format((sent[i] - trigger) / 1e6, l) end
    end
    io.stderr:write(("trace %s %s:%d wall %.0f ms  %s\n"):format(spec.case, spec.axis, spec.size, sample.wall_ms, table.concat(trace, " ")))
  end
  sample.ok, sample.why = out.ok, out.why
  sample.direct_ok, sample.direct_why = out.direct_ok, out.direct_why
  return sample
end

return M
