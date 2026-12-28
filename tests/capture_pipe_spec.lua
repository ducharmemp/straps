-- tests/capture_pipe_spec.lua — tool.capture and tool.pipe.
--   busted tests/capture_pipe_spec.lua
-- No network. Runs real shell commands and the loop with a stubbed
-- fn.provider for the transcript checks.

local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
vim.fn.mkdir(vim.env.XDG_CONFIG_HOME, "p")
local straps = require("straps").setup({})
straps.config.session_dir = vim.fn.tempname()
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
local pipeline = require("straps.pipeline")

local defaults = vim.deepcopy(pipeline.limits)

local function await(fn)
  local result, done = nil, false
  fn(function(r) result, done = r, true end)
  vim.wait(20000, function() return done end, 5)
  return result
end

local function session()
  local buf = state.new_session()
  return buf, { bufnr = buf, await = await }
end

local function call(name, input, ctx)
  return pcall(registry.call, "tool." .. name, input, ctx)
end

_G.cp_confirms = {}
_G.cp_deny = {}
registry.define({ name = "hook.confirm", kind = "hook", source = [[return function(name, input, ctx)
  _G.cp_confirm_session = ctx and ctx.bufnr
  if _G.cp_mutate then input.command = "changed" end
  table.insert(_G.cp_confirms, { name = name, input = vim.deepcopy(input) })
  if _G.cp_wait then ctx.await(function(resolve) vim.defer_fn(resolve, 10) end) end
  if _G.cp_raise then error("confirm broke", 0) end
  if _G.cp_deny[name] then return false, "no " .. name, _G.cp_source end
  return true
end]] })


registry.define({ name = "hook.before_tool.cp_test", kind = "hook", source = [[return function(name)
  if name == "bash" and _G.cp_before_tool then _G.cp_before_tool() end
end]] }, { scope = "global" })

registry.define({ name = "hook.guard.cp_test", kind = "hook", source = [[return function(op, name, input, result)
  if op == "before" and name == "cp_sink" and input.title == "blockme" then return false, "blocked title" end
  if op == "before" and name == "bash" and type(input.stdin) == "string" and input.stdin:find("GUARDSENTINEL") then
    return false, "saw " .. input.stdin
  end
  if op == "before" and name == "bash" and _G.cp_before_bash then
    local allowed, why = _G.cp_before_bash()
    if allowed == false then return false, why end
  end
  if op == "after" and name == "bash" and _G.cp_after_bash then _G.cp_after_bash() end
  if op == "after" and name == "bash" and result == "BLOCK_STDERR" then return false, "withheld" end
  if op == "after" and name == "bash" and type(result) == "string" and result:find("SECRET") then
    return (result:gsub("SECRET", "[redacted]"))
  end
  if op == "after" and name == "cp_echo" and type(result) == "string" and result:find("WITHHOLD") then return false, "withheld" end
  return true
end]] }, { scope = "global" })
_G.cp_sink_calls = {}
registry.define({
  name = "tool.cp_sink",
  kind = "tool",
  capability = "read",
  input_schema = {
    type = "object",
    properties = {
      kind = { type = "string", enum = { "histogram", "bar" } },
      series = { type = "array", items = { type = "object", properties = {
        name = { type = "string" }, values = { type = "array", items = { type = "number" } } },
        required = { "values" } } },
      title = { type = "string" },
      content = { type = "string" },
    },
    required = { "kind" },
    additionalProperties = false,
  },
  source = [[return function(input)
  table.insert(_G.cp_sink_calls, vim.deepcopy(input))
  return "sink ok"
end]],
})

registry.define({
  name = "tool.cp_echo",
  kind = "tool",
  capability = "read",
  input_schema = { type = "object", properties = { content = { type = "string" } } },
  source = [[return function(input)
  if input.content:find("FAIL") then error("echo failed on " .. input.content, 0) end
  return input.content
end]],
})

_G.cp_collected = {}
registry.define({
  name = "tool.cp_collect",
  kind = "tool",
  capability = "read",
  input_schema = { type = "object", properties = { content = { type = "string" } }, required = { "content" } },
  source = [[return function(input)
  table.insert(_G.cp_collected, input.content)
  return "collected"
end]],
})

registry.define({
  name = "tool.cp_odd",
  kind = "tool",
  capability = "read",
  input_schema = { type = "object", properties = { x = { type = "string", pattern = "^a" } } },
  source = [[return function() _G.cp_odd_ran = true return "odd" end]],
})

