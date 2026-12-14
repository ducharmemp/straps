-- tests/lifecycle_events_spec.lua — the StrapsBlocked, StrapsUnblocked and StrapsSessionClosed User autocmds.
--   busted tests/lifecycle_events_spec.lua
-- No network: fn.provider is a stub that holds the run open. Covers StrapsBlocked on a session's first wait and
-- StrapsUnblocked on its last release, transitions only, ownership through isolated and child ctxs (a real parallel
-- batch included) and not through a bare or earlier run's ctx, the order at loop.stop and on unload, re-entrant
-- callbacks, StrapsSessionClosed across :bdelete, :bwipeout, :bunload and :edit!, and none during exit.

local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
dofile(root .. "/tests/helpers/route_stub.lua").install()

local straps = require("straps").setup({})
straps.config.session_dir = vim.fn.tempname()
straps.config.stop_backstop_ms = 400

local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
local attention = require("straps.attention")

local function define(name, kind, source, extra)
  local spec = { name = name, kind = kind, doc = "test", source = source }
  for k, v in pairs(extra or {}) do spec[k] = v end
  registry.define(spec, { scope = "global" })
end

define("hook.confirm", "hook", "return function() return true end")

local HOLD_PROVIDER = [[
return function(req, ctx)
  _G.run_ctx = ctx
  ctx.await(function(resolve)
    _G.run_resolve = resolve
    ctx.on_cancel(function() resolve() end)
  end)
  return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } }
end]]
define("fn.provider", "fn", HOLD_PROVIDER)

local log = {}
local PATTERNS = { "StrapsBlocked", "StrapsUnblocked", "StrapsStatusChanged", "StrapsRunEnd", "StrapsSessionClosed" }
local group = vim.api.nvim_create_augroup("lifecycle_events_spec", { clear = true })
for _, pattern in ipairs(PATTERNS) do
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = pattern,
    callback = function(args) log[#log + 1] = { pattern = pattern, data = args.data } end,
  })
end

local function seq(bufnr, only)
  local out = {}
  for _, e in ipairs(log) do
    if e.data and e.data.bufnr == bufnr and (not only or only[e.pattern]) then out[#out + 1] = e.pattern end
  end
  return out
end

local WAITS = { StrapsBlocked = true, StrapsUnblocked = true }

local function count(bufnr, pattern)
  local n = 0
  for _, e in ipairs(log) do
    if e.pattern == pattern and e.data and e.data.bufnr == bufnr then n = n + 1 end
  end
  return n
end

local function first_data(bufnr, pattern)
  for _, e in ipairs(log) do
    if e.pattern == pattern and e.data and e.data.bufnr == bufnr then return e.data end
  end
end

local function settle() vim.wait(100, function() return false end, 10) end

local function wait_idle(bufnr)
  assert(vim.wait(10000, function() return not loop.running(bufnr) end, 10), "run did not finish in time")
end

local function start(bufnr)
  bufnr = bufnr or state.new_session()
  state.append_text(bufnr, "go")
  _G.run_ctx, _G.run_resolve = nil, nil
  loop.start(bufnr)
  assert(vim.wait(5000, function() return _G.run_resolve ~= nil end, 10), "stub provider was not reached")
  return bufnr, _G.run_ctx
end

local function finish(bufnr)
  _G.run_resolve()
  wait_idle(bufnr)
end

it("the first wait of a run fires StrapsBlocked with bufnr and kind", function()
  local b, ctx = start()
  log = {}
  local release = attention.wait(ctx, "permission")
  assert.are.equal(1, #log)
  assert.are.equal("StrapsBlocked", log[1].pattern)
  assert.are.same({ bufnr = b, kind = "permission" }, log[1].data)
  release()
  finish(b)
end)

it("only the blocked and unblocked transitions fire", function()
  local b, ctx = start()
  local first = attention.wait(ctx, "permission")
  log = {}
  local second = attention.wait(ctx, "question")
  assert.are.same({}, seq(b, WAITS))
  first()
  assert.are.same({}, seq(b, WAITS))
  second()
  assert.are.same({ "StrapsUnblocked" }, seq(b, WAITS))
  assert.are.same({ bufnr = b }, first_data(b, "StrapsUnblocked"))
  second()
  assert.are.same({ "StrapsUnblocked" }, seq(b, WAITS))
  finish(b)
end)

it("waits count for the active run's derived ctxs only", function()
  local b, first_ctx = start()
  finish(b)
  local _, ctx = start(b)
  log = {}
  local bare = attention.wait({ bufnr = b }, "permission")
  local stale = attention.wait(first_ctx, "permission")
  assert.are.same({}, seq(b, WAITS))
  bare()
  stale()
  local isolated = attention.wait(setmetatable({}, { __index = ctx }), "permission")
  assert.are.same({ "StrapsBlocked" }, seq(b, WAITS))
  isolated()
  log = {}
  local child = attention.wait({ parent_ctx = ctx, bufnr = b }, "permission")
  assert.are.same({ "StrapsBlocked" }, seq(b, WAITS))
  child()
  finish(b)
end)

it("a wait inside a parallel batch tool body fires StrapsBlocked", function()
  _G.batch_calls = 0
  define("tool.lifecycle_ask", "tool", [[
return function(input, ctx)
  if input.wait then _G.batch_release = require("straps.attention").wait(ctx, "question") end
  return "ok"
end]], { capability = "read", read = true })
  define("fn.provider", "fn", [[
return function(req, ctx)
  _G.batch_calls = _G.batch_calls + 1
  if _G.batch_calls == 1 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "t1", name = "lifecycle_ask", input = { wait = true } },
      { type = "tool_use", id = "t2", name = "lifecycle_ask", input = vim.empty_dict() },
    } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } }
end]])
  local b = state.new_session()
  state.append_text(b, "go")
  log = {}
  local ok, err = pcall(function()
    loop.start(b)
    wait_idle(b)
  end)
  define("fn.provider", "fn", HOLD_PROVIDER)
  registry.remove("tool.lifecycle_ask", { scope = "global" })
  if _G.batch_release then _G.batch_release() end
  assert(ok, err)
  assert.are.equal(2, _G.batch_calls)
  assert.are.equal(1, count(b, "StrapsBlocked"))
