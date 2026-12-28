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
local pipeline = require("straps.pipeline")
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

local excerpt = require("straps.excerpt")

registry.define({ name = "hook.confirm", kind = "hook", source = [[return function(name)
  table.insert(_G.ds.asked, name)
  return not _G.ds.deny, "no"
end]] })
registry.define({ name = "hook.guard.ds", kind = "hook", source = [[return function(op, name, _, result)
  if op == "after" and name == "read_file" and _G.ds.guard then return _G.ds.guard(result) end
  return true
end]] }, { scope = "global" })

before_each(function()
  _G.ds = { asked = {} }
  for key, value in pairs(defaults) do pipeline.limits[key] = value end
  straps.config.max_tool_result_bytes = 100000
end)

local function put(name, data)
  local path = work .. "/" .. name
  local f = assert(io.open(path, "wb"))
  f:write(data)
  f:close()
  return path
end

local function held(ctx, data) return registry.call("tool.capture", { command = "cat < " .. put("held", data) }, ctx).handle end

local function diff(input, ctx)
  local out = registry.call("tool.diff", input, ctx)
  if type(out) == "table" then return out end
  local first, body = out:match("^([^\n]*)\n(.*)$")
  return vim.json.decode(first), body, out
end

local function refused(input, ctx, part)
  local ok, out = pcall(registry.call, "tool.diff", input, ctx)
  assert.is_false(ok)
  assert(out:find(part, 1, true), ("%q is not in %s"):format(part, out))
end

