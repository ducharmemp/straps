-- tests/main_thread_spec.lua — tool paths that used to block Neovim's main thread.
--   busted tests/main_thread_spec.lua
-- Covers: read_file reads only the requested range; the session findings store
-- loads no buffer and places tracking marks when a buffer loads; set_locations
-- yields between bufadd calls with a run ctx and refuses a session wiped while
-- it yielded; glob runs glob() in a child Neovim through ctx.await and returns
-- what vim.fn.glob returns; fn.system_prompt_env serves cached git values
-- without waiting after the first call for a working directory; findings.pacer
-- yields after a slice and reports a cancel; findings.wait_turn makes a waiter
-- yield once a slice has passed, lets one of several yielding waiters claim per
-- tick, lets a waiter inside the slice through, and reports a cancel.

local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

require("straps").config.session_dir = vim.fn.tempname()

local registry = require("straps.registry")
require("straps.tools").register()
require("straps.provider").register()
local findings = require("straps.findings")

local unpack = unpack or table.unpack
local function pack(...) return { n = select("#", ...), ... } end

local function drive(thunk, bufnr)
  local out, finished, failure, co
  local slices = 1
  local ctx = {
    bufnr = bufnr or 0,
    await = function(start)
      local resolved = false
      start(function(...)
        if resolved then return end
        resolved = true
        local a = pack(...)
        vim.schedule(function()
          if coroutine.status(co) == "suspended" then
            slices = slices + 1
            local ok, e = coroutine.resume(co, unpack(a, 1, a.n))
            if not ok then finished, failure = true, e end
          end
        end)
      end)
      return coroutine.yield()
    end,
  }
  co = coroutine.create(function()
    out = thunk(ctx)
    finished = true
  end)
  local ok, err = coroutine.resume(co)
  if not ok then error(err) end
  vim.wait(20000, function() return finished end, 10)
  assert(finished, "drive: thunk did not finish")
  if failure then error(failure, 0) end
  return out, slices
end

local function write(path, text)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end

local function session_buffer()
  local b = vim.api.nvim_create_buf(false, true)
  vim.b[b].straps_session = true
  return b
end

-- --------------------------------------------------------------- read_file

it("read_file returns the requested range and never copies the whole buffer", function()
  local path = vim.fn.tempname() .. ".txt"
  local lines = {}
  for i = 1, 50 do lines[i] = "row " .. i end
  write(path, table.concat(lines, "\n") .. "\n")
  local get_lines, whole = vim.api.nvim_buf_get_lines, false
  vim.api.nvim_buf_get_lines = function(buf, first, last, strict)
    if first == 0 and last == -1 then whole = true end
    return get_lines(buf, first, last, strict)
  end
  finally(function() vim.api.nvim_buf_get_lines = get_lines end)
  local out = registry.call("tool.read_file", { path = path, offset = 10, limit = 3 }, { bufnr = 0 })
  local past = registry.call("tool.read_file", { path = path, offset = 60 }, { bufnr = 0 })
  local fractional = registry.call("tool.read_file", { path = path, offset = 2.5, limit = 1.5 }, { bufnr = 0 })
  assert.are.equal("  2\trow 2\n[truncated: showing lines 2-2 of 50; call read_file again with offset=3 to continue]", fractional)
  assert.are.equal("  10\trow 10\n  11\trow 11\n  12\trow 12\n"
    .. "[truncated: showing lines 10-12 of 50; call read_file again with offset=13 to continue]", out)
  assert.are.equal("read_file: " .. path .. " has 50 lines; offset 60 is past the end", past)
  assert.is_false(whole, "read_file copied the whole buffer")
end)

-- ---------------------------------------------------------- findings store

local function yield_every_bufadd()
  local saved = findings.slice_ms
  findings.slice_ms = 0
  finally(function() findings.slice_ms = saved end)
end

local function fixture_tree(count)
  local dir = vim.fn.tempname()
  local items = {}
  for i = 1, count do
    local path = dir .. "/f" .. i .. ".txt"
    write(path, "one\ntwo\nneedle\nfour\n")
    items[i] = { filename = path, lnum = 3, col = 1, text = "needle" }
  end
  return dir, items
end