end)

it("loop.stop while blocked fires StrapsUnblocked before the idle status and StrapsRunEnd", function()
  local b, ctx = start()
  local release = attention.wait(ctx, "permission")
  log = {}
  loop.stop(b)
  wait_idle(b)
  assert(vim.wait(5000, function() return count(b, "StrapsRunEnd") == 1 end, 10), "no StrapsRunEnd")
  local only = { StrapsUnblocked = true, StrapsStatusChanged = true, StrapsRunEnd = true }
  assert.are.same({ "StrapsUnblocked", "StrapsStatusChanged", "StrapsRunEnd" }, seq(b, only))
  release()
  assert.are.equal(1, count(b, "StrapsUnblocked"))

  local quiet = start()
  log = {}
  finish(quiet)
  assert.are.equal(1, count(quiet, "StrapsRunEnd"))
  assert.are.equal(0, count(quiet, "StrapsUnblocked"))
end)

for _, cmd in ipairs({ "bdelete!", "bwipeout!" }) do
  it(cmd .. " fires StrapsUnblocked only while blocked", function()
    local b, ctx = start()
    local release = attention.wait(ctx, "permission")
    log = {}
    vim.cmd(cmd .. " " .. b)
    assert.are.same({ "StrapsUnblocked" }, seq(b, WAITS))
    release()
    if loop.running(b) then loop.stop(b) end
    wait_idle(b)

    local quiet = start()
    log = {}
    vim.cmd(cmd .. " " .. quiet)
    assert.are.equal(0, count(quiet, "StrapsUnblocked"))
    if loop.running(quiet) then loop.stop(quiet) end
    wait_idle(quiet)
  end)
end

it("StrapsSessionClosed fires once per close that stays in effect", function()
  local function closes(setup)
    log = {}
    local b = setup()
    settle()
    return count(b, "StrapsSessionClosed")
  end
  assert.are.equal(1, closes(function()
    local b = state.new_session()
    vim.cmd("bdelete! " .. b)
    settle()
    vim.cmd("bwipeout! " .. b)
    return b
  end), "bdelete then bwipeout")
  assert.are.equal(1, closes(function()
    local b = state.new_session()
    vim.cmd("bwipeout! " .. b)
    return b
  end), "bwipeout")
  assert.are.equal(1, closes(function()
    local b = state.new_session()
    vim.cmd("bunload! " .. b)
    return b
  end), "bunload")
  assert.are.equal(0, closes(function()
    local b = state.new_session()
    state.persist(b)
    vim.api.nvim_set_current_buf(b)
    vim.cmd("edit!")
    return b
  end), "edit!")
  assert.are.equal(0, closes(function()
    local b = state.new_session()
    vim.cmd("bunload! " .. b .. " | buffer " .. b)
    return b
  end), "bunload then buffer in one tick")
  assert.are.equal(1, closes(function()
    local b = state.new_session()
    state.persist(b)
    vim.api.nvim_set_current_buf(b)
    vim.cmd("edit! | enew | bdelete " .. b)
    return b
  end), "edit! | enew | bdelete in one command line")
  assert.are.equal(0, closes(function()
    local b = vim.api.nvim_create_buf(true, false)
    vim.cmd("bwipeout! " .. b)
    return b
  end), "non-session buffer")
end)

