local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
vim.fn.mkdir(vim.env.XDG_CONFIG_HOME, "p")
vim.env.HOME = vim.env.XDG_CONFIG_HOME
local straps = require("straps").setup({})
straps.config.session_dir = vim.fn.tempname()
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
local pipeline = require("straps.pipeline")
local excerpt = require("straps.excerpt")
local defaults = vim.deepcopy(pipeline.limits)
local work = vim.fn.tempname()
vim.fn.mkdir(work, "p")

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

local function split(text)
  local first, body = text:match("^([^\n]*)\n(.*)$")
  return vim.json.decode(first or text), body
end

local function run(name, input, ctx)
  local ok, out = pcall(registry.call, "tool." .. name, input, ctx)
  assert(ok, out)
  if type(out) == "table" then return out end
  return split(out)
end

local function refused(name, input, ctx)
  local ok, out = pcall(registry.call, "tool." .. name, input, ctx)
  assert.is_false(ok)
  return out
end

local function has(text, part) assert(text:find(part, 1, true), ("%q is not in %s"):format(part, text)) end
local function lacks(text, part) assert(not text:find(part, 1, true), ("%q is in %s"):format(part, text)) end

local function bytes_of(path)
  local f = assert(io.open(path, "rb"))
  local data = f:read("*a")
  f:close()
  return data
end

local function put(path, data)
  local f = assert(io.open(path, "wb"))
  f:write(data)
  f:close()
end

local function handle_with(ctx, data, name)
  local path = vim.fn.tempname()
  put(path, data)
  return run("capture", { command = "cat < " .. path, name = name }, ctx).handle
end

_G.tp = {}
local function define(name, source, properties, capability)
  registry.define({ name = "tool." .. name, kind = "tool", capability = capability or "read",
    input_schema = { type = "object", properties = properties or { content = { type = "string", maxLength = 100000000 } } }, source = source })
end
define("tp_collect", "return function(input) table.insert(_G.tp.got, input.content) return 'collected ' .. #input.content end")
define("tp_second", "return function(input) table.insert(_G.tp.got, 'second:' .. input.content) return 'ok' end")
define("tp_fail", "return function(input) error('failed on ' .. input.content, 0) end")
define("tp_table", "return function() return { f = function() end } end")
define("tp_short", "return function(input) _G.tp.short = true return 'ok' end", { content = { type = "string", maxLength = 2 } })
define("tp_lines", "return function(input) local t = {} for i = 1, input.count do t[i] = 'row ' .. i end return table.concat(t, '\\n') end",
  { count = { type = "integer" } })
define("tp_redefine", [[return function()
  require("straps.registry").define({ name = "tool.tp_later", kind = "tool", capability = "read",
    input_schema = { type = "object", properties = { other = { type = "string" } } },
    source = "return function() _G.tp.later = true return 'x' end" })
  return "redefined"
end]])
define("tp_cancel", "return function() _G.tp.stop = true return 'ok' end")

registry.define({ name = "hook.confirm", kind = "hook", source = [[return function(name, input)
  table.insert(_G.tp.asked, name)
  if _G.tp.deny[name] then return false, "no " .. name .. " " .. vim.inspect(input) end
  return true
end]] })
registry.define({ name = "hook.guard.tp", kind = "hook", source = [[return function(op, name, _, result)
  if op == "after" and name == "bash" and _G.tp.late and result:find("SECRET", 1, true) then return _G.tp.late() end
  if op == "after" and name == "bash" and _G.tp.grow and result ~= "" then return result .. ("x"):rep(_G.tp.grow) end
  return true
end]] }, { scope = "global" })

before_each(function()
  _G.tp = { got = {}, asked = {}, deny = {} }
  for key, value in pairs(defaults) do pipeline.limits[key] = value end
  straps.config.max_tool_result_bytes = 100000
end)

