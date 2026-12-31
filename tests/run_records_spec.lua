local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local tmp = vim.fn.tempname()
vim.env.XDG_CONFIG_HOME = tmp .. "/config"
vim.env.XDG_DATA_HOME = tmp .. "/data"
vim.env.XDG_STATE_HOME = tmp .. "/state"
local path = vim.fn.stdpath("state") .. "/straps/runs.jsonl"
local cfg = require("straps").setup({ provider = "anthropic", model = "cheap", session_dir = tmp .. "/sessions",
  models = { { id = "cheap" }, { id = "strong" } }, stall_limit = 1, spawn_notify = false }).config
local default = cfg.run_records
local state = require("straps.state")
local registry = require("straps.registry")
local loop = require("straps.loop")
local reports = require("straps.call_report")
local management = require("straps.context_management")
local finish, pending, snapshot = reports.finish, management.has_pending, management.snapshot_pending
local cwd, notify = vim.fn.getcwd(), vim.notify
local dir, steps, notices, turn
require("straps.dock").confirm = function() return 1 end
require("straps.delegation").resolve_route = function()
  return { provider = "anthropic", base = "https://anthropic.invalid", endpoint = "https://anthropic.invalid/v1",
    auth = "none", definitions = {}, transport = { curl = { "/stub/curl", 0, 0, 0, 0, 0 } } }
end
registry.define({ name = "fn.provider", kind = "fn", source = [[return function(...) return _G.record_provider(...) end]] })
local source = [[return function() return "verified" end]]
registry.define({ name = "tool.verify", kind = "tool", capability = "exec", doc = "Verify", source = source,
  input_schema = { type = "object", properties = {} } })

local function call(name, input)
  return { type = "tool_use", name = name, input = input or {} }
end

_G.record_provider = function(_, ctx)
  turn = turn + 1
  local step = table.remove(steps, 1)
  if type(step) == "function" then step = step(ctx.bufnr) end
  if step == "cancel" then
    ctx.await(function(resolve)
      ctx.on_cancel(resolve)
      vim.schedule(function() loop.stop(ctx.bufnr) end)
    end)
    step = nil
  end
  if step then step.id = "call_" .. turn end
  return { content = { step or { type = "text", text = "done" } }, stop_reason = step and "tool_use" or "end_turn",
    usage = { input_tokens = turn * 10 + 1, output_tokens = turn + 1 } }
end