describe("re-entrant callbacks", function()
  local reentry
  before_each(function() reentry = vim.api.nvim_create_augroup("lifecycle_reentry", { clear = true }) end)
  after_each(function() vim.api.nvim_del_augroup_by_id(reentry) end)

  local function on(pattern, fn)
    local done = false
    vim.api.nvim_create_autocmd("User", {
      group = reentry,
      pattern = pattern,
      callback = function()
        if done then return end
        done = true
        fn()
      end,
    })
  end

  it("a StrapsBlocked callback that opens a second wait", function()
    local b, ctx = start()
    local extra
    on("StrapsBlocked", function() extra = attention.wait(ctx, "question") end)
    log = {}
    local release = attention.wait(ctx, "permission")
    release()
    extra()
    assert.are.same({ "StrapsBlocked", "StrapsUnblocked" }, seq(b, WAITS))
    finish(b)
  end)

  it("a StrapsUnblocked callback from a release that opens a new wait", function()
    local b, ctx = start()
    local extra
    on("StrapsUnblocked", function() extra = attention.wait(ctx, "question") end)
    log = {}
    local release = attention.wait(ctx, "permission")
    release()
    extra()
    assert.are.same({ "StrapsBlocked", "StrapsUnblocked", "StrapsBlocked", "StrapsUnblocked" }, seq(b, WAITS))
    finish(b)
  end)

  it("a StrapsUnblocked callback from run end records no wait on the ended run", function()
    local b, ctx = start()
    local extra, observed = nil, "unset"
    on("StrapsUnblocked", function()
      extra = attention.wait(ctx, "permission")
      observed = attention.permission_wait(b)
    end)
    local release = attention.wait(ctx, "permission")
    loop.stop(b)
    assert(vim.wait(5000, function() return observed ~= "unset" end, 10), "callback did not run")
    assert.is_nil(observed)
    extra()
    release()
    wait_idle(b)
  end)

  it("a StrapsUnblocked callback from bdelete! records no wait on the unloaded session", function()
    local b, ctx = start()
    local extra, observed = nil, "unset"
    on("StrapsUnblocked", function()
      extra = attention.wait(ctx, "permission")
      observed = attention.permission_wait(b)
    end)
    local release = attention.wait(ctx, "permission")
    vim.cmd("bdelete! " .. b)
    assert.are_not.equal("unset", observed)
    assert.is_nil(observed)
    extra()
    release()
    loop.stop(b)
    wait_idle(b)
  end)
end)

describe("exit", function()
  local function child(commands)
    local tmp = vim.fn.tempname()
    vim.fn.mkdir(tmp, "p")
    local marker = tmp .. "/marker"
    local reached = tmp .. "/reached"
    local argv = {
      vim.v.progpath, "--headless", "-u", "NORC", "-i", "NONE",
      "--cmd", "set rtp^=" .. root,
      "--cmd", "lua require('straps').setup({ session_dir = '" .. tmp .. "/sessions' })",
      "-c", "lua _G.lifecycle_buf = require('straps.state').new_session()",
      "-c", "lua vim.api.nvim_create_autocmd('User', { pattern = 'StrapsSessionClosed', callback = function()"
        .. " local f = assert(io.open('" .. marker .. "', 'w')); f:write('x'); f:close() end })",
      "-c", "lua assert(vim.b[_G.lifecycle_buf].straps_session == true);"
        .. " local f = assert(io.open('" .. reached .. "', 'w')); f:write('x'); f:close()",
    }
    for _, c in ipairs(commands) do
      argv[#argv + 1] = "-c"
      argv[#argv + 1] = c
    end
    local res = vim.system(argv, {
      cwd = tmp,
      clear_env = true,
      env = {
        PATH = os.getenv("PATH"),
        HOME = tmp,
        XDG_CONFIG_HOME = tmp .. "/config",
        XDG_DATA_HOME = tmp .. "/data",
        XDG_STATE_HOME = tmp .. "/state",
        XDG_CACHE_HOME = tmp .. "/cache",
      },
    }):wait(30000)
    assert(res.code == 0, "child failed: " .. tostring(res.stderr))
    assert(vim.uv.fs_stat(reached), "child did not create its session: " .. tostring(res.stderr))
    assert(not tostring(res.stderr):find("E5108", 1, true), "child raised: " .. tostring(res.stderr))
    return vim.uv.fs_stat(marker) ~= nil
  end

  it("quitting with a loaded session fires no StrapsSessionClosed", function()
    assert.is_false(child({ "qa!" }))
  end)

  it("a wipeout followed by a wait fires StrapsSessionClosed in the child", function()
    assert.is_true(child({ "lua vim.cmd('bwipeout! ' .. _G.lifecycle_buf); vim.wait(200, function() return false end)",
      "qa!" }))
  end)

  it("a wipeout and quit in one command line fires no StrapsSessionClosed", function()
    assert.is_false(child({ "execute 'bwipeout! ' .. luaeval('_G.lifecycle_buf') .. ' | qa!'" }))
  end)
end)