it("the session store loads no buffer and tracks a line once its buffer loads", function()
  local _, items = fixture_tree(3)
  local s = session_buffer()
  local kind = findings.set_locations(s, { title = "t", items = items })
  assert.are.equal(findings.STORE_KIND, kind)
  for _, it in ipairs(items) do
    local b = vim.fn.bufnr(it.filename)
    assert.is_true(b > 0, "no buffer for " .. it.filename)
    assert.is_false(vim.api.nvim_buf_is_loaded(b), "store loaded " .. it.filename)
  end
  local first = vim.fn.bufnr(items[1].filename)
  vim.fn.bufload(first)
  vim.api.nvim_buf_set_lines(first, 0, 0, false, { "inserted" })
  local got = findings.get_locations(s)
  assert.are.equal(4, got[1].lnum, "mark placed on BufReadPost did not track the insert")
  assert.are.equal(3, got[2].lnum)
  vim.api.nvim_buf_delete(s, { force = true })
end)

it("the store places marks for a buffer loaded without autocmds on its next read", function()
  local _, items = fixture_tree(1)
  local s = session_buffer()
  findings.set_locations(s, { title = "t", items = items })
  local b = vim.fn.bufnr(items[1].filename)
  vim.cmd("noautocmd call bufload(" .. b .. ")")
  findings.get_locations(s)
  vim.api.nvim_buf_set_lines(b, 0, 0, false, { "a", "b" })
  assert.are.equal(5, findings.get_locations(s)[1].lnum)
  vim.api.nvim_buf_delete(s, { force = true })
end)