local function numbers(first, last, changed)
  local lines = {}
  for i = first, last do lines[#lines + 1] = (changed or "") .. i end
  return table.concat(lines, "\n") .. "\n"
end

describe("diff", function()
  it("returns the changes from a to b and keeps them under a handle", function()
    local buf, ctx = session()
    local a, b = held(ctx, "one\ntwo\nthree\n"), held(ctx, "one\n2\nthree\nfour\n")
    local header, body = diff({ a = a, b = b, context = 0 }, ctx)
    assert.equal("@@ -2 +2 @@\n-two\n+2\n@@ -3,0 +4 @@\n+four\n", body)
    assert.same({ identical = false, added = 2, removed = 1, hunks = 2, handle = "diff:3", result_bytes = #body }, header)
    local list = registry.call("tool.handles", {}, ctx).handles
    assert.equal(("diff %s/stdout %s/stdout"):format(a, b), list[3].source)
    local _, kept = registry.call("tool.peek", { from = "diff:3", match = "four" }, ctx):match("^([^\n]*)\n(.*)$")
    assert.equal("5\t+four", kept)
    assert.equal(0, pipeline.usage(buf).reserved)
  end)

  it("shows three unchanged lines around a change by default, and as many as context says", function()
    local _, ctx = session()
    local a, b = held(ctx, numbers(1, 40)), held(ctx, (numbers(1, 40):gsub("\n20\n", "\nx\n")))
    local function first_line(context) return (select(2, diff({ a = a, b = b, context = context }, ctx)):match("^[^\n]*")) end
    assert.same({ "@@ -17,7 +17,7 @@", "@@ -20 +20 @@", "@@ -15,11 +15,11 @@", "@@ -1,40 +1,40 @@" },
      { first_line(), first_line(0), first_line(5), first_line(100) })
  end)

  it("counts lines that look like diff marks", function()
    local _, ctx = session()
    local header = diff({ a = held(ctx, "@@ x\n+a\n-b\n\n"), b = held(ctx, "@@ x\n@@ y\n") }, ctx)
    assert.same({ 1, 3, 1 }, { header.added, header.removed, header.hunks })
  end)

  it("returns identical for equal data and keeps nothing, even at the handle limit", function()
    local buf, ctx = session()
    local a = held(ctx, "x\n")
    pipeline.limits.handles = 1
    assert.same({ identical = true, added = 0, removed = 0, hunks = 0, handle = vim.NIL }, diff({ a = a, b = a }, ctx))
    assert.equal(1, pipeline.usage(buf).handles)
  end)

  it("reports a missing final newline and a NUL byte as differences", function()
    local _, ctx = session()
    local _, body = diff({ a = held(ctx, "a\n"), b = held(ctx, "a") }, ctx)
    assert(body:find("\\ No newline at end of file", 1, true), body)
    local header = diff({ a = held(ctx, "a\0b\n"), b = held(ctx, "a\0c\n") }, ctx)
    assert.same({ 1, 1 }, { header.added, header.removed })
  end)

  it("reads a buffer with unsaved edits through the read_file gate and guards", function()
    local _, ctx = session()
    local path = put("live.txt", "saved\n")
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "unsaved" })
    local a = held(ctx, "saved\n")
    _G.ds.asked = {}
    local _, body = diff({ a = a, b = { buffer = path }, context = 0 }, ctx)
    assert.equal("@@ -1 +1 @@\n-saved\n+unsaved\n", body)
    assert.same({ "read_file" }, _G.ds.asked)
    _G.ds.guard = function() return "guarded\n" end
    assert.equal("@@ -1 +1 @@\n-saved\n+guarded\n", (select(2, diff({ a = a, b = { buffer = path }, context = 0 }, ctx))))
    _G.ds.guard = function() return false, "no" end
    refused({ a = a, b = { buffer = path } }, ctx, "diff: b: read_file: content withheld by a guard")
    _G.ds.guard, _G.ds.deny = nil, true
    refused({ a = { buffer = path }, b = a }, ctx, "diff: a: read_file: user denied")
    vim.bo[buf].modified = false
  end)

  it("checks every parameter before it asks for anything", function()
    local _, ctx = session()
    local a, path = held(ctx, "x\n"), { buffer = put("asked.txt", "y\n") }
    _G.ds.asked = {}
    for _, case in ipairs({
      { { a = path }, "b must be a handle or {buffer = path}" },
      { { a = path, b = 3 }, "b must be a handle or {buffer = path}" },
      { { a = path, b = {} }, "b must be a handle or {buffer = path}" },
      { { a = path, b = { buffer = "" } }, "b must be a handle or {buffer = path}" },
      { { a = path, b = { buffer = "x", tool = "bash" } }, "b must be a handle or {buffer = path}" },
      { { a = path, b = { tool = "x" } }, "b must be a handle or {buffer = path}" },
      { { a = path, b = "capture:99" }, "b: no capture capture:99 in this session" },
      { { a = path, b = a .. "/none" }, "has no stream none" },
      { { a = path, b = a, context = -1 }, "context must be an integer from 0 to 100" },
      { { a = path, b = a, context = 101 }, "context must be an integer from 0 to 100" },
      { { a = path, b = a, context = 1.5 }, "context must be an integer from 0 to 100" },
      { { a = path, b = a, name = "pipe" }, "the name pipe is reserved" },
    }) do refused(case[1], ctx, case[2]) end
    assert.same({}, _G.ds.asked)
  end)

  it("refuses an operand past the byte or line limit", function()
    assert.same({ 4 * 1024 * 1024, 200000 }, { defaults.diff_bytes, defaults.diff_lines })
    local _, ctx = session()
    local a, small = held(ctx, "a\nb\nc\n"), held(ctx, "x\n")
    pipeline.limits.diff_lines = 2
    refused({ a = small, b = a }, ctx, "diff: b has 3 lines; the limit is 2")
    pipeline.limits.diff_lines, pipeline.limits.diff_bytes = 3, 5
    refused({ a = a, b = small }, ctx, "diff: a has 6 bytes; the limit is 5")
    pipeline.limits.diff_bytes = 6
    assert.equal(3, diff({ a = a, b = small }, ctx).removed)
  end)

  it("cuts the middle of a long diff and keeps all of it", function()
    local buf, ctx = session()
    straps.config.max_tool_result_bytes = 20000
    local header, body, text = diff({ a = held(ctx, numbers(1, 5000)), b = held(ctx, numbers(1, 5000, "n")) }, ctx)
    assert.same({ 5000, 5000, 1 }, { header.added, header.removed, header.hunks })
    assert(#text <= 20000 - excerpt.diagnostics_reserve and #text > 11000, #text)
    assert(body:find("bytes omitted; " .. header.handle .. " holds all of it", 1, true))
    assert(body:find("+n5000\n$"))
    assert.equal(header.result_bytes + 2 * 5000 * 5 - 2 * 1107 + 5000, pipeline.usage(buf).bytes)
  end)

  it("returns a diff that cannot be kept and says why", function()
    local buf, ctx = session()
    local a, b = held(ctx, "a\n"), held(ctx, "b\n")
    pipeline.limits.capture_bytes = 5
    local header, body = diff({ a = a, b = b }, ctx)
    assert.equal(vim.NIL, header.handle)
    assert(header.unkept:find("exceeds the capture limit", 1, true))
    assert(body:find("+b", 1, true))
    assert.same({ bytes = 4, handles = 2, reserved = 0 }, pipeline.usage(buf))
    pipeline.limits.handles = 2
    refused({ a = a, b = b }, ctx, "capture limit reached (2 handles); release one with capture{release=...}")
    pipeline.limits.handles, pipeline.limits.session_bytes = 32, 4
    refused({ a = a, b = b }, ctx, "session capture quota is full")
  end)

  it("does not block the editor, runs once at a time and stops waiting on a cancel", function()
    local buf, ctx = session()
    local lines, other = {}, {}
    math.randomseed(7)
    for i = 1, 200000 do lines[i], other[i] = math.random(20), math.random(20) end
    local a, b = held(ctx, table.concat(lines, "\n") .. "\n"), held(ctx, table.concat(other, "\n") .. "\n")
    local other_buf, other_ctx = session()
    local quick = { a = held(other_ctx, "p\n"), b = held(other_ctx, "q\n") }
    local stop, hooks, second = false, {}, nil
    ctx.cancelled = function() return stop end
    ctx.on_cancel = function(fn) hooks[#hooks + 1] = fn end
    vim.defer_fn(function()
      second = { pcall(pipeline.diff, quick, other_ctx) }
      second.reserved, second.held = pipeline.usage(other_buf).reserved, pipeline.usage(buf).reserved
      stop = true
      for _, fn in ipairs(hooks) do fn() end
    end, 50)
    refused({ a = a, b = b }, ctx, "diff: cancelled; nothing kept")
    assert.is_false(second[1])
    assert(second[2]:find("another diff is still running", 1, true), second[2])
    assert.same({ 0, pipeline.limits.capture_bytes }, { second.reserved, second.held })
    assert.same({ 2, 0 }, { pipeline.usage(buf).handles, pipeline.usage(buf).reserved })
    stop = false
    ctx.on_cancel = nil
    local small = { a = held(ctx, "1\n"), b = held(ctx, "2\n") }
    refused(small, ctx, "another diff is still running")
    assert(vim.wait(30000, function() return (pcall(registry.call, "tool.diff", small, ctx)) end, 50), "the worker never ended")
  end)

  it("names the handle as asked and records both operands as its source", function()
    local _, ctx = session()
    local path = put("source.txt", "y\n")
    assert.equal("changes:2", diff({ a = held(ctx, "x\n"), b = { buffer = path }, name = "changes" }, ctx).handle)
    assert.equal("diff capture:1/stdout " .. path, registry.call("tool.handles", {}, ctx).handles[2].source)
  end)

  it("reports a worker failure and returns the quota", function()
    local buf, ctx = session()
    local a, b = held(ctx, "a\n"), held(ctx, "b\n")
    local real = vim.uv.new_work
    finally(function() vim.uv.new_work = real end)
    vim.uv.new_work = function(_, after) return { queue = function() vim.schedule(function() after(nil, "boom") end) end } end
    refused({ a = a, b = b }, ctx, "diff: boom")
    vim.uv.new_work = function() error("no thread", 0) end
    refused({ a = a, b = b }, ctx, "diff: no thread")
    assert.same({ bytes = 4, handles = 2, reserved = 0 }, pipeline.usage(buf))
    vim.uv.new_work = real
    assert.is_false(diff({ a = a, b = b }, ctx).identical)
  end)

  it("keeps nothing when the cancel comes while a file is read or as the worker ends", function()
    local buf, ctx = session()
    local a, b, path = held(ctx, "a\n"), held(ctx, "b\n"), put("same.txt", "a\n")
    local stop = false
    ctx.cancelled = function() return stop end
    _G.ds.guard = function()
      stop = true
      return true
    end
    refused({ a = a, b = { buffer = path } }, ctx, "diff: cancelled; nothing kept")
    assert.is_true(stop)
    stop = false
    ctx.await = function(fn)
      local result = await(fn)
      stop = true
      return result
    end
    refused({ a = a, b = b }, ctx, "diff: cancelled; nothing kept")
    assert.is_true(stop)
    assert.same({ bytes = 4, handles = 2, reserved = 0 }, pipeline.usage(buf))
  end)

  it("needs a session and cannot be a stage of another tool", function()
    local _, ctx = session()
    assert.same({ false, "diff: requires a session" }, { pcall(pipeline.diff, { a = "x", b = "y" }, {}) })
    for _, input in ipairs({ { "capture", { tool = "diff" } }, { "tee", { tool = "diff" } }, { "pipe", { command = "printf x", to = "diff", field = "a" } } }) do
      local ok, out = pcall(registry.call, "tool." .. input[1], input[2], ctx)
      assert.is_false(ok)
      assert(out:find("cannot be capture, pipe, tee, peek, handles or diff", 1, true), out)
    end
  end)
end)