before_each(function()
  dir, steps, notices, turn = vim.fn.tempname(), {}, {}, 0
  vim.fn.mkdir(dir, "p")
  vim.api.nvim_set_current_dir(dir)
  vim.fn.delete(path, "rf")
  cfg.run_records = true
  vim.notify = function(msg) notices[#notices + 1] = msg end
end)

after_each(function()
  reports.finish, management.has_pending, management.snapshot_pending = finish, pending, snapshot
  vim.notify = notify
  vim.api.nvim_set_current_dir(cwd)
  vim.fn.delete(dir, "rf")
end)

local function wait(b, reason)
  assert.is_true(vim.wait(5000, function() return not loop.running(b) end, 5))
  assert.equals(reason, vim.b[b].straps_run_reason, vim.inspect(notices))
end

local function run(reason, b)
  b = b or state.new_session()
  registry.grant(b, "cap:spawn")
  registry.grant(b, "cap:edit")
  registry.grant(b, "cap:exec")
  state.append_text(b, "run the fixture")
  loop.start(b)
  wait(b, reason or "ok")
  return b
end

local function records(n)
  local lines = vim.fn.readfile(path)
  assert.equals(n, #lines)
  return vim.tbl_map(function(line) return vim.json.decode(line) end, lines)
end

it("defaults to disabled and creates no file", function()
  assert.is_false(default)
  cfg.run_records = false
  run()
  assert.is_nil(vim.uv.fs_stat(path))
end)

it("appends one private line for each normal, cancelled, crashed and stalled run", function()
  run()
  steps = { "cancel" }
  run("cancelled")
  reports.finish = function()
    reports.finish = finish
    error("fixture crash")
  end
  local crashed = state.new_session()
  state.append_text(crashed, "crash")
  local ok, err = pcall(loop.start, crashed)
  assert.is_false(ok)
  assert.matches("fixture crash", err)
  wait(crashed, "error")
  assert.matches("run crashed: .*fixture crash", table.concat(notices, "\n"))
  steps = { call("bash", { command = "cat fixture" }) }
  run("stalled")
  assert.same({ "ok", "cancelled", "error", "stalled" }, vim.tbl_map(function(r) return r.reason end, records(4)))
  assert.equals("rw-------", vim.fn.getfperm(path))
end)

it("attributes tokens to the model in use when each request started", function()
  local parent, start = state.new_session(), os.time()
  steps = { function(child)
    vim.b[child].straps_model = "strong"
    return call("models")
  end }
  local out = registry.call("tool.spawn", { task = "try", model = "cheap", tools = { "models" }, readonly = true }, { bufnr = parent })
  local child = tonumber(out:match("started — buffer (%d+)"))
  assert.is_number(child, out)
  wait(child, "ok")
  local r = records(1)[1]
  assert.equals(vim.api.nvim_buf_get_name(child), r.session_file)
  assert.is_true(start <= r.started_at and r.started_at <= r.ended_at and r.ended_at <= os.time())
  assert.equals(parent, r.parent)
  assert.equals("anthropic", r.provider)
  assert.equals(2, r.turns)
  assert.same({ "cheap", "strong" }, r.models)
  assert.same({ cheap = { input = 11, output = 2 }, strong = { input = 21, output = 3 } }, r.tokens)
end)

it("hashes file bytes at first use and at the end, including the final newline", function()
  local file = dir .. "/sample"
  vim.fn.writefile({ "before" }, file)
  steps = { call("read_file", { path = file }), call("edit_file", { path = file, old_string = "before", new_string = "after" }) }
  run()
  local r = records(1)[1]
  assert.equals(vim.fn.sha256("before\n"), r.files[file].first)
  assert.equals(vim.fn.sha256("after\n"), r.files[file].last)
end)

it("hashes external disk changes before read_file and at finish with a clean buffer loaded", function()
  local file = dir .. "/sample"
  vim.fn.writefile({ "cached" }, file)
  local buf = vim.fn.bufadd(file)
  vim.fn.bufload(buf)
  vim.bo[buf].autoread = false
  vim.fn.writefile({ "external before read" }, file)
  steps = { call("read_file", { path = file }), function() vim.fn.writefile({ "external at finish" }, file) end }
  run()
  local hashes = records(1)[1].files[file]
  assert.equals(vim.fn.sha256("external before read\n"), hashes.first)
  assert.equals(vim.fn.sha256("external at finish\n"), hashes.last)
end)

it("restricts an existing permissive record file on append", function()
  local append = require("straps.run_records").append
  append({ index = 1 })
  vim.fn.setfperm(path, "rw-rw-rw-")
  append({ index = 2 })
  assert.equals("rw-------", vim.fn.getfperm(path))
  assert.equals(2, records(2)[2].index)
end)

it("rejects a substituted descriptor before changing permissions or appending", function()
  local append = require("straps.run_records").append
  append({ index = 1 })
  local other = dir .. "/other"
  vim.fn.writefile({ "original" }, other)
  vim.fn.setfperm(other, "rw-r--r--")
  local open = vim.uv.fs_open
  vim.uv.fs_open = function(file, ...) return open(file == path and other or file, ...) end
  local ok, err = pcall(append, { index = 2 })
  vim.uv.fs_open = open
  assert.is_false(ok)
  assert.matches("run record destination changed", err)
  assert.equals("rw-r--r--", vim.fn.getfperm(other))
  assert.same({ "original" }, vim.fn.readfile(other))
end)

it("records the executed check's name, source hash and state", function()
  local parent = state.new_session()
  local out = registry.call("tool.spawn", { task = "try" }, { bufnr = parent })
  local child = tonumber(out:match("started — buffer (%d+)"))
  assert.is_number(child, out)
  wait(child, "ok")
  steps = { call("spawn_wait", { buffers = { child }, check = "verify" }) }
  run("ok", parent)
  local check = records(2)[2].checks[1]
  assert.equals("verify", check.name)
  assert.equals(vim.fn.sha256(source), check.source_hash)
  assert.equals("passed", check.state)
end)

it("reads the recorded jj revision without snapshotting an untracked change", function()
  local function jj(...)
    local result = vim.system({ "jj", ... }, { cwd = dir }):wait()
    assert.equals(0, result.code, result.stderr)
    return vim.trim(result.stdout)
  end
  jj("git", "init", ".")
  local revision = jj("log", "-r", "@", "--no-graph", "--ignore-working-copy", "-T", "commit_id")
  vim.fn.writefile({ "unsnapshotted" }, dir .. "/sample")
  local function operations() return jj("op", "log", "--ignore-working-copy", "--no-graph", "-T", "id") end
  local before = operations()
  run()
  assert.equals(before, operations())
  assert.equals(revision, records(1)[1].snapshot_revision)
end)

it("omits the revision outside a repository", function()
  run()
  assert.is_nil(records(1)[1].snapshot_revision)
end)

it("gives one notice and finishes when the state directory cannot be created", function()
  local home = vim.env.XDG_STATE_HOME
  vim.env.XDG_STATE_HOME = dir .. "/blocked"
  vim.fn.writefile({}, vim.env.XDG_STATE_HOME)
  local ok, err = pcall(run)
  vim.env.XDG_STATE_HOME = home
  if not ok then error(err) end
  assert.equals(1, #notices, vim.inspect(notices))
  assert.matches("record", notices[1])
end)

it("keeps 200 KB lines intact when three Neovim processes append together", function()
  local writer = dir .. "/writer.lua"
  vim.fn.writefile(vim.split([[
    vim.opt.rtp:prepend(arg[1])
    local append = require("straps.run_records").append
    local payload = string.rep(arg[2], 200 * 1024)
    vim.fn.writefile({}, "ready" .. arg[2])
    if not vim.wait(5000, function() return #vim.fn.glob("ready*", false, true) == 3 end, 1) then error("missing writer") end
    for i = 1, 10 do append({ writer = arg[2], index = i, payload = payload }) end
  ]], "\n"), writer)
  local jobs, expected = {}, {}
  for _, id in ipairs({ "a", "b", "c" }) do
    jobs[id] = vim.system({ vim.v.progpath, "--clean", "-l", writer, root, id }, { cwd = dir })
    for i = 1, 10 do expected[id .. i] = true end
  end
  for _, job in pairs(jobs) do
    local result = job:wait(10000)
    assert.equals(0, result.code, result.stderr)
  end
  for _, r in ipairs(records(30)) do
    assert.is_true(r.payload == string.rep(r.writer, 200 * 1024))
    expected[r.writer .. r.index] = nil
  end
  assert.same({}, expected)
end)

it("writes no record after a transaction fault", function()
  local fault = false
  management.has_pending = function() return true end
  management.snapshot_pending = function()
    fault = true
    error("transaction fixture")
  end
  run("error")
  assert.is_true(fault)
  assert.is_nil(vim.uv.fs_stat(path))
end)