it("a store replaced before its buffer loads places no marks for the old entries", function()
  local _, items = fixture_tree(1)
  local s = session_buffer()
  findings.set_locations(s, { title = "old", items = items })
  findings.set_locations(s, { title = "empty", items = {} })
  local b = vim.fn.bufnr(items[1].filename)
  vim.fn.bufload(b)
  findings.get_locations(s)
  assert.are.equal(0, #vim.api.nvim_buf_get_extmarks(b, vim.api.nvim_create_namespace("straps_findings_tracking"), 0, -1, {}))
  vim.api.nvim_buf_delete(s, { force = true })
end)

it("set_locations with a run ctx yields between bufadd calls", function()
  local _, items = fixture_tree(4)
  local s = session_buffer()
  yield_every_bufadd()
  local kind, slices = drive(function(ctx) return findings.set_locations(s, { title = "t", items = items }, false, ctx) end)
  assert.are.equal(findings.STORE_KIND, kind)
  assert.is_true(slices > #items, "set_locations did not yield before each bufadd: " .. slices .. " slices")
  assert.are.equal(4, #findings.get_locations(s))
  vim.api.nvim_buf_delete(s, { force = true })
end)

it("set_locations refuses a session wiped while it yielded and leaves quickfix alone", function()
  local _, items = fixture_tree(2)
  local s = session_buffer()
  vim.fn.setqflist({}, " ", { title = "untouched", items = {} })
  yield_every_bufadd()
  local kind = drive(function(ctx)
    vim.schedule(function() vim.api.nvim_buf_delete(s, { force = true }) end)
    return findings.set_locations(s, { title = "t", items = items }, false, ctx)
  end)
  assert.is_nil(kind)
  assert.are.equal("untouched", vim.fn.getqflist({ title = 0 }).title)
end)

it("set_locations stops when the run is cancelled while it yields", function()
  local _, items = fixture_tree(3)
  local s = session_buffer()
  findings.set_locations(s, { title = "before", items = {} })
  yield_every_bufadd()
  local cancelled = false
  local kind = drive(function(ctx)
    ctx.cancelled = function() return cancelled end
    vim.schedule(function() cancelled = true end)
    return findings.set_locations(s, { title = "after", items = items }, false, ctx)
  end)
  assert.is_nil(kind)
  assert.are.equal("before", findings.stored(s).title)
  vim.api.nvim_buf_delete(s, { force = true })
end)

it("set_locations re-resolves a file whose buffer was wiped while it yielded", function()
  local _, items = fixture_tree(2)
  local s = session_buffer()
  yield_every_bufadd()
  local wiped, done = nil, false
  drive(function(ctx)
    local function wipe_when_added()
      if done then return end
      local b = vim.fn.bufnr(items[1].filename)
      if b > 0 then
        wiped = b
        return vim.api.nvim_buf_delete(b, { force = true })
      end
      vim.schedule(wipe_when_added)
    end
    vim.schedule(wipe_when_added)
    local kind = findings.set_locations(s, { title = "t", items = items }, false, ctx)
    done = true
    return kind
  end)
  assert.is_number(wiped, "the first file's buffer was never wiped during a yield")
  local got = findings.get_locations(s)
  assert.are_not.equal(wiped, got[1].bufnr)
  for _, e in ipairs(got) do
    assert.is_true(vim.api.nvim_buf_is_valid(e.bufnr), "stored a wiped buffer")
  end
  vim.api.nvim_buf_delete(s, { force = true })
end)

it("one BufReadPost autocmd serves a session store and goes with the session", function()
  local _, items = fixture_tree(1)
  local function count()
    local n = 0
    for _, a in ipairs(vim.api.nvim_get_autocmds({ event = "BufReadPost" })) do
      if a.callback and debug.getinfo(a.callback, "S").source:find("findings.lua", 1, true) then n = n + 1 end
    end
    return n
  end
  local before = count()
  local s = session_buffer()
  findings.set_locations(s, { title = "a", items = items })
  findings.set_locations(s, { title = "b", items = items })
  assert.are.equal(before + 1, count())
  vim.api.nvim_buf_delete(s, { force = true })
  assert.are.equal(before, count())
end)

it("locations_do edits a store whose buffers were never loaded and keeps tracking", function()
  local _, items = fixture_tree(1)
  items[2] = vim.tbl_extend("force", items[1], { lnum = 4, text = "four" })
  local s = session_buffer()
  findings.set_locations(s, { title = "t", items = items })
  local b = vim.fn.bufnr(items[1].filename)
  assert.is_false(vim.api.nvim_buf_is_loaded(b))
  local ok, err = findings.locations_do(s, [[s/$/\rX/]])
  assert(ok, err)
  local got = findings.get_locations(s)
  assert.are.same({ 3, 5 }, { got[1].lnum, got[2].lnum })
  vim.api.nvim_buf_set_lines(b, 0, 0, false, { "top" })
  got = findings.get_locations(s)
  assert.are.same({ 4, 6 }, { got[1].lnum, got[2].lnum })
  assert.are.equal(2, #vim.api.nvim_buf_get_extmarks(b, vim.api.nvim_create_namespace("straps_findings_tracking"), 0, -1, {}))
  vim.api.nvim_buf_delete(s, { force = true })
end)

-- -------------------------------------------------------------------- glob

it("glob in a child Neovim returns what vim.fn.glob returns and yields", function()
  local dir = vim.fn.tempname()
  for _, name in ipairs({ "a.lua", "b.lua", "c.txt", "sub/d.lua", "sub/deep/e.lua", "sub/x.o", ".hidden.lua", "a.bak", "c.h" }) do
    write(dir .. "/" .. name, "x")
  end
  local cwd, wildignore, suffixes = vim.fn.getcwd(), vim.o.wildignore, vim.o.suffixes
  finally(function()
    vim.o.wildignore, vim.o.suffixes = wildignore, suffixes
    vim.cmd.cd(cwd)
  end)
  vim.cmd.cd(dir)
  vim.o.wildignore = "*.o"
  vim.o.suffixes = ""
  local results = {}
  for _, pattern in ipairs({ "*.lua", "**/*.lua", "?.lua", "[ab].lua", "{a,c}.*", "sub/*", "*" }) do
    local out, slices = drive(function(ctx) return registry.call("tool.glob", { pattern = pattern }, ctx) end)
    local expected = vim.fn.glob(pattern, false, true)
    results[#results + 1] = { pattern = pattern, out = out, slices = slices, expected = table.concat(expected, "\n") }
  end
  local ok, err = pcall(drive, function(ctx) return registry.call("tool.glob", { pattern = "{a" }, ctx) end)
  local sync_ok, sync_err = pcall(registry.call, "tool.glob", { pattern = "{a" }, { bufnr = 0 })
  for _, r in ipairs(results) do
    assert.are.equal(r.expected, r.out, "pattern " .. r.pattern)
    assert.is_true(r.slices > 1, "glob did not yield for " .. r.pattern)
  end
  assert.is_false(ok)
  assert.is_false(sync_ok)
  assert.are.equal(tostring(sync_err), tostring(err))
end)

it("glob runs in place when the child cannot start", function()
  local system = vim.system
  vim.system = function() error("no spawn") end
  finally(function() vim.system = system end)
  local ok, out = pcall(drive, function(ctx) return registry.call("tool.glob", { pattern = "lua/straps/*.lua" }, ctx) end)
  vim.system = system
  assert(ok, out)
  assert.are.equal(table.concat(vim.fn.glob("lua/straps/*.lua", false, true), "\n"), out)
  assert.are.equal(0, registry.subprocess_state().in_flight)
end)

it("glob reports a child that was killed and releases its subprocess slot", function()
  local ok, err = pcall(drive, function(ctx)
    local cancels = {}
    ctx.on_cancel = function(fn) cancels[#cancels + 1] = fn end
    vim.schedule(function() for _, fn in ipairs(cancels) do fn() end end)
    return registry.call("tool.glob", { pattern = "**/*" }, ctx)
  end)
  assert.is_false(ok)
  assert.truthy(tostring(err):find("glob: the glob process failed", 1, true), tostring(err))
  assert.are.equal(0, registry.subprocess_state().in_flight)
end)

-- ---------------------------------------------------------- env prompt git

it("fn.system_prompt_env waits only on the first call for a git repository", function()
  local repo = vim.fn.tempname()
  vim.fn.mkdir(repo, "p")
  assert(vim.system({ "git", "init", "-q", "-b", "trunk", repo }):wait().code == 0)
  assert(vim.system({ "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false",
    "commit", "-q", "--allow-empty", "-m", "init" }):wait().code == 0)
  write(repo .. "/dirty.txt", "x")
  local cwd = vim.fn.getcwd()
  vim.cmd.cd(repo)
  local system, waits = vim.system, 0
  finally(function()
    vim.system = system
    vim.cmd.cd(cwd)
  end)
  vim.system = function(cmd, opts, on_exit)
    local proc = system(cmd, opts, on_exit)
    if on_exit then return proc end
    return setmetatable({ wait = function(self, ...) waits = waits + 1; return proc:wait(...) end }, { __index = proc })
  end
  local first = registry.call("fn.system_prompt_env")
  local first_waits = waits
  local cache = require("straps.provider").git_status_cache
  local entry = cache[vim.fn.getcwd()]
  assert(vim.wait(5000, function() return entry and not entry.running.branch and not entry.running.status end, 10), "refresh did not finish")
  write(repo .. "/second.txt", "x")
  local second = registry.call("fn.system_prompt_env")
  local second_waits = waits - first_waits
  assert(vim.wait(5000, function() return not entry.running.status end, 10), "refresh did not finish")
  local third = registry.call("fn.system_prompt_env")
  assert.are.equal(2, first_waits)
  assert.are.equal(0, second_waits)
  assert.truthy(first:find("vcs: git %(branch trunk%), dirty: 1 changed files"), first)
  assert.truthy(second:find("vcs: git %(branch trunk%), dirty: 1 changed files"), second)
  assert.truthy(third:find("vcs: git %(branch trunk%), dirty: 2 changed files"), third)
end)

it("fn.system_prompt_env keeps a worktree inside a repository apart from the repository", function()
  local repo = vim.fn.tempname()
  vim.fn.mkdir(repo, "p")
  assert(vim.system({ "git", "init", "-q", "-b", "trunk", repo }):wait().code == 0)
  assert(vim.system({ "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false",
    "commit", "-q", "--allow-empty", "-m", "init" }):wait().code == 0)
  assert(vim.system({ "git", "-C", repo, "worktree", "add", "-q", "-b", "side", "wt" }):wait().code == 0)
  local cwd = vim.fn.getcwd()
  finally(function() vim.cmd.cd(cwd) end)
  vim.cmd.cd(repo .. "/wt")
  local inner = registry.call("fn.system_prompt_env")
  vim.cmd.cd(repo)
  local outer = registry.call("fn.system_prompt_env")
  assert.truthy(inner:find("vcs: git %(branch side%)"), inner)
  assert.truthy(outer:find("vcs: git %(branch trunk%)"), outer)
end)

-- ------------------------------------------------------------------- pacer

local function fake_ctx(cancelled)
  return { await = function(start) start(function() end) return coroutine.yield() end,
    cancelled = function() return cancelled end }
end

it("findings.pacer yields once a slice has passed and reports a cancel after the yield", function()
  local saved = findings.slice_ms
  finally(function() findings.slice_ms = saved end)
  findings.slice_ms = 1000
  local pace, yields = findings.pacer(fake_ctx(false))
  assert.is_false(yields, "pacer yields outside a coroutine")
  assert.is_true(pace())
  local results = {}
  local ctx = fake_ctx(false)
  local co = coroutine.create(function()
    local p = findings.pacer(ctx)
    results[#results + 1] = p()
    findings.slice_ms = 0
    results[#results + 1] = p()
    ctx.cancelled = function() return true end
    results[#results + 1] = p()
  end)
  assert(coroutine.resume(co))
  assert.are.same({ true }, results)
  assert.are.equal("suspended", coroutine.status(co))
  assert(coroutine.resume(co))
  assert.are.same({ true, true }, results)
  assert(coroutine.resume(co))
  assert.are.same({ true, true, false }, results)
end)

it("findings.wait_turn lets one of two waiting coroutines spawn per tick", function()
  local saved = findings.slice_ms
  finally(function() findings.slice_ms = saved end)
  findings.slice_ms = 0
  local clock = findings.shared_clock()
  local order = {}
  local function waiter(name)
    local co = coroutine.create(function()
      assert.is_true(findings.wait_turn(clock, fake_ctx(false)))
      order[#order + 1] = name
    end)
    assert(coroutine.resume(co))
    return co
  end
  local a, b = waiter("a"), waiter("b")
  assert(coroutine.resume(a))
  assert(coroutine.resume(b))
  assert.are.same({ "a" }, order)
  assert(coroutine.resume(b))
  assert.are.same({ "a", "b" }, order)
end)

it("findings.wait_turn returns false when the run is cancelled while it waits", function()
  local saved = findings.slice_ms
  finally(function() findings.slice_ms = saved end)
  findings.slice_ms = 0
  local result
  local co = coroutine.create(function() result = findings.wait_turn(findings.shared_clock(), fake_ctx(true)) end)
  assert(coroutine.resume(co))
  assert(coroutine.resume(co))
  assert.is_false(result)
end)

it("findings.pacer reports a cancel that arrives during its yield", function()
  local saved = findings.slice_ms
  finally(function() findings.slice_ms = saved end)
  findings.slice_ms = 0
  local cancelled = false
  local ctx = { await = function(start)
    start(function() end)
    cancelled = true
    return coroutine.yield()
  end, cancelled = function() return cancelled end }
  local result
  local co = coroutine.create(function() result = findings.pacer(ctx)() end)
  assert(coroutine.resume(co))
  assert(coroutine.resume(co))
  assert.is_false(result)
end)

it("findings.wait_turn lets a waiter that lost the claim through without yielding again inside the slice", function()
  local saved = findings.slice_ms
  finally(function() findings.slice_ms = saved end)
  findings.slice_ms = 1000
  local clock = findings.shared_clock()
  clock.last = vim.uv.hrtime() - 2000 * 1e6
  local order = {}
  local function waiter(name)
    local co = coroutine.create(function()
      assert.is_true(findings.wait_turn(clock, fake_ctx(false)))
      order[#order + 1] = name
    end)
    assert(coroutine.resume(co))
    return co
  end
  local a, b = waiter("a"), waiter("b")
  assert(coroutine.resume(a))
  assert(coroutine.resume(b))
  assert.are.same({ "a", "b" }, order)
  assert.are.equal("dead", coroutine.status(b))
end)

it("findings.wait_turn lets a waiter through without yielding inside the slice, and outside a coroutine", function()
  local saved = findings.slice_ms
  finally(function() findings.slice_ms = saved end)
  findings.slice_ms = 1000
  local clock = findings.shared_clock()
  local result
  local co = coroutine.create(function() result = findings.wait_turn(clock, fake_ctx(false)) end)
  assert(coroutine.resume(co))
  assert.are.equal("dead", coroutine.status(co))
  assert.is_true(result)
  findings.slice_ms = 0
  assert.is_true(findings.wait_turn(clock, fake_ctx(false)))
end)
