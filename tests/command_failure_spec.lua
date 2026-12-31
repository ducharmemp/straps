local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
local straps = require("straps").setup({})
straps.config.session_dir = vim.fn.tempname()
straps.config.stall_limit = 6
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")

registry.define({ name = "hook.confirm", kind = "hook", source = "return function() return true end" })
registry.define({ name = "hook.guard.command_test", kind = "hook", source = [[return function(op, name, input, result)
  if name ~= "run_quickfix" then return end
  if op == "before" and input.command == "echo blocked" then return false, "blocked test command" end
  if op == "after" and result:find("private text", 1, true) then return false, "withheld test output" end
end]] }, { scope = "global" })

local function context()
  return {
    bufnr = state.new_session(),
    on_cancel = function() return function() end end,
    await = function(start)
      local result
      start(function(...) result = { ... } end)
      assert(vim.wait(15000, function() return result ~= nil end, 5), "command did not finish")
      return unpack(result)
    end,
  }
end

local function call(name, input, ctx)
  return registry.call("tool." .. name, input, ctx)
end

local function failure(name, input, ctx)
  local ok, text = pcall(call, name, input, ctx)
  assert.is_false(ok)
  return text
end

local function command(text)
  return { command = text, open = false, errorformat = "%f:%l: %m" }
end

for _, name in ipairs({ "bash", "run_quickfix", "run_in_terminal" }) do
  it(name .. " returns exit 0 and raises the exit 1 output", function()
    local ctx = context()
    assert.matches("^exit code: 0\n", call(name, command("true"), ctx))
    local text = failure(name, command("echo test.lua:1: failed-check; exit 1"), ctx)
    assert.matches("^exit code: 1\n", text)
    assert.matches("failed-check", text, 1, true)
  end)

  it(name .. " raises the timeout note without recording an ordinary exit", function()
    local ctx, input = context(), command("exec sleep 20")
    local exit
    ctx.note_command_exit = function(code) exit = code end
    input.timeout_ms = 150
    local text = failure(name, input, ctx)
    local note = name == "run_in_terminal" and "stopped" or "killed"
    assert.matches("^exit code: [^\n]*%(" .. note .. ": exceeded timeout of 150 ms%)\n", text)
    assert.is_nil(exit)
  end)

  it(name .. " raises on a signal", function()
    local ctx, exit = context(), nil
    ctx.note_command_exit = function(code) exit = code end
    local text = failure(name, command("kill -TERM $$"), ctx)
    if name == "run_in_terminal" then
      assert.matches("^exit code: 143\n", text)
      assert.equals(143, exit)
    else
      assert.matches("^exit code: [^\n]*%(killed by signal 15%)\n", text)
      assert.is_nil(exit)
    end
  end)
end

for _, name in ipairs({ "bash", "run_quickfix" }) do
  it(name .. " raises the spawn error", function()
    local ctx, system = context(), vim.system
    vim.system = function() error("spawn failed here", 0) end
    local ok, text = pcall(call, name, command("true"), ctx)
    vim.system = system
    assert.is_false(ok)
    assert.matches("could not spawn: spawn failed here", text, 1, true)
  end)
end

it("bash raises the output it kept when it killed the command", function()
  local ctx, exit = context(), nil
  ctx.note_command_exit = function(code) exit = code end
  local text = failure("bash", command("exec yes retained"), ctx)
  assert.matches("^exit code: [^\n]*%(killed: output exceeded 262144 bytes%)\n", text)
  assert.matches("retained", text)
  assert.is_nil(exit)
end)

it("bash refuses cat and accepts shell checks that exit 0", function()
  local ctx = context()
  assert.matches("^bash: refusing", failure("bash", command("cat file"), ctx))
  for _, check in ipairs({ "! false", "false || true" }) do
    assert.matches("^exit code: 0\n", call("bash", command(check), ctx))
  end
end)