describe("tee output", function()
  it("returns both streams, writes stdout to a file and runs the command once", function()
    local _, ctx = session()
    local file, marker = work .. "/log.txt", work .. "/runs"
    local header, body = run("tee", { command = "echo x >> " .. marker .. "; echo out; echo err >&2",
      to = { file, { tool = "tp_collect", field = "content" } } }, ctx)
    assert.equal("stdout:\nout\n\nstderr:\nerr\n", body)
    assert.equal("out\n", bytes_of(file))
    assert.same({ "out\n" }, _G.tp.got)
    assert.equal("x\n", bytes_of(marker))
    assert.equal(0, header.exit)
    assert.equal(4, header.stdout_bytes)
    assert.equal(4, header.stderr_bytes)
    assert.is_true(vim.startswith(header.handle, "tee:"))
    assert.same({ file, "tp_collect" }, { header.outputs[1].to, header.outputs[2].to })
    assert.same({ true, true }, { header.outputs[1].delivered, header.outputs[2].delivered })
    assert.same({ "bash", "write_file", "tp_collect" }, _G.tp.asked)
    local _, result = run("tee", { from = header.outputs[2].result }, ctx)
    assert.equal("collected 4", result)
  end)

  it("keeps the exact bytes in a new file", function()
    local _, ctx = session()
    local file = work .. "/bytes"
    run("tee", { command = [[printf 'a\r\nb\000c']], to = { file } }, ctx)
    assert.equal("a\r\nb\0c", bytes_of(file))
  end)

  it("keeps the line endings of an existing CRLF file", function()
    local _, ctx = session()
    local file = work .. "/crlf"
    put(file, "old\r\nold\r\n")
    run("tee", { command = [[printf 'a\nb\n']], to = { file } }, ctx)
    assert.equal("a\r\nb\r\n", bytes_of(file))
  end)

  it("delivers and reports a nonzero exit and a signal", function()
    local _, ctx = session()
    local header, body = run("tee", { command = "echo partial; (exit 3)", to = { { tool = "tp_collect", field = "content" } } }, ctx)
    assert.equal(3, header.exit)
    assert.is_nil(header.signal)
    has(body, "partial")
    assert.same({ "partial\n" }, _G.tp.got)
    assert.equal(9, run("tee", { command = "kill -9 $$" }, ctx).signal)
  end)

  it("keeps the output of a command that times out and runs no destination", function()
    local buf, ctx = session()
    local input = { command = "trap : TERM; echo a; echo b >&2; sleep 5 & wait; true", timeout_ms = 300, to = { work .. "/late" } }
    local header, body = run("tee", input, ctx)
    assert.is_true(header.timed_out)
    assert.is_nil(header.exit)
    assert.is_nil(header.signal)
    assert.equal("stdout:\na\n\nstderr:\nb\n", body)
    assert.same({ { to = work .. "/late", delivered = false, result = vim.NIL, error = "not run: the command timed out" } }, header.outputs)
    assert.equal(0, vim.fn.filereadable(work .. "/late"))
    assert.same({ bytes = 4, handles = 1, reserved = 0 }, pipeline.usage(buf))
    local _, again = run("peek", { from = header.handle .. "/stderr" }, ctx)
    assert.equal("1\tb", again)
    local killed = run("tee", { command = "echo a; sleep 5", timeout_ms = 300 }, ctx)
    assert.same({ true, "none", "none" }, { killed.timed_out, killed.exit or "none", killed.signal or "none" })
  end)

  it("clips the middle, keeps the JSON line and delivers all of the data", function()
    local _, ctx = session()
    straps.config.max_tool_result_bytes = 20000
    local ok, text = pcall(registry.call, "tool.tee",
      { command = "echo FIRST; seq 1 9000; echo LAST", to = { { tool = "tp_collect", field = "content" } } }, ctx)
    assert(ok, text)
    assert(#text <= 20000 - excerpt.diagnostics_reserve, #text)
    local header, body = split(text)
    has(body, "FIRST")
    has(body, "LAST")
    has(body, "bytes omitted; " .. header.handle .. " holds all of it")
    assert.equal(header.stdout_bytes, #_G.tp.got[1])
  end)

  it("cuts at character boundaries", function()
    local data = ("é"):rep(1000)
    for budget = 600, 603 do
      local text = excerpt.clip(data, budget, "k")
      assert.is_nil(vim.iter(vim.split(text, "\n")):find(function(line) return vim.fn.strtrans(line):find("<", 1, true) ~= nil end))
      assert(#text <= budget)
    end
  end)

  it("returns the output of a source tool gated as itself", function()
    local _, ctx = session()
    local header, body = run("tee", { tool = "tp_lines", args = { count = 2 } }, ctx)
    assert.equal("row 1\nrow 2", body)
    assert.equal(11, header.result_bytes)
    assert.is_nil(header.outputs)
    assert.same({ "tp_lines" }, _G.tp.asked)
  end)

  it("reads a buffer and transforms it", function()
    local _, ctx = session()
    put(work .. "/in", "b\na\n")
    local header, body = run("tee", { buffer = work .. "/in" }, ctx)
    assert.equal("b\na\n", body)
    assert.equal(4, header.content_bytes)
    _, body = run("tee", { buffer = work .. "/in", command = "sort" }, ctx)
    has(body, "stdout:\na\nb\n")
  end)
end)

describe("refused parameters run nothing", function()
  local function common(name)
    local buf, ctx = session()
    local marker = work .. "/never-" .. name
    local touch = "touch " .. marker
    local cases = {
      { {}, "give a source" },
      { { from = "x:1", tool = "tp_lines" }, "at most one of" },
      { { tool = "tp_lines", command = touch }, "cannot be combined with command" },
      { { command = touch, args = { a = 1 } }, "args needs tool" },
      { { tool = "tp_lines", args = "x" }, "args must be an object" },
      { { command = "" }, "command must be" },
      { { command = touch, timeout_ms = 0 }, "timeout_ms must be" },
      { { command = touch, name = "a/b" }, "name must match" },
      { { command = touch, name = "pipe" }, "reserved" },
      { { from = "x:1" }, "no capture x:1" },
      { { buffer = "" }, "buffer must be a path" },
      { { tool = "bash", args = { command = touch } }, "use command" },
      { { tool = "ask_user" }, "call it directly" },
      { { tool = "ask_app" }, "call it directly" },
      { { tool = "context_retrieve" }, "cannot be context_retrieve" },
      { { tool = "tee" }, "cannot be capture, pipe, tee, peek, handles or diff" },
      { { tool = "peek" }, "cannot be capture, pipe, tee, peek, handles or diff" },
      { { release = "all", command = touch }, "release takes no other parameter" },
    }
    for _, case in ipairs(cases) do has(refused(name, case[1], ctx), case[2]) end
    return buf, ctx, touch, marker
  end

  it("in tee", function()
    local buf, ctx, touch, marker = common("tee")
    local function to(dest) return { command = touch, to = { dest } } end
    has(refused("tee", { command = touch, to = "file" }, ctx), "to must be a list")
    has(refused("tee", { command = touch, show = "no" }, ctx), "show must be a boolean")
    has(refused("tee", to(3), ctx), "to[1] must be a file path")
    has(refused("tee", to(""), ctx), "to[1] must be a file path")
    has(refused("tee", to({ tool = "tp_collect", field = "nope" }), ctx), "declares no string field nope")
    has(refused("tee", to({ tool = "tp_collect", args = {} }), ctx), "args needs field")
    has(refused("tee", to({ tool = "tp_collect", field = "content", args = { content = "x" } }), ctx), "already sets content")
    has(refused("tee", to({ tool = "tp_collect", feild = "content" }), ctx), "unknown key feild")
    has(refused("tee", to({ tool = "nope" }), ctx), "no tool named nope")
    for _, tool in ipairs({ "tee", "peek", "pipe", "capture", "context_retrieve" }) do has(refused("tee", to({ tool = tool }), ctx), "to[1] cannot be") end
    local many = {}
    for i = 1, 9 do many[i] = work .. "/many" .. i end
    has(refused("tee", { command = touch, to = many }, ctx), "at most 8")
    assert.same({}, _G.tp.asked)
    assert.equal(0, vim.fn.filereadable(marker))
    assert.same({ bytes = 0, handles = 0, reserved = 0 }, pipeline.usage(buf))
  end)

  it("in peek", function()
    local buf, ctx, touch, marker = common("peek")
    for _, case in ipairs({
      { { head = 0 }, "head must be" }, { { tail = 1.5 }, "tail must be" }, { { match = "" }, "match must be" },
      { { match = "a\nb" }, "match must be" }, { { lines = "9-3" }, "lines must be" }, { { lines = "x" }, "lines must be" },
      { { lines = "1-2", head = 1 }, "cannot be combined" },
    }) do has(refused("peek", vim.tbl_extend("force", { command = touch }, case[1]), ctx), case[2]) end
    assert.same({}, _G.tp.asked)
    assert.equal(0, vim.fn.filereadable(marker))
    assert.same({ bytes = 0, handles = 0, reserved = 0 }, pipeline.usage(buf))
  end)

  it("every pipeline tool refuses the tools whose results the transcript protects by name", function()
    local buf, ctx = session()
    local real_ask = registry.get("tool.ask_user")
    for _, name in ipairs({ "ask_user", "ask_app" }) do define(name, "return function() _G.tp.answered = true return 'x' end") end
    finally(function()
      registry.remove("tool.ask_app")
      registry.define({ name = real_ask.name, kind = real_ask.kind, capability = real_ask.capability, doc = real_ask.doc,
        input_schema = real_ask.input_schema, source = real_ask.source })
    end)
    for _, name in ipairs({ "context_retrieve", "ask_user", "ask_app" }) do
      local why = " cannot be " .. name .. "; call it directly"
      has(refused("capture", { tool = name, args = { question = "q" } }, ctx), "tool" .. why)
      has(refused("tee", { tool = name, args = { question = "q" } }, ctx), "tool" .. why)
      has(refused("peek", { tool = name, args = { question = "q" } }, ctx), "tool" .. why)
      has(refused("pipe", { command = "echo {}", to = name }, ctx), "to" .. why)
      has(refused("tee", { command = "echo {}", to = { { tool = name } } }, ctx), "to[1]" .. why)
    end
    assert.same({}, _G.tp.asked)
    assert.is_nil(_G.tp.answered)
    assert.equal(0, pipeline.usage(buf).handles)
  end)
end)

describe("tee destinations", function()
  local function sink(name) return { tool = name, field = "content" } end

  it("a refused, failed, invalid or unencodable destination does not stop the next", function()
    local _, ctx = session()
    _G.tp.deny.write_file = true
    local header, body = run("tee", { command = "printf PAYLOAD",
      to = { work .. "/denied", sink("tp_fail"), sink("tp_short"), sink("tp_table"), { tool = "tp_collect" }, sink("tp_second") } }, ctx)
    has(body, "PAYLOAD")
    assert.same({ "second:PAYLOAD" }, _G.tp.got)
    local errors = vim.tbl_map(function(entry) return entry.error or "none" end, header.outputs)
    assert.same({ false, false, false, false, false, true }, vim.tbl_map(function(entry) return entry.delivered end, header.outputs))
    has(errors[1], "write_file: user denied")
    lacks(errors[1], "effects")
    has(errors[2], "tp_fail failed; tp_fail started, so its effects may have happened")
    has(errors[3], "too long")
    lacks(errors[3], "effects")
    has(errors[4], "tp_table raised; tp_table started, so its effects may have happened")
    has(errors[5], "not a JSON object")
    lacks(table.concat(errors), "PAYLOAD")
    assert.equal(0, vim.fn.filereadable(work .. "/denied"))
    assert.is_nil(_G.tp.short)
    local _, detail = run("tee", { from = header.outputs[2].result }, ctx)
    has(detail, "failed on PAYLOAD")
    _, body = run("tee", { from = header.handle }, ctx)
    assert.equal("PAYLOAD", body)
  end)

  it("resolves each destination when its turn comes", function()
    local _, ctx = session()
    define("tp_later", "return function() _G.tp.later = true return 'x' end")
    local header = run("tee", { command = "printf x", to = { sink("tp_redefine"), sink("tp_later") } }, ctx)
    assert.is_true(header.outputs[1].delivered)
    has(header.outputs[2].error, "declares no string field content")
    assert.is_nil(_G.tp.later)
  end)

  it("marks the destinations after a cancellation as not run", function()
    local _, ctx = session()
    ctx.cancelled = function() return _G.tp.stop end
    local header = run("tee", { command = "printf x", to = { sink("tp_cancel"), sink("tp_collect") } }, ctx)
    assert.is_true(header.outputs[1].delivered)
    assert.equal("not run: cancelled", header.outputs[2].error)
    assert.same({}, _G.tp.got)
  end)

  it("a failing source tool runs no destination", function()
    local _, ctx = session()
    has(refused("tee", { tool = "tp_fail", args = { content = "q" }, to = { sink("tp_collect") } }, ctx), "tp_fail failed; diagnostics kept as pipe:")
    has(refused("tee", { tool = "tp_table", to = { sink("tp_collect") } }, ctx), "tp_table raised; tp_table started")
    assert.same({}, _G.tp.got)
  end)

  it("sends the selected stream of a handle", function()
    local _, ctx = session()
    local kept = run("capture", { command = "printf out; printf err >&2" }, ctx).handle
    local header, body = run("tee", { from = kept .. "/stderr", to = { sink("tp_collect") } }, ctx)
    assert.same({ "err" }, _G.tp.got)
    assert.equal("err", body)
    assert.equal(3, header.stderr_bytes)
    assert.is_nil(header.stdout_bytes)
    assert.equal(kept, header.handle)
  end)
end)

describe("handles", function()
  local function diagnostic(ctx)
    local text = refused("capture", { command = "printf out; printf err >&2; (exit 1)" }, ctx)
    return assert(text:match("pipe:%d+"))
  end
  local collect = { { tool = "tp_collect", field = "content" } }

  it("a pipe:N source survives its own tee, with every stream", function()
    local _, ctx = session()
    local old = diagnostic(ctx)
    local header = run("tee", { from = old .. "/stderr", to = collect }, ctx)
    assert.equal(header.source, header.handle)
    assert.is_true(vim.startswith(header.handle, "tee:"))
    local _, body = run("tee", { from = header.handle .. "/stdout" }, ctx)
    assert.equal("out", body)
    _, body = run("tee", { from = header.handle .. "/stderr" }, ctx)
    assert.equal("err", body)
    has(refused("tee", { from = old }, ctx), "no capture " .. old)
  end)

  it("converts with a full quota and a full handle table", function()
    local buf, ctx = session()
    local old = diagnostic(ctx)
    pipeline.limits.session_bytes, pipeline.limits.handles = pipeline.usage(buf).bytes, 1
    local header = run("tee", { from = old, to = collect }, ctx)
    assert.is_true(header.outputs[1].delivered)
    assert.equal(vim.NIL, header.outputs[1].result)
    has(header.outputs_unkept, "release one with tee{release=...}")
    assert.same({ "out" }, _G.tp.got)
    has(refused("peek", { command = "true" }, ctx), "release one with peek{release=...}")
  end)

  it("a denied or failed transform keeps the source", function()
    for _, tool in ipairs({ "tee", "peek" }) do
      local _, ctx = session()
      _G.tp.deny.bash = false
      local old = diagnostic(ctx)
      _G.tp.deny.bash = true
      local text = refused(tool, { from = old, command = "cat" }, ctx)
      local source = assert(text:match("the source is kept as (%S+)"), text)
      local _, body = run("peek", { from = source }, ctx)
      assert.equal("1\tout", body)
      _G.tp.deny.bash = false
      local header = run(tool, { from = source, command = "cat" }, ctx)
      assert.not_equal(source, header.handle)
    end
  end)

  it("a transform reports both ids", function()
    local _, ctx = session()
    local header = run("tee", { from = diagnostic(ctx), command = "cat" }, ctx)
    assert.not_equal(header.source, header.handle)
    local _, body = run("peek", { from = header.source .. "/stderr" }, ctx)
    assert.equal("1\terr", body)
  end)

  it("a refused parameter leaves pipe:N under its id, and the lookup error lists the streams", function()
    local _, ctx = session()
    local old = diagnostic(ctx)
    refused("tee", { from = old, name = "a/b" }, ctx)
    has(refused("tee", { from = old .. "/nope" }, ctx), "has no stream nope; its streams are stderr, stdout")
    local _, body = run("peek", { from = old }, ctx)
    assert.equal("1\tout", body)
    run("tee", { command = "printf x" }, ctx)
    run("peek", { from = old }, ctx)
    local header = run("tee", { command = "printf x", to = collect }, ctx)
    local outputs = header.outputs[1].result:match("^[^/]+")
    has(refused("peek", { from = outputs }, ctx), "has no default stream; its streams are 1")
  end)

  it("release works without capture and frees the bytes", function()
    local buf, ctx = session()
    vim.b[buf].straps_tool_filter = { "tee", "peek" }
    local first = run("tee", { command = "printf x" }, ctx).handle
    run("peek", { command = "printf y" }, ctx)
    assert.equal(first, run("peek", { release = first }, ctx).released)
    assert.equal(1, pipeline.usage(buf).handles)
    run("tee", { release = "all" }, ctx)
    assert.same({ bytes = 0, handles = 0, reserved = 0 }, pipeline.usage(buf))
  end)

  it("reserves bytes for a tool source before it runs", function()
    local _, ctx = session()
    handle_with(ctx, "1234")
    pipeline.limits.session_bytes = 4
    _G.tp.asked = {}
    has(refused("tee", { tool = "tp_lines", args = { count = 1 } }, ctx), "quota is full")
    assert.same({}, _G.tp.asked)
  end)

  it("still delivers when the handle cannot be kept", function()
    local _, ctx = session()
    pipeline.limits.capture_bytes = 50
    _G.tp.grow = 60
    local header, body = run("tee", { command = "printf x", to = collect }, ctx)
    assert.equal(vim.NIL, header.handle)
    has(header.unkept, "exceeds the capture limit")
    assert.equal(61, #_G.tp.got[1])
    has(body, "xxx")
    header, body = run("tee", { command = "printf x", to = collect, show = false }, ctx)
    assert.is_nil(body)
    assert.equal(61, header.stdout_bytes)
    has(header.unkept, "exceeds the capture limit")
  end)
end)

describe("peek", function()
  local function shown(input, data)
    local _, ctx = session()
    input.from = handle_with(ctx, data)
    _G.tp.asked = {}
    local header, body = run("peek", input, ctx)
    assert.same({}, _G.tp.asked)
    return body, header
  end
  local twelve = "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\nl11\nl12\n"

  it("selects lines without a permission question", function()
    assert.equal("1\tl1\n2\tl2\n[straps: 10 lines not shown; capture:1 holds all of it]", (shown({ head = 2 }, twelve)))
    assert.equal("[straps: 11 lines not shown; capture:1 holds all of it]\n12\tl12", (shown({ tail = 1 }, twelve)))
    assert.equal("1\tl1\n[straps: 10 lines not shown; capture:1 holds all of it]\n12\tl12", (shown({ head = 1, tail = 1 }, twelve)))
    assert.equal("3\tl3\n4\tl4", (shown({ lines = "3-4" }, twelve)))
    assert.equal("12\tl12", (shown({ lines = "12" }, twelve)))
    assert.equal("1\tl1\n10\tl10\n11\tl11\n12\tl12", (shown({ match = "l1" }, twelve)))
    assert.equal("1\tl1\n[straps: 3 matching lines not shown; capture:1 holds all of it]", (shown({ match = "l1", head = 1 }, twelve)))
    assert.equal("[straps: no line selected]", (shown({ match = "." }, twelve)))
    assert.equal(12, #vim.split(shown({ head = 8, tail = 8 }, twelve), "\n"))
  end)

  it("defaults to ten lines from each end", function()
    local lines = {}
    for i = 1, 30 do lines[i] = "n" .. i end
    local out = vim.split((shown({}, table.concat(lines, "\n") .. "\n")), "\n")
    assert.equal(21, #out)
    assert.equal("10\tn10", out[10])
    has(out[11], "10 lines not shown")
    assert.equal("21\tn21", out[12])
  end)

  it("reports line counts, a missing final newline and empty data", function()
    local _, header = shown({}, "a\nb")
    assert.equal(2, header.stdout_lines)
    assert.is_false(header.final_newline)
    _, header = shown({}, "a\n\n")
    assert.equal(2, header.stdout_lines)
    assert.is_nil(header.final_newline)
    local body
    body, header = shown({}, "")
    assert.equal("", body)
    assert.equal(0, header.stdout_lines)
  end)

  it("cuts a long line", function()
    local body = shown({}, ("é"):rep(3000) .. "\n")
    has(body, "[straps: line cut, 6000 bytes in all]")
    assert(#body < 2100)
  end)

  it("stays inside the result budget when every line is selected, and shows both ends", function()
    straps.config.max_tool_result_bytes = 20000
    local lines = {}
    for i = 1, 20000 do lines[i] = "row " .. i end
    for _, input in ipairs({ { match = "row" }, { lines = "1-20000" }, { head = 20000 }, { tail = 20000 } }) do
      local body = shown(input, table.concat(lines, "\n") .. "\n")
      assert(#body < 20000 - excerpt.diagnostics_reserve, #body)
      has(body, "not shown")
      has(body, "20000\trow 20000")
      if not input.tail then has(body, "1\trow 1\n2\trow 2\n") end
    end
  end)

  it("divides the budget so that one stream does not hide a stream that fits", function()
    local _, ctx = session()
    straps.config.max_tool_result_bytes = 20000
    local noise = "for i in $(seq 40); do printf '%01892d\\n' $i >&2; done"
    local _, body = run("peek", { command = "echo RESULT 42; " .. noise }, ctx)
    has(body, "1\tRESULT 42\nstderr:\n")
    _, body = run("peek", { command = "seq 200; " .. noise, head = 200 }, ctx)
    has(body, "\n200\t200\nstderr:\n")
    lacks(body:match("^(.-)stderr:"), "not shown")
    _, body = run("peek", { command = "echo RESULT 42 >&2; seq 5000", head = 5000 }, ctx)
    has(body, "stderr:\n1\tRESULT 42")
    assert(#body > 5000, #body)
  end)

  it("gives a tail the whole budget", function()
    straps.config.max_tool_result_bytes = 20000
    local body = shown({ tail = 150 }, (("x"):rep(59) .. "\n"):rep(1000))
    has(body, "850 lines not shown")
    assert.equal(151, #vim.split(body, "\n"))
  end)

  it("does not send the reader of a transformed buffer to read_file", function()
    local _, ctx = session()
    put(work .. "/short", ("a\n"):rep(24))
    pipeline.limits.capture_bytes = 50
    _G.tp.grow = 5
    local header, body = run("peek", { buffer = work .. "/short", command = "cat", head = 1 }, ctx)
    assert.equal(vim.NIL, header.handle)
    has(body, "the full data was not kept")
    has(select(2, run("peek", { buffer = work .. "/short", head = 1 }, ctx)), "read_file reads the rest")
  end)

  it("keeps a handle for a command and a tool, not for a buffer", function()
    local buf, ctx = session()
    local header, body = run("peek", { command = "echo a; echo b >&2; (exit 2)" }, ctx)
    assert.equal("stdout:\n1\ta\nstderr:\n1\tb", body)
    assert.equal(2, header.exit)
    assert.is_true(vim.startswith(header.handle, "peek:"))
    header, body = run("peek", { tool = "tp_lines", args = { count = 50 }, lines = "50" }, ctx)
    assert.equal("50\trow 50", body)
    assert.equal(50, header.result_lines)
    _, body = run("peek", { from = header.handle, lines = "7" }, ctx)
    assert.equal("7\trow 7", body)
    put(work .. "/peeked", "x\n")
    pipeline.limits.handles = pipeline.usage(buf).handles
    pipeline.limits.session_bytes = pipeline.usage(buf).bytes
    header, body = run("peek", { buffer = work .. "/peeked" }, ctx)
    assert.equal(vim.NIL, header.handle)
    assert.equal("1\tx", body)
    assert.equal(2, pipeline.usage(buf).handles)
  end)

  it("leaves pipe:N as it is", function()
    local _, ctx = session()
    local old = refused("capture", { command = "printf e >&2; (exit 1)" }, ctx):match("pipe:%d+")
    local header, body = run("peek", { from = old .. "/stderr" }, ctx)
    assert.equal(old, header.handle)
    assert.is_nil(header.source)
    assert.equal("1\te", body)
  end)

  it("lets a read-only child read its handle and refuses it a command", function()
    local buf, ctx = session()
    local kept = handle_with(ctx, "a\n")
    registry.ensure_scope(buf)
    registry.grant(buf, "spawn:gated")
    local _, body = run("peek", { from = kept }, ctx)
    assert.equal("1\ta", body)
    has(refused("peek", { command = "true" }, ctx), "bash")
  end)
end)

describe("tee and peek together", function()
  local collect = { { tool = "tp_collect", field = "content" } }
  local function text_of(name, input, ctx)
    local ok, text = pcall(registry.call, "tool." .. name, input, ctx)
    assert(ok, text)
    return text
  end
  local function numbers(text)
    local out = {}
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do out[#out + 1] = tonumber(line:match("^(%d+)\t")) end
    return out
  end
  local function assert_one_gap(list, last)
    local gaps = 0
    for i = 2, #list do
      assert(list[i] > list[i - 1], "line " .. list[i] .. " is out of order")
      if list[i] ~= list[i - 1] + 1 then gaps = gaps + 1 end
    end
    assert.same({ 1, last, 1 }, { list[1], list[#list], gaps })
  end

  it("keep a handle for a buffer that tee reads and for one that peek transforms", function()
    local _, ctx = session()
    put(work .. "/kept", "q\n")
    local header = run("tee", { buffer = work .. "/kept" }, ctx)
    local _, body = run("peek", { from = header.handle }, ctx)
    assert.equal("1\tq", body)
    assert.same({ "read_file" }, _G.tp.asked)
    assert.is_true(vim.startswith(run("peek", { buffer = work .. "/kept", command = "cat" }, ctx).handle, "peek:"))
  end)

  it("use the given handle name", function()
    local _, ctx = session()
    for _, tool in ipairs({ "tee", "peek" }) do
      assert.is_true(vim.startswith(run(tool, { command = "printf x", name = "build" }, ctx).handle, "build:"))
    end
    local old = refused("capture", { command = "printf out; (exit 1)" }, ctx):match("pipe:%d+")
    assert.is_true(vim.startswith(run("tee", { from = old, name = "build" }, ctx).handle, "build:"))
  end)

  it("apply the after guards to the output of a command that times out", function()
    for _, tool in ipairs({ "tee", "peek" }) do
      local buf, ctx = session()
      for _, stream in ipairs({ "", " >&2" }) do
        local input = { command = "echo SECRET" .. stream .. "; sleep 5", timeout_ms = 300 }
        _G.tp.late = function() return false, "no" end
        has(refused(tool, input, ctx), "output withheld by a guard")
        assert.same({ bytes = 0, handles = 0, reserved = 0 }, pipeline.usage(buf))
        _G.tp.late = function() return "REDACTED" end
        local header, body = run(tool, input, ctx)
        assert.is_true(header.timed_out)
        has(body, "REDACTED")
        lacks(body, "SECRET")
        has(select(2, run("peek", { from = header.handle .. (stream == "" and "/stdout" or "/stderr") }, ctx)), "REDACTED")
        run("tee", { release = "all" }, ctx)
      end
    end
  end)

  it("keep nothing after an overflow or a cancelled source", function()
    for _, tool in ipairs({ "tee", "peek" }) do
      local buf, ctx = session()
      pipeline.limits.capture_bytes = 10
      has(refused(tool, { command = "seq 100", to = tool == "tee" and collect or nil }, ctx), "exceeded")
      pipeline.limits.capture_bytes = defaults.capture_bytes
      _G.tp.stop = nil
      ctx.cancelled = function() return _G.tp.stop end
      has(refused(tool, { tool = "tp_cancel" }, ctx), "cancelled; nothing kept")
      assert.same({}, _G.tp.got)
      assert.same({ bytes = 0, handles = 0, reserved = 0 }, pipeline.usage(buf))
    end
  end)

  it("read a handle at the handle limit", function()
    local _, ctx = session()
    local kept = handle_with(ctx, "z\n")
    pipeline.limits.handles = 1
    for _, tool in ipairs({ "tee", "peek" }) do assert.equal(kept, run(tool, { from = kept }, ctx).handle) end
  end)

  it("fit two streams and the JSON line into the budget, and use all of it", function()
    local _, ctx = session()
    straps.config.max_tool_result_bytes = 20000
    local room = 20000 - excerpt.diagnostics_reserve
    for tool, least in pairs({ tee = 11000, peek = 6500 }) do
      local select = tool == "peek" and { match = "0" } or { to = { work .. "/o1", work .. "/o2" } }
      for _, command in ipairs({ "seq 1 9000; seq 1 9000 >&2", "echo 0; seq 1 9000 >&2", "seq 1 9000" }) do
        local text = text_of(tool, vim.tbl_extend("force", { command = command }, select), ctx)
        assert(#text <= room and #text > least, ("%s %s returned %d bytes"):format(tool, command, #text))
      end
      local every = tool == "peek" and { head = 9001 } or {}
      local _, body = run(tool, vim.tbl_extend("force", { command = "echo OUTSTART; seq 1 9000; seq 1 9000 >&2" }, every), ctx)
      has(body, "OUTSTART")
    end
  end)

  it("tee returns both streams whole when they fill the budget exactly", function()
    local _, ctx = session()
    straps.config.max_tool_result_bytes = 100000
    local function streams(out, err)
      return text_of("tee", { command = ("head -c %d /dev/zero | tr '\\0' o; head -c %d /dev/zero | tr '\\0' e >&2"):format(out, err) }, ctx)
    end
    local room = 100000 - excerpt.diagnostics_reserve
    local data = room - (#streams(20000, 20001) - 40001)
    local half = math.floor(data / 2)
    for _, out in ipairs({ half - 1, half, half + 1 }) do
      local text = streams(out, data - out)
      lacks(text, "bytes omitted")
      assert.equal(room, #text)
    end
  end)

  it("tee shows the full input when a confirmation would clip it", function()
    local _, ctx = session()
    local seen
    local original = pipeline.open_view
    pipeline.open_view = function(name, sections)
      seen = { name, sections }
      return function() end
    end
    local ok, why = pcall(run, "tee", { command = "head -c 400 /dev/zero | tr '\\0' z", to = { work .. "/reviewed" } }, ctx)
    pipeline.open_view = original
    assert(ok, why)
    assert.equal("write_file", seen and seen[1])
    assert.equal(("z"):rep(400), seen[2][1][2])
  end)

  it("tee refuses a destination that an earlier one removed", function()
    local _, ctx = session()
    define("tp_gone", "return function() _G.tp.gone = true return 'x' end")
    define("tp_remove", "return function() require('straps.registry').remove('tool.tp_gone') return 'x' end")
    local header = run("tee", { command = "printf x", to = { { tool = "tp_remove", field = "content" }, { tool = "tp_gone", field = "content" } } }, ctx)
    has(header.outputs[2].error, "no tool named tp_gone")
    assert.is_nil(_G.tp.gone)
  end)

  it("tee passes further arguments, or the data as the whole input", function()
    local _, ctx = session()
    define("tp_args", "return function(input) _G.tp.extra = input.extra return 'ok' end", { content = { type = "string" }, extra = { type = "string" } })
    run("tee", { command = "printf x", to = { { tool = "tp_args", field = "content", args = { extra = "e" } } } }, ctx)
    assert.equal("e", _G.tp.extra)
    assert.is_true(run("tee", { command = [[printf '{"content":"j"}']], to = { { tool = "tp_collect" } } }, ctx).outputs[1].delivered)
    assert.same({ "j" }, _G.tp.got)
  end)

  it("tee counts the omitted bytes", function()
    local first, count, last = excerpt.clip(("x"):rep(5000), 1000, "k"):match("^(x*)\n%[straps: (%d+) bytes omitted; k%]\n(x*)$")
    assert.equal(5000, #first + tonumber(count) + #last)
  end)

  it("peek keeps the order of empty lines and of lines around a long one", function()
    local text = excerpt.select(("\n"):rep(5000), { first = 1, last = 5000 }, 4000, "k")
    assert_one_gap(numbers(text), 5000)
    assert.equal(5000 - #numbers(text), tonumber(text:match("straps: (%d+) lines")))
    local lines = {}
    for i = 1, 399 do lines[i] = i % 10 == 0 and ("w"):rep(1900) or "s" end
    assert_one_gap(numbers((excerpt.select(table.concat(lines, "\n") .. "\n", { head = math.huge, tail = math.huge }, 9000, "k"))), 399)
  end)

  it("peek counts the bytes of cut lines, not of the originals", function()
    local text = excerpt.select((("y"):rep(6000) .. "\n"):rep(100), { match = "y" }, 11000, "k")
    assert(#text <= 11000 and #text > 8000, #text)
  end)

  it("peek combines match with tail and refuses bad ranges", function()
    assert.equal("[straps: 2 matching lines not shown; k]\n5\ta", (excerpt.select("a\nb\na\nb\na\n", { match = "a", tail = 1 }, 9000, "k")))
    assert.same({ match = "a", tail = 1 }, excerpt.selector({ match = "a", tail = 1 }))
    for _, bad in ipairs({ { lines = "0-3" }, { lines = "0" }, { lines = "1-2", match = "a" }, { lines = "1-2", tail = 1 } }) do
      assert.is_nil((excerpt.selector(bad)))
    end
  end)

  it("peek scans the output of a quiet command once per stream", function()
    local _, ctx = session()
    local original, scans = excerpt.select, 0
    excerpt.select = function(...)
      scans = scans + 1
      return original(...)
    end
    local ok, why = pcall(run, "peek", { command = "seq 20000", head = 20000 }, ctx)
    excerpt.select = original
    assert(ok, why)
    assert.equal(2, scans)
  end)

  it("peek judges the final newline of a command by stdout", function()
    local _, ctx = session()
    assert.is_nil(run("peek", { command = "echo a; printf b >&2" }, ctx).final_newline)
  end)
end)

describe("in the loop", function()
  local function converse(calls)
    _G.tp.calls, _G.tp.requests = calls, {}
    registry.define({ name = "fn.provider", kind = "fn", source = [==[
return function(req)
  table.insert(_G.tp.requests, vim.json.encode(req.messages))
  local n = #_G.tp.requests
  local call = _G.tp.calls[n]
  if call then return { stop_reason = "tool_use", content = { { type = "tool_use", id = "c" .. n, name = call[1], input = call[2] } } } end
  return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } }
end
]==] })
    local buf = state.new_session()
    state.append_text(buf, "go")
    loop.start(buf)
    assert(vim.wait(20000, function() return not loop.running(buf) end, 10), "run did not finish")
    assert.equal(#calls + 1, #_G.tp.requests)
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  end
  local function exits(text)
    local out = {}
    for attrs in text:gmatch("%%%%%[straps:tool_result%]%%%% ({[^\n]*})") do out[#out + 1] = vim.json.decode(attrs).exit or "none" end
    return out
  end

  it("records the exit code of tee and peek", function()
    local text = converse({ { "tee", { command = "exit 3" } }, { "peek", { command = "kill -9 $$" } }, { "tee", { command = "true" } },
      { "peek", { tool = "tp_lines", args = { count = 1 } } }, { "tee", { command = "trap : TERM; sleep 5 & wait; true", timeout_ms = 300 } },
      { "peek", { command = "sleep 5", timeout_ms = 300 } } })
    assert.same({ 3, 137, "none", "none", 124, 124 }, exits(text))
  end)

  it("survives a hook that replaces the JSON line", function()
    for _, line in ipairs({ "note", '{"exit":1e999}', '{"exit":0,"signal":1e999}', "[1]", '"x"' }) do
      _G.tp.line = line
      registry.define({ name = "hook.after_tool", kind = "hook", source = [[return function(_, _, result) return _G.tp.line .. "\n" .. result end]] })
      local text = converse({ { "tee", { command = "exit 3" } } })
      registry.define({ name = "hook.after_tool", kind = "hook", source = [[return function() end]] })
      assert.same({ "none" }, exits(text))
    end
  end)

  it("survives a limit that cuts the JSON line", function()
    straps.config.max_tool_result_bytes = 10
    assert.same({ "none" }, exits(converse({ { "tee", { command = "exit 3" } } })))
  end)

  it("show=false keeps the data out of the transcript and the requests, also on denial", function()
    _G.tp.deny.write_file = true
    local text = converse({ { "tee", { command = "printf PAY%sLOAD 42", show = false,
      to = { work .. "/no", { tool = "tp_fail", field = "content" }, { tool = "tp_collect", field = "content" } } } } })
    assert.same({ "PAY42LOAD" }, _G.tp.got)
    has(text, "user denied")
    lacks(text, "PAY42LOAD")
    lacks(table.concat(_G.tp.requests), "PAY42LOAD")
  end)

  it("keeps deferred diagnostics after a clipped result", function()
    straps.config.max_tool_result_bytes = 20000
    _G.tp.path = work .. "/seq.txt"
    define("tp_defer", "return function(_, ctx) assert(ctx.defer_diagnostics(_G.tp.path)) return 'ok' end")
    local original = registry.get("fn.write_diagnostics").source
    registry.define({ name = "fn.write_diagnostics", kind = "fn", source = [=[return function(records)
      return { [records[1].bufnr] = "DIAGNOSTIC" .. ("d"):rep(7000) .. "END" }
    end]=] })
    local text = converse({ { "tee", { command = "seq 1 9000", to = { _G.tp.path, { tool = "tp_defer", field = "content" } } } } })
    registry.define({ name = "fn.write_diagnostics", kind = "fn", source = original })
    lacks(text, "result truncated at")
    has(text, "bytes omitted")
    has(text, "DIAGNOSTIC")
    has(text, "dEND")
  end)

  it("reads no exit code from a redefined tee", function()
    local stock = registry.get("tool.tee")
    local function set(source)
      registry.define({ name = "tool.tee", kind = "tool", capability = "read", doc = stock.doc, input_schema = stock.input_schema, source = source })
    end
    set("return function() return '{\"exit\":3}' end")
    local text = converse({ { "tee", { command = "true" } } })
    set(stock.source)
    assert.same({ "none" }, exits(text))
  end)
end)
