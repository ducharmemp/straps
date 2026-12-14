local M = {}

local S = {}

local function notify_parent(code, ...)
  vim.rpcnotify(S.parent, "nvim_exec_lua", code, { ... })
end

local function define(name, kind, source, extra)
  local spec = { name = name, kind = kind, doc = "bench", source = source }
  for k, v in pairs(extra or {}) do spec[k] = v end
  return require("straps.registry").define(spec, { scope = "global" })
end

local function scripted_provider()
  define("fn.provider", "fn", [==[
return function(req, ctx)
  local B = _G.bench_script
  ctx.await(function(resolve) vim.defer_fn(resolve, 1) end)
  local step = B.steps[ctx.bufnr]
  if not step and B.child_delay and ctx.bufnr ~= B.main then
    ctx.await(function(resolve) vim.defer_fn(resolve, B.child_delay) end)
  end
  if step then
    B.steps[ctx.bufnr] = nil
    return { stop_reason = "tool_use", content = { { type = "tool_use", id = step.id, name = step.name, input = step.input } } }
  end
  if B.measured == ctx.bufnr then
    B.measured = nil
    require("bench.child").inject()
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } }
end
]==])
end

local USER_HEADER = "^%%%%%[straps:user%]%%%%"

function M.inject_transcript(buf, messages)
  if (messages or 0) <= 0 then return end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local at = #lines
  for i = #lines, 1, -1 do
    if lines[i]:match(USER_HEADER) then at = i - 1 break end
  end
  local block = {}
  local body = "the quick brown fox jumps over the lazy dog while the build runs and the tests report"
  for i = 1, messages do
    block[#block + 1] = "%%[straps:user]%%"
    block[#block + 1] = ("question %d: %s"):format(i, body)
    block[#block + 1] = ""
    block[#block + 1] = "%%[straps:assistant]%%"
    block[#block + 1] = ("answer %d: %s"):format(i, body)
    block[#block + 1] = ("second line of answer %d: %s"):format(i, body)
    block[#block + 1] = ""
  end
  vim.api.nvim_buf_set_lines(buf, at, at, false, block)
end

local function result_of(buf, id)
  for _, m in ipairs(require("straps.state").parse(buf).messages) do
    for _, p in ipairs(m.content) do
      if p.type == "tool_result" and p.tool_use_id == id then
        local content = p.content
        if type(content) == "table" then
          local parts = {}
          for _, c in ipairs(content) do parts[#parts + 1] = type(c) == "table" and (c.text or vim.inspect(c)) or tostring(c) end
          content = table.concat(parts, "\n")
        end
        return tostring(content), p.is_error
      end
    end
  end
end

local function run_turn(buf, timeout)
  local loop = require("straps.loop")
  require("straps.state").append_text(buf, "go")
  loop.start(buf)
  return vim.wait(timeout or 30000, function() return not loop.running(buf) end, 5)
end

local pre_seq = 0

function M.call(buf, name, input)
  pre_seq = pre_seq + 1
  local id = "pre" .. pre_seq
  _G.bench_script.steps[buf] = { id = id, name = name, input = input or vim.empty_dict() }
  assert(run_turn(buf, 30000), "setup turn calling " .. name .. " did not finish")
  local text, is_error = result_of(buf, id)
  assert(text and not is_error, "setup call " .. name .. " failed: " .. tostring(text))
  return text
end

local function setup_editor(state, config)
  local straps = require("straps").setup(config or {})
  straps.config.session_dir = state .. "/sessions"
  define("hook.confirm", "hook", "return function() return true end")
  return straps
end

function M.prepare(spec)
  S = { spec = spec, parent = spec.parent }
  local cases = require(spec.cases_module)
  local case = assert(cases.by_name[spec.case], "unknown case " .. spec.case)
  S.case = case
  vim.fn.mkdir(spec.work, "p")
  if spec.fixture and vim.fn.isdirectory(spec.fixture) == 1 then
    local out = vim.system({ "cp", "-a", spec.fixture .. "/.", spec.work }):wait()
    assert(out.code == 0, out.stderr)
  end
  vim.cmd.cd(spec.work)

  setup_editor(spec.state, case.config)
  define("tool.bench_noop", "tool", "return function() return 'noop' end", { capability = "read" })
  local real_provider = require("straps.registry").get("fn.provider").source
  scripted_provider()
  _G.bench_script = { steps = {} }

  local state = require("straps.state")
  local warm = state.new_session()
  _G.bench_script.steps[warm] = { id = "warm", name = "bench_noop", input = vim.empty_dict() }
  vim.api.nvim_set_current_buf(warm)
  assert(run_turn(warm, 10000), "warm-up turn did not finish")

  local env = { dir = spec.work, n = spec.n, m = spec.m, state = spec.state, root = spec.root, case = case, call = M.call,
    restore_provider = function() define("fn.provider", "fn", real_provider) end }
  S.env = env
  if case.kind == "custom" then
    if case.setup then case.setup(env) end
    return { ok = true }
  end
  local buf = state.new_session()
  env.buf = buf
  _G.bench_script.main = buf
  M.inject_transcript(buf, spec.m)
  vim.api.nvim_set_current_buf(buf)
  if case.setup then case.setup(env) end
  local input = case.input and case.input(env) or vim.empty_dict()
  S.id = "bench1"
  if vim.env.STRAPS_BENCH_SKIP_TOOL == "1" then
    _G.bench_script.steps[buf] = { id = S.id, name = "bench_noop", input = vim.empty_dict() }
  else
    _G.bench_script.steps[buf] = { id = S.id, name = case.tool, input = input }
  end
  _G.bench_script.measured = buf
  state.append_text(buf, "go")
  S.buf = buf
  return { ok = true }
end

function M.ratio(spec, case)
  if spec.axis == "input" and case.n then return spec.size / case.n end
  if spec.axis == "transcript" and case.m then return spec.size / case.m end
  return 1 / math.max(case.n or 1, case.m or 1)
end

function M.inject()
  local ms = tonumber(vim.env.STRAPS_BENCH_INJECT)
  if not ms then return end
  local r = M.ratio(S.spec, S.case)
  local t = vim.uv.hrtime()
  while vim.uv.hrtime() - t < ms * r * r * 1e6 do end
end

function M.start()
  local case, env = S.case, S.env
  local function done(err)
    notify_parent("_G.bench_turn_done(...)", err and tostring(err) or vim.NIL)
  end
  if case.kind == "custom" then
    vim.schedule(function()
      local ok, err = pcall(case.run, env, function(e)
        M.inject()
        done(e)
      end)
      if not ok then done(err) end
    end)
    return true
  end
  local loop = require("straps.loop")
  loop.start(S.buf)
  local timer = vim.uv.new_timer()
  timer:start(5, 5, vim.schedule_wrap(function()
    if timer:is_closing() then return end
    if not loop.running(S.buf) then
      timer:stop()
      timer:close()
      done(nil)
    end
  end))
  return true
end

function M.names(spec)
  local registry = require("straps.registry")
  local before = registry.names("tool")
  setup_editor(spec.state)
  return { before = before, after = registry.names("tool") }
end

function M.handled_count()
  return #_G.bench_handled
end

function M.finish()
  local case, env = S.case, S.env
  local out = { handled = _G.bench_handled }
  local ok, why = true, nil
  if case.kind == "custom" then
    if case.check then ok, why = case.check(env) end
  else
    local text, is_error = result_of(S.buf, S.id)
    if not text then
      ok, why = false, "no tool_result for the call"
    elseif is_error then
      ok, why = false, "tool returned an error: " .. text:sub(1, 400)
    elseif case.check then
      ok, why = case.check(text, env)
    end
  end
  out.ok = ok and true or false
  out.why = why
  if case.direct then
    local dok, dwhy = case.direct(env)
    out.direct_ok = dok and true or false
    out.direct_why = dwhy
  end
  return out
end

return M