it("run_quickfix lists both findings before raising", function()
  local ctx = context()
  local input = command("printf 'a.lua:7:2: first\\nb.lua:8:3: second\\n'; exit 1")
  input.errorformat = "%f:%l:%c: %m"
  local text = failure("run_quickfix", input, ctx)
  local items = require("straps.findings").get_locations(ctx.bufnr)
  assert.equals(2, #items)
  for i, message in ipairs({ "first", "second" }) do
    assert.equals(message, items[i].text)
    assert.equals(i + 6, items[i].lnum)
    assert.matches(message, text)
  end
end)

it("show_terminal opens the failed job's buffer", function()
  local ctx = context()
  local text = failure("run_in_terminal", command("exit 1"), ctx)
  local buf = assert(tonumber(text:match("terminal buffer (%d+)")))
  call("show_terminal", {}, ctx)
  local win = vim.fn.bufwinid(buf)
  assert.is_true(win > 0)
  vim.api.nvim_win_close(win, true)
end)

local function wrapper(name, source, read)
  registry.define({ name = "tool." .. name, kind = "tool", capability = "agent_tool", source = source, read = read })
end

wrapper("check", [[return function(input, ctx) return require("straps.registry").call("tool.run_quickfix", input, ctx) end]])
wrapper("read_check", [[return function(input, ctx)
  table.insert(_G.command_test.recorders, ctx.note_command_exit)
  return require("straps.registry").call("tool.bash", input)
end]], true)
wrapper("child_check", [[return function(input, ctx)
  local results = ctx.run_parallel({ function(child) return require("straps.registry").call("tool.bash", input, child) end })
  if not results[1].ok then error(results[1].value, 0) end
end]])

it("a check that returns run_quickfix raises its output", function()
  assert.matches("^exit code: 1\n", failure("check", command("exit 1"), context()))
end)

registry.define({ name = "fn.provider", kind = "fn", source = [[return function()
  local test = _G.command_test
  test.turn = test.turn + 1
  if test.turn > test.limit then return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } } end
  local blocks = {}
  for i, cmd in ipairs(test.commands(test.turn)) do
    blocks[i] = { type = "tool_use", id = "t" .. test.turn .. "_" .. i, name = test.name, input = { command = cmd } }
  end
  return { stop_reason = "tool_use", content = blocks }
end]] })
registry.define({ name = "hook.on_run_end.command_test", kind = "hook", source = [[return function(_, reason)
  _G.command_test.reason = reason
end]] })
registry.define({ name = "hook.on_progress", kind = "hook", source = [[return function(ev)
  if ev.type == "tool" and ev.parallel then _G.command_test.parallel = _G.command_test.parallel + 1 end
end]] })