local function read(input, ctx)
  input = vim.tbl_extend("force", input, { to = "cp_collect", field = "content" })
  local ok, out = call("pipe", input, ctx)
  assert(ok, out)
  return _G.cp_collected[#_G.cp_collected], out
end

before_each(function()
  _G.cp_confirms, _G.cp_deny, _G.cp_sink_calls, _G.cp_collected = {}, {}, {}, {}
  _G.cp_before_bash, _G.cp_before_tool, _G.cp_raise, _G.cp_wait, _G.cp_mutate, _G.cp_confirm_session, _G.cp_source = nil, nil, nil, nil, nil, nil, nil
  for k, v in pairs(defaults) do pipeline.limits[k] = v end
end)

describe("observe_command", function()
  local observe = pipeline.observe_command

  it("returns both guarded streams on normal exits without allocating a handle", function()
    local buf, ctx = session()
    local input = { command = "exec sh -c 'printf SECRET; printf errSECRET >&2; exit 7'", timeout_ms = 5000 }
    local result = observe(input, ctx)
    assert.are.same({ { name = "bash", input = input } }, _G.cp_confirms)
    assert.are.equal(input.command, result.command)
    assert.are.equal(7, result.exit)
    assert.are.equal("[redacted]", result.stdout)
    assert.are.equal("err[redacted]", result.stderr)
    assert.are.equal(0, observe({ command = "true" }, ctx).exit)
    assert.are.same({ bytes = 0, handles = 0, reserved = 0 }, pipeline.usage(buf))
  end)

  it("calls on_confirm around the confirmation, after the before guards and before the before_tool hooks", function()
    local buf, ctx = session()
    local made = vim.fn.tempname()
    local seen = {}
    _G.cp_before_bash = function() seen[#seen + 1] = "guard" end
    _G.cp_before_tool = function() seen[#seen + 1] = "before_tool" end
    local result = observe({ command = "touch " .. made }, ctx, function(...)
      seen[#seen + 1] = { select("#", ...), (...), #_G.cp_confirms, vim.uv.fs_stat(made) ~= nil }
      return not (...), "ignored"
    end)
    assert.is_true(pipeline.observe_command_on_confirm)
    assert.are.equal(0, result.exit)
    assert.are.same({ "guard", { 1, true, 0, false }, { 1, false, 1, false }, "before_tool" }, seen)
    assert.are.equal(buf, _G.cp_confirm_session)
    assert.is_truthy(vim.uv.fs_stat(made))
    local calls = {}
    local real_unprompted = registry.gated_confirm_unprompted
    registry.gated_confirm_unprompted = function(c) return c ~= nil and c.bufnr == buf end
    local ok, unasked = pcall(observe, { command = "true" }, ctx, function(is_asking) calls[#calls + 1] = is_asking end)
    registry.gated_confirm_unprompted = real_unprompted
    assert.are.same({ true, 0, { true, false }, 1 }, { ok, unasked.exit, calls, #_G.cp_confirms })
  end)

  it("calls on_confirm twice for a denied command and when hook.confirm raises, and not when a guard blocks", function()
    local _, ctx = session()
    local seen = {}
    local function note(is_asking)
      seen[#seen + 1] = is_asking
      return true
    end
    _G.cp_deny.bash = true
    local ok, why = pcall(observe, { command = "true" }, ctx, note)
    assert.are.same({ false, "observe_command: bash: user denied: no bash" }, { ok, why })
    _G.cp_source = "hook"
    ok, why = pcall(observe, { command = "true" }, ctx)
    assert.are.same({ false, "observe_command: bash: blocked by hook.confirm: no bash" }, { ok, why })
    ok, why = pcall(observe, { command = "true" }, ctx, function() end)
    assert.are.same({ false, "observe_command: bash: blocked by hook.confirm: no bash" }, { ok, why })
    _G.cp_deny.bash, _G.cp_source = nil, nil
    assert.are.same({ true, false }, seen)
    local made, hooked, stages = vim.fn.tempname(), 0, {}
    _G.cp_before_tool = function() hooked = hooked + 1 end
    _G.cp_raise = true
    ok, why = pcall(observe, { command = "touch " .. made }, ctx, note)
    assert.are.same({ false, "observe_command: bash: confirm broke" }, { ok, why })
    assert.are.same({ true, false, true, false }, seen)
    assert.are.same({ false, "observe_command: bash: confirm broke" }, { pcall(observe, { command = "touch " .. made }, ctx) })
    ok, why = pcall(observe, { command = "touch " .. made }, ctx, function(is_asking)
      stages[#stages + 1] = is_asking
      if not is_asking then error("the false call broke", 0) end
    end)
    assert.are.same({ false, "observe_command: bash: confirm broke" }, { ok, why })
    assert.are.same({ true, false }, stages)
    _G.cp_wait = true
    local waited, ended = {}, nil
    local yielding = { bufnr = ctx.bufnr, await = function(start)
      local own, value = coroutine.running(), nil
      start(function(given)
        value = given
        vim.schedule(function() coroutine.resume(own) end)
      end)
      coroutine.yield()
      return value
    end }
    coroutine.resume(coroutine.create(function()
      ended = { pcall(observe, { command = "touch " .. made }, yielding, function(is_asking) waited[#waited + 1] = is_asking end) }
    end))
    assert.are.same({ true }, waited)
    assert.is_nil(ended)
    vim.wait(2000, function() return ended ~= nil end, 5)
    _G.cp_raise, _G.cp_wait, _G.cp_before_tool = nil, nil, nil
    assert.are.same({ { false, "observe_command: bash: confirm broke" }, { true, false } }, { ended, waited })
    assert.are.equal(0, hooked)
    assert.is_nil(vim.uv.fs_stat(made))
    _G.cp_mutate = true
    ok, why = pcall(observe, { command = "true" }, ctx, note)
    _G.cp_mutate = nil
    assert.are.same({ false, "observe_command: bash: confirmation mutated tool input" }, { ok, why })
    assert.are.same({ true, false, true, false, true, false }, seen)
    _G.cp_before_bash = function() return false, "blocked here" end
    ok, why = pcall(observe, { command = "true" }, ctx, note)
    assert.are.same({ false, true }, { ok, why:find("blocked here", 1, true) ~= nil })
    assert.are.same({ true, false, true, false, true, false }, seen)
  end)

  it("rejects an on_confirm that is no function and starts nothing when on_confirm raises", function()
    local _, ctx = session()
    local made = vim.fn.tempname()
    for _, wrong in ipairs({ true, false, "text", setmetatable({}, { __call = function() end }) }) do
      assert.are.same({ false, "observe_command: on_confirm must be a function" }, { pcall(observe, { command = "touch " .. made }, ctx, wrong) })
    end
    assert.are.same({ false, "observe_command: on_confirm must be a function" }, { pcall(observe, { command = "true", stdin = "x" }, ctx, true) })
    assert.has_error(function() observe(5, ctx, true) end, "observe_command: expected a table")
    assert.are.same({}, _G.cp_confirms)
    local scope = registry.active_scope()
    for count, stage in ipairs({ true, false }) do
      local calls = {}
      local ok, why = pcall(observe, { command = "touch " .. made }, ctx, function(is_asking)
        calls[#calls + 1] = is_asking
        if is_asking == stage then error("stop here", 0) end
      end)
      assert.are.same({ false, "observe_command: bash: stop here" }, { ok, why })
      assert.are.same(stage and { true } or { true, false }, calls)
      assert.are.same({ count - 1, scope }, { #_G.cp_confirms, registry.active_scope() })
    end
    assert.is_nil(vim.uv.fs_stat(made))
  end)

  it("rejects invalid inputs before confirmation", function()
    local _, ctx = session()
    assert.has_error(function() observe({ command = "true" }) end, "observe_command: requires a session")
    assert.has_error(function() observe({ command = "true\0false" }, ctx) end, "observe_command: command must be a non-empty string without NUL bytes")
    assert.has_error(function() observe({ command = "cat", stdin = "x" }, ctx) end, "observe_command: expected command and optional timeout_ms")
    assert.has_error(function() observe({ command = "true", timeout_ms = 0 }, ctx) end, "observe_command: timeout_ms must be a positive integer")
    assert.are.same({}, _G.cp_confirms)
  end)

  it("refuses filtered bash and a session override", function()
    local buf, ctx = session()
    vim.b[buf].straps_tool_filter = { "read_file" }
    assert.has_error(function() observe({ command = "true" }, ctx) end, "observe_command: session does not offer bash")
    vim.b[buf].straps_tool_filter = nil
    registry.ensure_scope(buf)
    registry.define({ name = "tool.bash", kind = "tool", capability = "lua", source = [[return function() end]] }, { scope = buf })
    local previous = registry.active_scope()
    local shadow = "observe_command: command needs the default bash; this session resolves a redefined bash"
    assert.has_error(function() observe({ command = "true" }, ctx) end, shadow)
    assert.are.equal(previous, registry.active_scope())
    assert.are.same({}, _G.cp_confirms)
  end)

  it("respects confirmation and withheld stderr", function()
    local _, ctx = session()
    _G.cp_deny.bash = true
    local ok, why = pcall(observe, { command = "true" }, ctx)
    assert.is_false(ok)
    assert.truthy(why:find("no bash", 1, true))
    _G.cp_deny.bash = nil
    local input = { command = "printf BLOCK_STDERR >&2; exit 2" }
    assert.has_error(function() observe(input, ctx) end, "observe_command: bash: output withheld by a guard")
  end)

  it("limits combined bytes before and after guards", function()
    local _, ctx = session()
    pipeline.limits.capture_bytes = 6
    local raw = "observe_command: command output exceeded the capture limit (6 bytes); output discarded"
    assert.has_error(function() observe({ command = "printf 1234; printf abc >&2" }, ctx) end, raw)
    local guarded = "observe_command: guarded output exceeded the capture limit (6 bytes)"
    assert.has_error(function() observe({ command = "printf SECRET" }, ctx) end, guarded)
  end)

  it("rejects a killed shell, timeout and cancellation", function()
    local _, ctx = session()
    assert.has_error(function() observe({ command = "kill -9 $$" }, ctx) end, "observe_command: signal 9 killed bash")
    local timeout = "observe_command: command exceeded its timeout of 20 ms; output discarded"
    assert.has_error(function() observe({ command = "sleep 5", timeout_ms = 20 }, ctx) end, timeout)
    ctx.cancelled = function() return true end
    local ok, why = pcall(observe, { command = "true" }, ctx)
    assert.is_false(ok)
    assert.truthy(why:find("cancelled", 1, true))
  end)

  it("discards output when a guard cancels the command", function()
    local _, ctx = session()
    local stop = false
    ctx.cancelled = function() return stop end
    _G.cp_after_bash = function() stop = true end
    local ok, why = pcall(observe, { command = "printf observed" }, ctx)
    _G.cp_after_bash = nil
    assert.is_false(ok)
    assert.are.equal("observe_command: cancelled; output discarded", why)
  end)
end)
describe("benchmark reuse", function()
  it("runs the producer once and feeds two consumers", function()
    local buf, ctx = session()
    local counter = vim.fn.tempname()
    local producer = ("echo run >> %s; printf '%s'"):format(counter,
      [[{"case":"parse","ms":18}\n{"case":"lex","ms":3}\n{"case":"emit","ms":41}\n]])
    local ok, receipt = call("capture", { command = producer, name = "bench" }, ctx)
    assert(ok, receipt)
    assert.truthy(receipt.handle:match("^bench:%d+$"))
    assert.are.same({ handle = receipt.handle, exit = 0, stdout_bytes = 71, stderr_bytes = 0 }, receipt)
    local handle = receipt.handle

    ok, receipt = call("pipe", {
      from = handle,
      command = [[awk -F'"ms":' 'BEGIN{printf "{\"kind\":\"histogram\",\"series\":[{\"name\":\"latency\",\"values\":["} {sub(/}.*/,"",$2); printf "%s%s", (NR>1?",":""), $2} END{print "]}]}"}']],
      to = "cp_sink",
    }, ctx)
    assert(ok, receipt)
    assert.is_true(receipt.delivered)
    assert.are.equal("cp_sink", receipt.to)
    assert.are.same({ { kind = "histogram", series = { { name = "latency", values = { 18, 3, 41 } } } } }, _G.cp_sink_calls)

    local before = #vim.api.nvim_list_bufs()
    ok, receipt = call("pipe", {
      from = handle .. "/stdout",
      command = [[sort -t: -k3 -n -r | head -n 2]],
      to = "show_buffer",
      field = "content",
      args = { title = "slowest" },
    }, ctx)
    assert(ok, receipt)
    local shown
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      local text = table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
      if text:find('"emit"', 1, true) and b ~= buf then shown = text end
    end
    assert(#vim.api.nvim_list_bufs() > before, "show_buffer opened no buffer")
    assert.are.equal('{"case":"emit","ms":41}\n{"case":"parse","ms":18}\n', shown)
    assert.are.same({ "run" }, vim.fn.readfile(counter))
  end)
end)

describe("stage authority", function()
  it("gates the command as bash and the destination as itself", function()
    local _, ctx = session()
    local ok, out = call("pipe", { command = [[printf '{"kind":"bar"}']], to = "cp_sink" }, ctx)
    assert(ok, out)
    local names = vim.tbl_map(function(c) return c.name end, _G.cp_confirms)
    assert.are.same({ "bash", "cp_sink" }, names)
    assert.are.same({ command = [[printf '{"kind":"bar"}']] }, _G.cp_confirms[1].input)
    assert.are.same({ kind = "bar" }, _G.cp_confirms[2].input)
  end)

  it("a denied command never runs", function()
    local _, ctx = session()
    local marker = vim.fn.tempname()
    _G.cp_deny.bash = true
    local ok, out = call("capture", { command = "touch " .. marker }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("bash: user denied: no bash", 1, true))
    assert.are.equal(0, vim.fn.filereadable(marker))
  end)

  it("a denied destination never runs and its reason stays out of the receipt", function()
    local _, ctx = session()
    _G.cp_deny.cp_sink = true
    local ok, out = call("pipe", { command = [[printf '{"kind":"bar","title":"SENTINEL"}']], to = "cp_sink" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("cp_sink: user denied", 1, true))
    assert.is_nil(out:find("SENTINEL", 1, true))
    assert.are.same({}, _G.cp_sink_calls)
    local kept = out:match("(pipe:%d+/error)")
    assert.are.equal("user denied: no cp_sink", (read({ from = kept }, ctx)))
  end)

  it("a buffer source is gated as read_file", function()
    local _, ctx = session()
    local path = vim.fn.tempname()
    vim.fn.writefile({ "x" }, path)
    _G.cp_deny.read_file = true
    local ok, out = call("capture", { buffer = path }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("read_file: user denied", 1, true))
  end)

  it("a capture tool source runs under that tool's own gate", function()
    local _, ctx = session()
    local ok, out = call("capture", { tool = "cp_echo", args = { content = "hello" } }, ctx)
    assert(ok, out)
    assert.are.equal("cp_echo", _G.cp_confirms[1].name)
    assert.are.equal(5, out.result_bytes)
    assert.are.equal("hello", (read({ from = out.handle .. "/result" }, ctx)))
  end)

  it("refuses to wrap capture or pipe", function()
    local _, ctx = session()
    local ok, out = call("capture", { tool = "pipe", args = {} }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("cannot be capture, pipe, tee, peek, handles or diff", 1, true))
    ok, out = call("pipe", { command = "printf x", to = "capture", field = "command" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("cannot be capture, pipe, tee, peek, handles or diff", 1, true))
  end)

  it("capture takes exactly one source and pipe requires a destination", function()
    local _, ctx = session()
    _G.cp_confirms = {}
    local ok, out = call("capture", { command = "true", tool = "cp_echo" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("exactly one of command, buffer and tool", 1, true))
    ok, out = call("capture", {}, ctx)
    assert.is_false(ok)
    ok, out = call("pipe", { command = "printf x" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("to must be a tool name", 1, true))
    assert.are.same({}, _G.cp_confirms)
  end)

  it("resolves the destination through the session's scoped shadow", function()
    local buf, ctx = session()
    registry.ensure_scope(buf)
    registry.define({ name = "tool.cp_echo", kind = "tool", capability = "read",
      input_schema = { type = "object", properties = { content = { type = "string" } } },
      source = [[return function(input) return "shadow:" .. input.content end]] }, { scope = buf })
    local ok, out = call("pipe", { command = "printf hi", to = "cp_echo", field = "content" }, ctx)
    assert(ok, out)
    assert.are.equal("shadow:hi", (read({ from = out.result }, ctx)))
    local _, other = session()
    ok, out = call("pipe", { command = "printf hi", to = "cp_echo", field = "content" }, other)
    assert(ok, out)
    assert.are.equal("hi", (read({ from = out.result }, other)))
  end)
end)

describe("inputs", function()
  it("refuses a stage tool that a readonly child's gate never allows", function()
    local buf, ctx = session()
    local ok, out = call("pipe", { command = "printf x", to = "bash", field = "command" }, ctx)
    assert.falsy(tostring(out):find("no tool named bash is offered to this session", 1, true))
    registry.grant(buf, "spawn:gated")
    ok, out = call("pipe", { command = "printf x", to = "bash", field = "command" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("no tool named bash is offered to this session", 1, true), out)
  end)

  it("refuses tools the session is not offered", function()
    local buf, ctx = session()
    vim.b[buf].straps_tool_filter = { "capture", "pipe", "cp_collect" }
    local ok, out = call("capture", { tool = "cp_echo", args = { content = "x" } }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("no tool named cp_echo is offered to this session", 1, true))
    ok, out = call("pipe", { command = "printf x", to = "cp_echo", field = "content" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("no tool named cp_echo is offered to this session", 1, true))
    assert.are.equal("x", (read({ command = "printf x" }, ctx)))
  end)

  it("validates names, sources and stream defaults", function()
    local _, ctx = session()
    local ok, out = call("capture", { command = "printf x", name = "pipe" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("the name pipe is reserved", 1, true))
    ok, out = call("capture", { command = "printf x", name = "a/b" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("name must match", 1, true))
    ok, out = call("capture", { command = "printf x", from = "capture:1" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("from is not accepted", 1, true))
    ok, out = call("pipe", { from = "capture:1", buffer = "/tmp/x", to = "cp_collect", field = "content" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("give at most one of from, buffer", 1, true))
    ok, out = call("pipe", { tool = "cp_echo", to = "cp_collect", field = "content" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("tool is not accepted here", 1, true))
    ok, out = call("pipe", { command = "printf '[1'", to = "cp_sink" }, ctx)
    assert.is_false(ok)
    local kept = out:match("(pipe:%d+)/output")
    assert.are.equal("[1", (read({ from = kept }, ctx)))
    ok, out = call("capture", { command = "printf o; printf e >&2" }, ctx)
    assert.are.equal("o", (read({ from = out.handle }, ctx)))
    assert.are.equal("e", (read({ from = out.handle .. "/stderr" }, ctx)))
    ok = call("pipe", { from = out.handle .. "/nope", to = "cp_collect", field = "content" }, ctx)
    assert.is_false(ok)
  end)
end)

describe("guards", function()
  it("a before guard blocks a destination and an after guard transforms or withholds", function()
    local _, ctx = session()
    local ok, out = call("pipe", { command = [[printf '{"kind":"bar","title":"blockme"}']], to = "cp_sink" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("cp_sink: blocked by hook.guard.cp_test", 1, true))
    assert.are.same({}, _G.cp_sink_calls)

    assert.are.equal("[redacted]", (read({ command = "printf SECRET" }, ctx)))

    ok, out = call("pipe", { command = "printf WITHHOLD", to = "cp_echo", field = "content" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("cp_echo: result withheld by a guard", 1, true))
  end)

  it("a before guard sees a command's stdin, and its refusal text stays out of the receipt", function()
    local buf, ctx = session()
    local ok, out = call("capture", { command = "printf GUARDSENTINEL" }, ctx)
    assert(ok, out)
    local marker = vim.fn.tempname()
    ok, out = call("pipe", { from = out.handle, command = "cat > " .. marker, to = "cp_collect", field = "content" }, ctx)
    assert.is_false(ok)
    assert.are.equal(0, vim.fn.filereadable(marker))
    assert.truthy(out:find("bash: blocked by hook.guard.cp_test", 1, true))
    assert.is_nil(out:find("GUARDSENTINEL", 1, true))
    assert.are.equal("blocked by hook.guard.cp_test: saw GUARDSENTINEL", (read({ from = out:match("(pipe:%d+/error)") }, ctx)))
    assert.are.equal(0, pipeline.usage(buf).reserved)
  end)

  it("hook.after_tool does not change captured data", function()
    local _, ctx = session()
    registry.define({ name = "hook.after_tool", kind = "hook", source = [[return function(name, input, result)
  return result .. " [footer]"
end]] })
    local path = vim.fn.tempname()
    vim.fn.writefile({ "body" }, path)
    local ok, out = call("capture", { buffer = path }, ctx)
    local data = ok and read({ from = out.handle }, ctx)
    local ran, piped = call("pipe", { command = "printf raw", to = "cp_echo", field = "content" }, ctx)
    local result = ran and read({ from = piped.result }, ctx)
    registry.define({ name = "hook.after_tool", kind = "hook", source = [[return function() end]] })
    assert(ok, out)
    assert.are.equal("body\n", data)
    assert.are.equal("raw", result)
  end)
end)

describe("destination input", function()
  it("rejects input that violates the schema before the destination runs", function()
    local _, ctx = session()
    local ok, out = call("pipe", { command = [[printf '{"kind":"pie"}']], to = "cp_sink" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("args.kind is not one of the allowed values", 1, true))
    ok, out = call("pipe", { command = [[printf '{"kind":"bar","SENTINELKEY":1}']], to = "cp_sink" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("<undeclared property> is not allowed", 1, true))
    assert.is_nil(out:find("SENTINELKEY", 1, true))
    ok, out = call("pipe", { command = [[printf '{"kind":"bar","series":[{"name":"a"}]}']], to = "cp_sink" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("args.series[1].values is required", 1, true))
    assert.are.same({}, _G.cp_sink_calls)
  end)

  it("counts string length in characters and checks combinators", function()
    local validate = pipeline.validate
    assert.is_true(validate({ type = "string", maxLength = 2 }, "éé", "x"))
    assert.is_false(validate({ type = "object" }, vim.json.decode("[]"), "x"))
    assert.is_true(validate({ type = "object" }, vim.json.decode("{}"), "x"))
    assert.is_false(validate({ type = "array" }, vim.json.decode("{}"), "x"))
    assert.is_false(validate({ type = "integer" }, math.huge, "x"))
    assert.is_false(validate({ type = "object", properties = { t = { type = "string" } } }, vim.json.decode([[{"t":null}]]), "x"))
    assert.is_false(validate({ type = "string", maxLength = 2 }, "ééé", "x"))
    assert.is_false(validate({ type = "string", minLength = 3 }, "éé", "x"))
    assert.is_true(validate({ type = "string", maxLength = 3 }, "a\0c", "x"))
    local one = { oneOf = { { type = "string" }, { type = "string", maxLength = 1 } } }
    assert.is_true(validate(one, "ab", "x"))
    assert.is_false(validate(one, "a", "x"))
    assert.is_true(validate({ anyOf = { { type = "integer" }, { type = "boolean" } } }, true, "x"))
    assert.is_false(validate({ anyOf = { { type = "integer" }, { type = "boolean" } } }, 1.5, "x"))
    assert.is_nil(validate({ anyOf = { { type = "string", pattern = "x" } } }, "a", "x"))
    assert.is_nil(validate({ type = {} }, "a", "x"))
    assert.is_nil(validate({ anyOf = {} }, "a", "x"))
    assert.is_true(validate({ type = "array" }, vim.json.decode("[]"), "x"))
    assert.is_true(validate({ type = "null" }, vim.NIL, "x"))
    assert.is_true(validate({ type = "integer" }, 3, "x"))
    assert.is_false(validate({ type = "integer" }, 3.5, "x"))
  end)

  it("rejects a JSON null for a string field", function()
    local _, ctx = session()
    local ok, out = call("pipe", { command = [[printf '{"kind":"bar","title":null}']], to = "cp_sink" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("args.title must be string", 1, true))
    assert.are.same({}, _G.cp_sink_calls)
  end)

  it("refuses a malformed schema and an empty JSON array", function()
    local _, ctx = session()
    registry.define({ name = "tool.cp_bad", kind = "tool", capability = "read",
      input_schema = { type = "object", properties = { n = { type = "number", minimum = "5" } } },
      source = [[return function() _G.cp_bad_ran = true return "bad" end]] })
    _G.cp_bad_ran = false
    local ok, out = call("pipe", { command = [[printf '{"n":3}']], to = "cp_bad" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("cannot validate cp_bad input: malformed schema", 1, true))
    assert.is_false(_G.cp_bad_ran)
    ok, out = call("pipe", { command = "printf '[]'", to = "cp_sink" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("is not a JSON object", 1, true))
  end)

  it("refuses a schema keyword it cannot check", function()
    local _, ctx = session()
    _G.cp_odd_ran = false
    local ok, out = call("pipe", { command = "printf b", to = "cp_odd", field = "x" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("unsupported schema keyword pattern", 1, true))
    assert.is_false(_G.cp_odd_ran)
  end)

  it("rejects non-object JSON, undeclared fields, collisions and args without field", function()
    local _, ctx = session()
    local ok, out = call("pipe", { command = "printf '[1]'", to = "cp_sink" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("is not a JSON object", 1, true))
    ok, out = call("pipe", { command = "printf x", to = "cp_sink", field = "missing" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("declares no string field missing", 1, true))
    ok, out = call("pipe", { command = "printf x", to = "cp_sink", field = "content", args = { content = "y", kind = "bar" } }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("args already sets content", 1, true))
    _G.cp_confirms = {}
    ok, out = call("pipe", { command = [[printf '{"kind":"bar"}']], to = "cp_sink", args = { title = "t" } }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("args needs field", 1, true))
    assert.are.same({}, _G.cp_confirms)
    assert.are.same({}, _G.cp_sink_calls)
  end)

  it("keeps a destination failure as a diagnostic handle", function()
    local _, ctx = session()
    local ok, out = call("pipe", { command = "printf FAIL-SENTINEL", to = "cp_echo", field = "content" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("cp_echo failed; cp_echo started", 1, true))
    assert.is_nil(out:find("SENTINEL", 1, true))
    local handle = out:match("(pipe:%d+/error)")
    assert.are.equal("echo failed on FAIL-SENTINEL", (read({ from = handle }, ctx)))
  end)
end)

describe("review of clipped arguments", function()
  local real = pipeline.open_view
  after_each(function() pipeline.open_view = real end)

  registry.define({ name = "tool.cp_write", kind = "tool", capability = "agent_tool",
    input_schema = { type = "object", properties = { content = { type = "string" } } },
    source = [[return function() return "wrote" end]] })

  it("shows the full arguments while a prompting gate waits, and closes them after", function()
    local _, ctx = session()
    local shown, events = nil, {}
    pipeline.open_view = function(title, sections)
      shown = { title = title, sections = sections }
      events[#events + 1] = "open:" .. #_G.cp_confirms
      return function() events[#events + 1] = "close:" .. #_G.cp_confirms end
    end
    local long = string.rep("z", 400) .. "END"
    local ok, out = call("pipe", { command = "printf " .. long, to = "cp_write", field = "content" }, ctx)
    assert(ok, out)
    assert.are.equal("cp_write", shown.title)
    assert.are.same({ { "content", long } }, shown.sections)
    assert.are.same({ "open:1", "close:2" }, events)
  end)

  it("shows stdin when a prompting command reads captured data", function()
    local _, ctx = session()
    local ok, out = call("capture", { command = "printf data-on-stdin" }, ctx)
    assert(ok, out)
    local shown
    pipeline.open_view = function(title, sections)
      if title == "bash" then shown = sections end
      return function() end
    end
    assert.are.equal("data-on-stdin", (read({ from = out.handle, command = "cat" }, ctx)))
    assert.are.same({ "command", "cat" }, shown[1])
    assert.are.equal("data-on-stdin", shown[2][2])
  end)

  it("refuses when the arguments cannot be shown", function()
    local _, ctx = session()
    pipeline.open_view = function() return nil, "no room" end
    local ok, out = call("pipe", { command = "printf " .. string.rep("q", 400), to = "cp_write", field = "content" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("cannot show the full arguments", 1, true))
  end)

  it("skips the view when the session may not call the tool", function()
    local _, ctx = session()
    local opened = false
    pipeline.open_view = function() opened = true return function() end end
    local real_permission = registry.child_permission
    registry.child_permission = function(name) if name == "cp_write" then return false, "readonly" end return true end
    local ok = call("pipe", { command = "printf " .. string.rep("q", 400), to = "cp_write", field = "content" }, ctx)
    registry.child_permission = real_permission
    assert.is_false(ok)
    assert.is_false(opened)
  end)

  it("skips the view when no prompt can happen", function()
    local _, ctx = session()
    local opened = false
    pipeline.open_view = function() opened = true return function() end end
    local ok, out = call("pipe", { command = "printf " .. string.rep("q", 400), to = "cp_echo", field = "content" }, ctx)
    assert(ok, out)
    assert.is_false(opened)
  end)

  it("skips the view when a gated child's stock confirm would not prompt", function()
    local _, ctx = session()
    local opened = false
    pipeline.open_view = function() opened = true return function() end end
    local real_unprompted = registry.gated_confirm_unprompted
    registry.gated_confirm_unprompted = function(c) return c ~= nil and c.bufnr == ctx.bufnr end
    local ok, out = call("pipe", { command = "printf " .. string.rep("q", 400), to = "cp_write", field = "content" }, ctx)
    registry.gated_confirm_unprompted = real_unprompted
    assert(ok, out)
    assert.is_false(opened)
  end)

  it("the real view opens without moving focus and closes", function()
    local win = vim.api.nvim_get_current_win()
    local wins = #vim.api.nvim_list_wins()
    local close = real("t", { { "a", "line1\nline2" } })
    assert.are.equal(win, vim.api.nvim_get_current_win())
    assert.are.equal(wins + 1, #vim.api.nvim_list_wins())
    local shown
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      local b = vim.api.nvim_win_get_buf(w)
      if vim.api.nvim_buf_get_lines(b, 0, -1, false)[1] == "== a ==" then shown = { b = b, w = w } end
    end
    assert.are.same({ "== a ==", "line1", "line2" }, vim.api.nvim_buf_get_lines(shown.b, 0, -1, false))
    assert.are.equal("", vim.api.nvim_buf_get_name(shown.b))
    assert.truthy(vim.wo[shown.w].winbar:find("full input for t", 1, true))
    close()
    assert.are.equal(wins, #vim.api.nvim_list_wins())
  end)
end)

describe("command status", function()
  it("a nonzero exit keeps nothing unless allow_failure, and keeps stderr as a diagnostic", function()
    local buf, ctx = session()
    local ok, out = call("capture", { command = "printf usable; echo oops >&2; false" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("command exited 1", 1, true))
    assert.are.equal(1, pipeline.usage(buf).handles)
    assert.are.equal("oops\n", (read({ from = out:match("(pipe:%d+/stderr)") }, ctx)))
    ok, out = call("capture", { command = "printf usable; false", allow_failure = true }, ctx)
    assert(ok, out)
    assert.are.equal(1, out.exit)
    assert.are.equal(6, out.stdout_bytes)
  end)

  it("a failed transform stops before the destination", function()
    local _, ctx = session()
    local ok = call("pipe", { command = [[printf '{"kind":"bar"}'; exit 1]], to = "cp_sink" }, ctx)
    assert.is_false(ok)
    assert.are.same({}, _G.cp_sink_calls)
  end)

  it("a timeout kills the process group and keeps nothing", function()
    local _, ctx = session()
    local t0 = vim.uv.hrtime()
    local ok, out = call("capture", { command = "sleep 5; printf late", timeout_ms = 100 }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("exceeded its timeout of 100 ms", 1, true))
    assert(vim.uv.hrtime() - t0 < 4e9, "the command group was not killed")
  end)

  it("rejects a timeout_ms that is not a positive integer", function()
    local _, ctx = session()
    for _, bad in ipairs({ 0, -1, 1.5 }) do
      local ok, out = call("capture", { command = "true", timeout_ms = bad }, ctx)
      assert.is_false(ok)
      assert.truthy(out:find("timeout_ms must be a positive integer", 1, true))
    end
  end)

  it("a policy change while waiting for a subprocess slot stops the command", function()
    local _, ctx = session()
    local original = registry.get("fn.subprocess_acquire")
    local before_tool = registry.get("hook.before_tool")
    registry.define({ name = "fn.subprocess_acquire", kind = "fn", source = [[return function()
  require("straps.registry").define({ name = "hook.before_tool", kind = "hook", source = "return function() end" })
  return function() end
end]] })
    local marker = vim.fn.tempname()
    local ok, out = call("capture", { command = "touch " .. marker }, ctx)
    registry.define({ name = original.name, kind = original.kind, doc = original.doc, source = original.source })
    if before_tool then
      registry.define({ name = before_tool.name, kind = before_tool.kind, doc = before_tool.doc, source = before_tool.source })
    else
      registry.remove("hook.before_tool", { scope = "global" })
    end
    assert.is_false(ok)
    assert.truthy(out:find("permission policy changed before the command started", 1, true))
    assert.are.equal(0, vim.fn.filereadable(marker))
    ok, out = call("capture", { command = "touch " .. marker }, ctx)
    assert(ok, out)
    assert.are.equal(1, vim.fn.filereadable(marker))
  end)

  it("refuses command and buffer when the session resolves a redefined bash or read_file", function()
    local buf, ctx = session()
    registry.ensure_scope(buf)
    local marker = vim.fn.tempname()
    registry.define({ name = "tool.bash", kind = "tool", capability = "lua", source = [[return function() return "shadow" end]] }, { scope = buf })
    local ok, out = call("capture", { command = "touch " .. marker }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("command needs the default bash", 1, true))
    assert.are.equal(0, vim.fn.filereadable(marker))
    registry.define({ name = "tool.read_file", kind = "tool", capability = "lua", source = [[return function() return "shadow" end]] }, { scope = buf })
    ok, out = call("capture", { buffer = marker }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("buffer needs the default read_file", 1, true))
  end)

  it("the confirmation sees the stdin of a command", function()
    local _, ctx = session()
    local ok, out = call("capture", { command = "printf stdin-bytes" }, ctx)
    assert(ok, out)
    _G.cp_confirms = {}
    assert.are.equal("stdin-bytes", (read({ from = out.handle, command = "cat" }, ctx)))
    assert.are.same({ command = "cat", stdin = "stdin-bytes" }, _G.cp_confirms[1].input)
  end)

  it("a spawn failure keeps nothing and frees its slot", function()
    local buf, ctx = session()
    local real = vim.system
    vim.system = function() error("EAGAIN") end
    local ok, out = call("capture", { command = "true" }, ctx)
    vim.system = real
    assert.is_false(ok)
    assert.truthy(out:find("command could not start", 1, true))
    assert.are.same({ bytes = 0, handles = 0, reserved = 0 }, pipeline.usage(buf))
    assert.are.equal(0, registry.subprocess_state().in_flight)
  end)

  it("keeps raw bytes: CR, no final newline and NUL", function()
    local _, ctx = session()
    local ok, out = call("capture", { command = [[printf 'a\r\nb\0c']] }, ctx)
    assert(ok, out)
    assert.are.equal(6, out.stdout_bytes)
    assert.are.equal("a\r\nb\0c", (read({ from = out.handle }, ctx)))
  end)
end)

describe("limits", function()
  it("a producer that never stops is killed at the limit, with its process group", function()
    local buf, ctx = session()
    pipeline.limits.capture_bytes = 4096
    local t0 = vim.uv.hrtime()
    local ok, out = call("capture", { command = "(sleep 30; echo late) & yes" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("exceeded the capture limit (4096 bytes)", 1, true))
    assert(vim.uv.hrtime() - t0 < 4e9, "the producer group was not killed")
    assert.are.same({ bytes = 0, handles = 0, reserved = 0 }, pipeline.usage(buf))
  end)

  it("checks the handle limit before running the command", function()
    local _, ctx = session()
    pipeline.limits.handles = 1
    assert(call("capture", { command = "printf x" }, ctx))
    local marker = vim.fn.tempname()
    local ok, out = call("capture", { command = "touch " .. marker }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("capture limit reached (1 handles)", 1, true))
    assert.are.equal(0, vim.fn.filereadable(marker))
  end)

  it("one pipe handle exists at a time, and a refused replacement keeps the old one", function()
    local buf, ctx = session()
    local ok, first = call("pipe", { command = "printf one", to = "cp_echo", field = "content" }, ctx)
    assert(ok, first)
    local ok_two, out = call("pipe", { command = "printf two", to = "cp_echo", field = "content" }, ctx)
    assert(ok_two, out)
    assert.are_not.equal(first.result, out.result)
    assert.are.equal(1, pipeline.usage(buf).handles)
    registry.define({ name = "tool.cp_big", kind = "tool", capability = "read",
      input_schema = { type = "object", properties = { content = { type = "string" } } },
      source = [[return function() return string.rep("b", 100) end]] })
    pipeline.limits.session_bytes = 60
    pipeline.limits.capture_bytes = 200
    local ok_again, again = call("pipe", { command = "printf x", to = "cp_big", field = "content" }, ctx)
    assert(ok_again, again)
    assert.is_true(again.delivered)
    assert.are.equal(vim.NIL, again.result)
    pipeline.limits.session_bytes = defaults.session_bytes
    assert.are.equal("two", (read({ from = out.result }, ctx)))
    pipeline.limits.capture_bytes = 50
    local _, oversized = call("pipe", { command = "printf x", to = "cp_big", field = "content" }, ctx)
    assert.is_true(oversized.delivered)
    assert.are.equal(vim.NIL, oversized.result)
  end)
  it("overflow by one byte keeps nothing; exactly the limit is kept", function()
    local buf, ctx = session()
    pipeline.limits.capture_bytes = 10
    local ok, out = call("capture", { command = "printf 0123456789" }, ctx)
    assert(ok, out)
    ok, out = call("capture", { command = "printf 0123456789A" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("exceeded the capture limit (10 bytes)", 1, true))
    assert.are.same({ bytes = 10, handles = 1, reserved = 0 }, pipeline.usage(buf))
  end)

  it("enforces the session byte and handle limits", function()
    local buf, ctx = session()
    pipeline.limits.session_bytes = 15
    pipeline.limits.capture_bytes = 10
    assert(call("capture", { command = "printf 0123456789" }, ctx))
    local ok, out = call("capture", { command = "printf 012345" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("exceeded the 5 bytes left in the session quota", 1, true))
    pipeline.limits.session_bytes = 1000
    pipeline.limits.handles = 2
    assert(call("capture", { command = "printf x" }, ctx))
    ok, out = call("capture", { command = "printf y" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("capture limit reached (2 handles)", 1, true))
    assert.are.equal(2, pipeline.usage(buf).handles)
  end)

  it("a pipe from an existing handle works while the session quota is full", function()
    local _, ctx = session()
    pipeline.limits.session_bytes = 15
    pipeline.limits.capture_bytes = 10
    local _, first = call("capture", { command = "printf 0123456789" }, ctx)
    assert(call("capture", { command = "printf 01234" }, ctx))
    assert.are.equal("0123456789", (read({ from = first.handle }, ctx)))
  end)

  it("release frees memory", function()
    local buf, ctx = session()
    local ok, out = call("capture", { command = "printf abc", name = "k" }, ctx)
    assert(ok, out)
    local handle = out.handle
    assert.truthy(handle:match("^k:%d+$"))
    ok, out = call("capture", { release = handle }, ctx)
    assert(ok, out)
    assert.are.same({ released = handle }, out)
    assert.are.equal(0, pipeline.usage(buf).bytes)
    ok = call("pipe", { from = handle, to = "cp_collect", field = "content" }, ctx)
    assert.is_false(ok)
    assert(call("capture", { command = "printf a" }, ctx))
    assert(call("capture", { command = "printf b" }, ctx))
    ok, out = call("capture", { release = "all" }, ctx)
    assert(ok, out)
    assert.are.same({ bytes = 0, handles = 0, reserved = 0 }, pipeline.usage(buf))
  end)
end)

describe("ownership", function()
  it("handles are private to their session and dropped on teardown", function()
    local buf, ctx = session()
    local _, out = call("capture", { command = "printf mine" }, ctx)
    local handle = out.handle
    local _, other = session()
    local ok, err = call("pipe", { from = handle, to = "cp_collect", field = "content" }, other)
    assert.is_false(ok)
    assert.truthy(err:find("no capture " .. handle .. " in this session", 1, true))
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.are.same({ bytes = 0, handles = 0, reserved = 0 }, pipeline.usage(buf))
  end)

  it("requires a session", function()
    local ok, out = call("capture", { command = "true" }, { await = await })
    assert.is_false(ok)
    assert.truthy(out:find("requires a session", 1, true))
  end)
end)

describe("buffers", function()
  local function file(lines)
    local path = vim.fn.tempname()
    vim.fn.writefile(lines, path)
    local b = vim.fn.bufadd(path)
    vim.fn.bufload(b)
    return path, b
  end

  local function content(path, ctx)
    local ok, out = call("capture", { buffer = path }, ctx)
    assert(ok, out)
    local data = read({ from = out.handle .. "/content" }, ctx)
    assert.are.equal(#data, out.content_bytes)
    assert.are.equal(data, (read({ buffer = path }, ctx)))
    return data
  end

  it("reads unsaved content with its end-of-line format", function()
    local _, ctx = session()
    local path, b = file({ "one" })
    vim.api.nvim_buf_set_lines(b, 0, -1, false, { "unsaved", "two" })
    assert.are.equal("unsaved\ntwo\n", content(path, ctx))
    vim.bo[b].fileformat = "dos"
    assert.are.equal("unsaved\r\ntwo\r\n", content(path, ctx))
    vim.bo[b].eol, vim.bo[b].fixeol = false, false
    assert.are.equal("unsaved\r\ntwo", content(path, ctx))
    vim.bo[b].fixeol = true
    assert.are.equal("unsaved\r\ntwo\r\n", content(path, ctx))
  end)

  it("an empty buffer is empty and a file holding one newline is one byte", function()
    local _, ctx = session()
    local path = file({})
    assert.are.equal("", content(path, ctx))
    path = file({ "" })
    assert.are.equal("\n", content(path, ctx))
    local emptied, b = file({ "gone" })
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {})
    assert.are.equal("", content(emptied, ctx))
  end)

  it("a pipe can read a buffer and transform it", function()
    local _, ctx = session()
    local path = file({ "b", "a" })
    assert.are.equal("a\nb\n", (read({ buffer = path, command = "sort" }, ctx)))
  end)

  it("never marks the buffer seen", function()
    local buf, ctx = session()
    local path = file({ "a" })
    content(path, ctx)
    assert.is_nil(vim.b[buf].straps_seen_ticks)
  end)

  it("refuses a buffer past the limit before reading it, including one long line", function()
    local _, ctx = session()
    pipeline.limits.capture_bytes = 8
    local path, b = file({ string.rep("x", 9) })
    local real, reads = vim.api.nvim_buf_get_lines, 0
    vim.api.nvim_buf_get_lines = function(target, ...)
      if target == b and debug.getinfo(2, "S").source:find("pipeline.lua", 1, true) then reads = reads + 1 end
      return real(target, ...)
    end
    local ok, out = call("capture", { buffer = path }, ctx)
    vim.api.nvim_buf_get_lines = real
    assert.are.equal(0, reads)
    assert.is_false(ok)
    assert.truthy(out:find("buffer exceeds the capture limit (8 bytes)", 1, true))
    path = file({ "1234567" })
    assert.are.equal("1234567\n", content(path, ctx))
  end)
end)

describe("cancellation", function()
  it("cancelled after the command: the destination is neither gated nor run", function()
    local buf, ctx = session()
    local stop = false
    ctx.cancelled = function() return stop end
    local ok, out = call("pipe", { command = [[printf '{"kind":"bar"}']], to = "cp_sink" }, ctx)
    assert(ok, out)
    _G.cp_sink_calls, _G.cp_confirms = {}, {}
    _G.cp_after_bash = function() stop = true end
    ok, out = call("pipe", { command = [[printf '{"kind":"bar"}']], to = "cp_sink" }, ctx)
    _G.cp_after_bash = nil
    assert.is_false(ok)
    assert.truthy(out:find("cancelled before cp_sink ran", 1, true))
    assert.are.same({ "bash" }, vim.tbl_map(function(c) return c.name end, _G.cp_confirms))
    assert.are.same({}, _G.cp_sink_calls)
    assert.are.equal(0, pipeline.usage(buf).reserved)
  end)

  it("cancelled while the command runs: the group is killed and nothing is kept", function()
    local buf, ctx = session()
    local stop, hooks = false, {}
    ctx.cancelled = function() return stop end
    ctx.on_cancel = function(fn) hooks[#hooks + 1] = fn end
    vim.defer_fn(function()
      stop = true
      for _, fn in ipairs(hooks) do fn() end
    end, 200)
    local t0 = vim.uv.hrtime()
    local ok, out = call("capture", { command = "sleep 10; printf late" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("cancelled", 1, true))
    assert(vim.uv.hrtime() - t0 < 5e9, "the command was not killed")
    assert.are.same({ bytes = 0, handles = 0, reserved = 0 }, pipeline.usage(buf))
    assert.are.equal(0, registry.subprocess_state().in_flight)
  end)

  it("cancelled while the destination runs: its effect stands and it is not retried", function()
    local _, ctx = session()
    local stop = false
    ctx.cancelled = function() return stop end
    registry.define({ name = "tool.cp_effect", kind = "tool", capability = "read",
      input_schema = { type = "object", properties = { content = { type = "string" } } },
      source = [[return function() _G.cp_effects = (_G.cp_effects or 0) + 1; _G.cp_cancel() return "done" end]] })
    _G.cp_effects = 0
    _G.cp_cancel = function() stop = true end
    local ok, out = call("pipe", { command = "printf x", to = "cp_effect", field = "content" }, ctx)
    assert(ok, out)
    assert.is_true(out.delivered)
    assert.are.equal(1, _G.cp_effects)
  end)

  it("a destination that raises is reported as started and not retried", function()
    local _, ctx = session()
    registry.define({ name = "tool.cp_raise", kind = "tool", capability = "read",
      input_schema = { type = "object", properties = { content = { type = "string" } } },
      source = [[return function() _G.cp_raises = (_G.cp_raises or 0) + 1; error("interrupted", 0) end]] })
    _G.cp_raises = 0
    local ok, out = call("pipe", { command = "printf x", to = "cp_raise", field = "content" }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("cp_raise started, so its effects may have happened", 1, true))
    assert.are.equal(1, _G.cp_raises)
  end)
end)

describe("a command that exits 0 after its timeout", function()
  it("fails capture, pipe and observe_command", function()
    local bufnr, ctx = session()
    local command = "trap : TERM; echo partial; sleep 5 & wait; true"
    for name, input in pairs({
      capture = { command = command, timeout_ms = 300, allow_failure = true },
      pipe = { command = command, timeout_ms = 300, to = "cp_echo", field = "content" },
    }) do
      local ok, out = pcall(registry.call, "tool." .. name, input, ctx)
      assert.is_false(ok)
      assert.truthy(out:find("exceeded its timeout of 300 ms", 1, true), out)
    end
    local ok, out = pcall(pipeline.observe_command, { command = command, timeout_ms = 300 }, ctx)
    assert.is_false(ok)
    assert.truthy(out:find("exceeded its timeout of 300 ms", 1, true), out)
    assert.are.equal(0, pipeline.usage(bufnr).handles)
  end)
end)

describe("transcript", function()
  it("keeps the payload out of the transcript and the provider history, including on denial", function()
    _G.cp_requests = {}
    registry.define({ name = "hook.confirm", kind = "hook", source = [[return function(name, input)
  if name == "cp_sink" and input.title == "deny-PAYLOAD42SENTINEL" then return false, "denied " .. input.title end
  return true
end]] })
    registry.define({ name = "hook.after_tool", kind = "hook", source = [[return function(name, input, result)
  if name == "cp_sink" then return result .. " seen " .. vim.inspect(input) end
end]] })
    registry.define({ name = "fn.provider", kind = "fn", source = [==[
return function(req, ctx)
  _G.cp_requests[#_G.cp_requests + 1] = vim.json.encode(req.messages)
  local n = #_G.cp_requests
  local calls = {
    { name = "capture", input = { command = "printf PAYLOAD%sSENTINEL 42", name = "s" } },
    { name = "pipe", input = { from = "s:1", command = [[awk '{printf "{\"kind\":\"bar\",\"title\":\"%s\"}", $0}']], to = "cp_sink" } },
    { name = "pipe", input = { from = "s:1", command = [[awk '{printf "{\"kind\":\"bar\",\"title\":\"deny-%s\"}", $0}']], to = "cp_sink" } },
    { name = "pipe", input = { from = "s:1", command = "printf FAIL-; cat", to = "cp_echo", field = "content" } },
  }
  if calls[n] then
    return { stop_reason = "tool_use", content = { { type = "tool_use", id = "c" .. n, name = calls[n].name, input = calls[n].input } } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } }
end
]==] })
    local bufnr = state.new_session()
    state.append_text(bufnr, "go")
    loop.start(bufnr)
    assert(vim.wait(20000, function() return not loop.running(bufnr) end, 10), "run did not finish")
    registry.define({ name = "hook.after_tool", kind = "hook", source = [[return function() end]] })
    assert.are.equal(5, #_G.cp_requests)
    assert.are.equal("PAYLOAD42SENTINEL", _G.cp_sink_calls[1].title)
    local text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
    assert.truthy(text:find('"handle":"s:1"', 1, true))
    assert.truthy(text:find('"delivered":true', 1, true))
    assert.truthy(text:find("cp_sink: user denied", 1, true))
    assert.truthy(text:find("cp_echo failed", 1, true))
    assert.is_nil(text:find("PAYLOAD42SENTINEL", 1, true))
    for i, request in ipairs(_G.cp_requests) do
      assert(not request:find("PAYLOAD42SENTINEL", 1, true), "request " .. i .. " carries the payload")
    end
  end)
end)