local function run(name, limit, commands, reason)
  local test = { name = name, turn = 0, limit = limit, commands = commands, parallel = 0, recorders = {} }
  _G.command_test = test
  local buf = state.new_session()
  state.append_text(buf, "check commands")
  loop.start(buf)
  assert(vim.wait(15000, function() return not loop.running(buf) end, 5), "run did not finish")
  _G.command_test = nil
  assert.equals(reason, test.reason)
  assert.equals(reason == "ok" and limit + 1 or limit, test.turn)
  local results, uses = {}, {}
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  for i, line in ipairs(lines) do
    if line:find("%%[straps:tool_use]%%", 1, true) == 1 then uses[#uses + 1] = i end
    if line:find("%%[straps:tool_result]%%", 1, true) == 1 then
      local attrs = vim.json.decode(line:match("{.*}"))
      assert.is_true(attrs.is_error)
      results[#results + 1] = { exit = attrs.exit, text = lines[i + 1] }
    end
  end
  assert.equals(limit * #commands(1), #results)
  return results, test, buf, uses
end

for _, name in ipairs({ "bash", "check", "child_check" }) do
  it(name .. " can run six different commands that exit 1", function()
    local results = run(name, 6, function(i) return { "echo " .. i .. "; exit 1" } end, "ok")
    for _, result in ipairs(results) do assert.equals("exit code: 1", result.text) end
  end)
end

for _, name in ipairs({ "bash", "read_check" }) do
  it(name .. " distinguishes command exits and refusals in one batch", function()
    local results, test = run(name, 6, function(i)
      return { "echo " .. i .. "; exit 1", "cat refused" .. i }
    end, "ok")
    assert.equals(name == "read_check" and 12 or 0, test.parallel)
    for i = 1, 12, 2 do
      assert.equals("exit code: 1", results[i].text)
      assert.matches("^bash: refusing", results[i + 1].text)
      if name == "read_check" then
        assert.is_function(test.recorders[i])
        assert.is_function(test.recorders[i + 1])
        assert.is_true(test.recorders[i] ~= test.recorders[i + 1])
      end
    end
  end)
  it(name .. " stalls when both calls in every batch are refusals", function()
    local results = run(name, 6, function(i) return { "cat left" .. i, "cat right" .. i } end, "stalled")
    for _, result in ipairs(results) do assert.matches("^bash: refusing", result.text) end
  end)
end

it("six repeats stall after the first exit 1", function()
  run("bash", 7, function() return { "exit 1" } end, "stalled")
end)

for _, prior in ipairs({ 0, 1 }) do
  it("six refusals stall after " .. prior .. " commands that exit 1", function()
    local results, _, buf, uses = run("bash", 6 + prior, function(i)
      return { i <= prior and "exit 1" or "cat file" .. i }
    end, "stalled")
    if prior == 1 then
      assert.equals(1, results[1].exit)
      assert.equals("exit 1", require("straps.ui")._fold_summary(buf, uses[1])[4][1])
    end
    for i = prior + 1, #results do
      assert.matches("^bash: refusing", results[i].text)
      assert.is_nil(results[i].exit)
    end
  end)
end

it("capture can keep a tool error while peek and tee reject it", function()
  local ctx = context()
  local input = { tool = "run_quickfix", args = command("echo test.lua:1: trouble; exit 1") }
  for _, name in ipairs({ "capture", "peek", "tee" }) do
    assert.matches("run_quickfix failed", failure(name, input, ctx))
  end
  input.allow_failure = true
  local saved = call("capture", input, ctx)
  local text = call("peek", { from = saved.handle }, ctx)
  assert.matches("exit code: 1", text)
  assert.matches("trouble", text)
end)

it("command sources keep their exit status", function()
  local ctx = context()
  local input = { command = "echo trouble; exit 1" }
  local text = call("peek", input, ctx)
  assert.equals(1, vim.json.decode(text:match("^[^\n]+")).exit)
  input.allow_failure = true
  assert.equals(1, call("capture", input, ctx).exit)
end)

it("capture keeps a bash refusal when allow_failure is true", function()
  local ctx = context()
  local saved = call("capture", { tool = "bash", args = { command = "cat file" }, allow_failure = true }, ctx)
  assert.matches("bash: refusing", call("peek", { from = saved.handle }, ctx))
end)

for _, allow in ipairs({ false, true }) do
  it("guards block capture before and after the tool with allow_failure=" .. tostring(allow), function()
    local ctx = context()
    local input = { tool = "run_quickfix", args = command("echo blocked"), allow_failure = allow }
    assert.matches("blocked", failure("capture", input, ctx))
    input.args = command("echo test.lua:1: private text; exit 1")
    local text = failure("capture", input, ctx)
    assert.matches("withheld", text)
    assert.is_nil(text:find("private text"))
  end)
end

it("capture rejects a tool replaced between approval and execution", function()
  local ctx, gate = context(), registry.gate_tool
  wrapper("replace_me", "return function() return 'original' end")
  registry.gate_tool = function(name, ...)
    local allowed, why, body, discard = gate(name, ...)
    if name == "replace_me" and allowed then wrapper(name, "return function() return 'replacement' end") end
    return allowed, why, body, discard
  end
  local ok, text = pcall(call, "capture", { tool = "replace_me", args = {}, allow_failure = true }, ctx)
  registry.gate_tool = gate
  assert.is_false(ok)
  local from = assert(text:match("pipe:%d+/error"))
  assert.matches("tool definition changed", call("peek", { from = from }, ctx))
end)

it("pipe and tee report a bash destination that exits 1", function()
  local ctx = context()
  local source = call("capture", { command = "printf false" }, ctx)
  assert.matches("bash failed", failure("pipe", { from = source.handle, to = "bash", field = "command" }, ctx))
  local text = call("tee", { from = source.handle, to = { { tool = "bash", field = "command" } } }, ctx)
  local dest = vim.json.decode(text:match("^[^\n]+")).outputs[1]
  assert.is_false(dest.delivered)
  assert.matches("bash failed", dest.error)
  assert.matches("exit code: 1", call("peek", { from = dest.result }, ctx))
end)
