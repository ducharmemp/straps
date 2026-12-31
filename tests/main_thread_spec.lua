-- tests/main_thread_spec.lua — tool paths that used to block Neovim's main thread.
--   busted tests/main_thread_spec.lua
-- Covers: read_file reads only the requested range; the session findings store
-- loads no buffer and places tracking marks when a buffer loads; set_locations
-- yields between bufadd calls with a run ctx and refuses a session wiped while
-- it yielded; glob yields between folders, starts no process and returns
-- what vim.fn.glob returns; fn.system_prompt_env starts no process in a git
-- repository and reads the branch from the git directory's HEAD; findings.pacer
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
  if not ok then error(err, 0) end
  vim.wait(20000, function() return finished end, 1)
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

local glob_tree = {
  "a.lua", "B.lua", "_x.lua", "c.txt", ".hidden.lua", "a.bak", "c.h", "noext", "sub/d.lua", "sub/deep/e.lua", "sub/x.o", "sub/.dot/y.lua",
  "a-b/f.lua", "a b/f.lua", "we[ird/f.lua", "{a,b}/f.lua", "$HOME/f.lua", "~/f.lua", "it's/f.lua", "b\\s/f.lua", "node_modules/m.lua",
  "caf\195\169/f.lua",
}

local function glob_folder(names)
  local dir, cwd = vim.uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h")) .. "/" .. vim.uv.hrtime(), vim.fn.getcwd()
  local kept = {}
  for _, name in ipairs({ "wildignore", "wildignorecase", "fileignorecase", "suffixes", "shell" }) do kept[name] = vim.o[name] end
  for _, name in ipairs(names) do write(dir .. "/" .. name, "x") end
  vim.cmd.cd(dir)
  finally(function()
    for name, value in pairs(kept) do vim.o[name] = value end
    for _, name in ipairs({ "GLOB_FOLDER", "GLOB_NAME", "GLOB_RAN", "GLOB_S", "GLOB_X" }) do vim.env[name] = nil end
    vim.cmd.cd(cwd)
    vim.fn.delete(dir, "rf")
  end)
  return dir
end

local function expand(pattern, ctx_change)
  return drive(function(ctx)
    if ctx_change then ctx_change(ctx) end
    return require("straps.glob").expand(pattern, ctx)
  end)
end

local function with_eager_yields(run)
  local hrtime, now = vim.uv.hrtime, 0
  vim.uv.hrtime = function()
    now = now + 6e6
    return now
  end
  local result = vim.F.pack_len(pcall(run))
  vim.uv.hrtime = hrtime
  return vim.F.unpack_len(result)
end

local GLOB_OPTIONS = {
  { "the default options", {} },
  { "wildignore", { wildignore = "*.o,*/node_modules/*" } },
  { "wildignore on a relative folder", { wildignore = "sub/*" } },
  { "wildignore on the name of a folder", { wildignore = "sub/" } },
  { "wildignorecase", { wildignorecase = true } },
  { "fileignorecase", { fileignorecase = true } },
  { "no suffixes", { suffixes = "" } },
  { "suffixes with a space", { suffixes = ".txt, .lua" } },
  { "suffixes that start with a space", { suffixes = " xt" } },
  { "suffixes with an empty entry", { suffixes = ".lua,,.txt" } },
  { "suffixes with a second dot", { suffixes = ".tar.lua" } },
  { "suffixes with a trailing comma", { suffixes = ".lua," } },
}
for _, case in ipairs(GLOB_OPTIONS) do
  it("glob returns the list of vim.fn.glob with " .. case[1], function()
    local dir = glob_folder(glob_tree)
    vim.env.GLOB_FOLDER = dir
    for name, value in pairs(case[2]) do vim.o[name] = value end
    for _, pattern in ipairs({ "**/*.lua", "**/*", "sub/**/*.lua", "./sub/**/*", dir .. "/**/*.lua", "**/f.lua", "**/[ad]*", "**/deep/*.lua",
      "**/.*", "*/**/*.lua", "**/*.{lua,txt}", "**", "sub/**", "**/sub/**/*.lua", "**/sub/", "sub/../**/*.txt", "sub//**/*.lua",
      "**/\\f.lua", "*.lua", "none/**/*.lua", "$GLOB_FOLDER/**/*.lua" }) do
      local ok, found = with_eager_yields(function() return (expand(pattern)) end)
      assert(ok, found)
      assert.are.same(vim.fn.glob(pattern, false, true), found, pattern)
    end
  end)
end

it("glob follows a symlink loop as Vim does", function()
  local dir = glob_folder({ "a.lua", "sub/d.lua" })
  assert(vim.uv.fs_symlink("..", dir .. "/sub/loop"))
  local wanted = vim.fn.glob("**/*.lua", false, true)
  assert.is_true(#wanted > 40)
  assert.are.same(wanted, (expand("**/*.lua")))
end)

it("glob expands a folder pattern in steps and any other pattern in one call", function()
  local dir = glob_folder(glob_tree)
  vim.env.GLOB_FOLDER = dir
  local function yields(pattern)
    local ok, found, slices = with_eager_yields(function() return expand(pattern) end)
    assert(ok, found)
    return slices > 1
  end
  for _, pattern in ipairs({ "**/*.lua", "sub/**/*.lua", "./sub/**/*", dir .. "/**/*.lua", "**/f.lua", "**/deep/*.lua" }) do
    assert.is_true(yields(pattern), pattern)
  end
  for _, pattern in ipairs({ "*/**/*.lua", "**/*.{lua,txt}", "sub/**", "**/sub/**/*.lua", "**/sub/", "sub/../**/*.txt", "sub//**/*.lua",
    "**/\\f.lua", "$GLOB_FOLDER/**/*.lua", "s**/*.lua", "**/'*'" }) do
    assert.is_false(yields(pattern), pattern)
  end
end)

it("glob works 5 ms between two yields", function()
  glob_folder(glob_tree)
  local hrtime, now = vim.uv.hrtime, 0
  vim.uv.hrtime = function()
    now = now + 1e6
    return now
  end
  local ok, _, slices = pcall(expand, "**/*.lua")
  vim.uv.hrtime = hrtime
  assert.is_true(ok)
  assert.is_true(slices > 1 and slices < 8, "slices: " .. slices)
end)

local ODD_LISTS = {
  { "case under fileignorecase", { "_x.lua", "a.lua", "A.lua", "B.lua", "f.lua", "F.lua", "sub/f.lua" }, { fileignorecase = true }, { "**/*.lua", "**/*", "**/f.lua" } },
  { "invalid UTF-8", { "caf\233.lua", "\195\40.lua", "\200", "\200.lua", "\255.lua", "\195\137", "\195\137.lua", "z.lua" }, {}, { "**/*.lua", "**/*" } },
  { "a long suffix", { "a" .. ("x"):rep(29), "b.lua", "z" }, { suffixes = ("x"):rep(40) }, { "**/*" } },
  { "a suffix with a backslash", { "za,b", "zz.b", "zc", "a\\" }, { suffixes = "a\\,b" }, { "**/*" } },
  { "a ** inside a name", { "sub/x.lua" }, {}, { "s**/*.lua" } },
}
for _, case in ipairs(ODD_LISTS) do
  it("glob returns the list of vim.fn.glob for " .. case[1], function()
    glob_folder(case[2])
    for name, value in pairs(case[3]) do vim.o[name] = value end
    for _, pattern in ipairs(case[4]) do
      local wanted = vim.fn.glob(pattern, false, true)
      assert.is_true(#wanted > 0, pattern)
      assert.are.same(wanted, (expand(pattern)), pattern)
    end
  end)
end

it("glob finds a home folder pattern", function()
  local dir, home = glob_folder(glob_tree), vim.env.HOME
  vim.env.HOME = dir
  local found, wanted = expand("~/sub/**/*.lua"), vim.fn.glob("~/sub/**/*.lua", false, true)
  vim.env.HOME = home
  assert.are.same(wanted, found)
  assert.are.equal(2, #found)
end)

it("glob yields between folders and keeps the order of a long list", function()
  local names = {}
  for i = 1, 700 do names[i] = ("%s%d/%s%d.%s"):format(i % 2 == 0 and "D" or "d", i % 7, i % 3 == 0 and "F" or "f", i, i % 5 == 0 and "bak" or "lua") end
  glob_folder(names)
  for _, is_folded in ipairs({ false, true }) do
    vim.o.fileignorecase, vim.o.suffixes = is_folded, ".bak"
    local ok, found, slices = with_eager_yields(function() return expand("**/*.*") end)
    assert(ok, found)
    assert.are.equal(700, #found)
    assert.are.same(vim.fn.glob("**/*.*", false, true), found)
    assert.is_true(slices > 14, "slices: " .. slices)
  end
end)

it("glob takes the direct call for folders nested below the limit of Vim", function()
  glob_folder({ "f.x" })
  for i = 1, 106 do
    write(("d/"):rep(i) .. "f.x", "x")
    if i > 98 then
      for _, pattern in ipairs({ "**/f.x", "**/*.x" }) do assert.are.same(vim.fn.glob(pattern, false, true), (expand(pattern)), pattern) end
    end
  end
end)

it("glob stops after 30 s when symlinked folders multiply the paths", function()
  local dir = glob_folder({ "a/x/y/f.js", "b/x/y/f.js", "c/x/y/f.js" })
  for _, from in ipairs({ "a", "b", "c" }) do
    for _, to in ipairs({ "a", "b", "c" }) do
      if from ~= to then assert(vim.uv.fs_symlink("../../../" .. to, ("%s/%s/x/y/%s"):format(dir, from, to))) end
    end
  end
  local glob, direct_calls = vim.fn.glob, 0
  vim.fn.glob = function(pattern, ...)
    if pattern == "**/*.js" then
      direct_calls = direct_calls + 1
      return {}
    end
    return glob(pattern, ...)
  end
  local hrtime, now = vim.uv.hrtime, 0
  vim.uv.hrtime = function()
    now = now + 5e7
    return now
  end
  local ok, problem = pcall(expand, "**/*.js")
  vim.uv.hrtime, vim.fn.glob = hrtime, glob
  assert.is_false(ok)
  assert.truthy(tostring(problem):find("glob: timed out after 30 s", 1, true), problem)
  assert.are.equal(0, direct_calls)
end)

it("glob expands an absolute pattern when its working directory is gone from the start", function()
  local dir, gone = glob_folder(glob_tree), vim.fn.tempname()
  local wanted = vim.fn.glob(dir .. "/**/*.lua", false, true)
  vim.fn.mkdir(gone, "p")
  vim.cmd.cd(gone)
  vim.fn.delete(gone, "d")
  local ok, found = with_eager_yields(function() return (expand(dir .. "/**/*.lua")) end)
  vim.cmd.cd(dir)
  assert(ok, found)
  assert.are.same(wanted, found)
end)

it("glob treats a folder that cannot be listed as Vim does", function()
  local dir = glob_folder({ "open/g.lua", "closed/g.lua", "closed/sub/g.lua", "deep/closed/g.lua" })
  local function set_mode(mode) for _, name in ipairs({ "/closed", "/deep/closed" }) do assert(vim.uv.fs_chmod(dir .. name, mode)) end end
  set_mode(201)
  for _, pattern in ipairs({ "**/g.lua", "**/*.lua", "**/closed/g.lua", "closed/**/g.lua", "closed/**/.", "**/sub/g.lua", "**/closed/*.lua", "**/deep/closed/g.lua", "deep/**/closed/g.lua" }) do
    local wanted, found = vim.fn.glob(pattern, false, true), expand(pattern)
    if not vim.deep_equal(wanted, found) then set_mode(448) end
    assert.are.same(wanted, found, pattern)
  end
  set_mode(448)
end)

local function in_named_buffer(line, run)
  vim.cmd("split | noswapfile edit a/alternate.lua")
  local alternate = vim.api.nvim_get_current_buf()
  vim.cmd("noswapfile edit a/named.lua")
  local named = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(named, 0, -1, false, { line })
  assert.are.equal(alternate, vim.fn.bufnr("#"))
  local ok, result = pcall(run)
  vim.cmd("close!")
  for _, buf in ipairs({ alternate, named }) do vim.api.nvim_buf_delete(buf, { force = true }) end
  return ok, result
end

it("glob takes no text from the current buffer", function()
  glob_folder({ "%", "%x/a.lua", "#d/a.lua", "#", "<cWORD>/a.lua", "<cfile>", "a/named.lua", "word/a.lua", "sub/%x/a.lua", "%[ab]/b.md", "%x41b/b.md", "A/b.md" })
  for pattern, count in pairs({ ["**/*.lua"] = 6, ["**/*"] = 22, ["<*"] = 2, ["**/<*"] = 2, ["%x4*"] = 1, ["**/%x4*"] = 1, ["%[%]*"] = 0, ["%*/*.md"] = 2, ["**/b.md"] = 3, ["**/%*"] = 5, ["**/%x/*.lua"] = 2, ["%x/**/*.lua"] = 1, ["#d/**/a.lua"] = 1,
    ["<cWORD>/**/*"] = 1, ["%"] = 1, ["#"] = 1, ["%*"] = 4, ["<cfile>"] = 1, ["<cWORD>/*"] = 1 }) do
    local wanted = vim.fn.glob(pattern:gsub("^[%%#<]", "[%0]"), false, true)
    for _, has_run in ipairs({ true, false }) do
      local ok, found = in_named_buffer("word", function()
        if has_run then return (expand(pattern)) end
        return require("straps.glob").expand(pattern)
      end)
      assert(ok, found)
      assert.are.same(wanted, found, pattern)
      assert.are.equal(count, #found, pattern)
    end
  end
end)

it("glob takes a leading %, # or < as a plain name with 'wildignorecase' and with an unset variable", function()
  glob_folder({ "<x", "<cfile>", "<d/a.lua", "%d/a.lua", "%D/b.lua", "%x~", "%X~", "%x", "%X", "<x*", "<X*", "#d/a.lua", "%y", "#y" })
  vim.env.GLOB_UNSET, vim.env.GLOB_X = nil, "x"
  assert.are.same({ "", -1, "" }, { vim.fn.expand("%"), vim.fn.bufnr("#"), vim.api.nvim_get_current_line() })
  vim.o.wildignorecase = true
  for _, has_fic in ipairs({ false, true }) do
    vim.o.fileignorecase = has_fic
    for _, pattern in ipairs({ "<x", "<cfile>", "<d/a.lua", "<d/*.lua", "%d/*.lua", "%d/a.lua", "%y", "#y", "#d/a.lua", "#d/*.lua", "%x~", "%$GLOB_X", "<x\\*" }) do
      local wanted = vim.fn.glob(pattern, false, true)
      assert.is_true(#wanted > 0, pattern)
      local ok, found = in_named_buffer("word", function() return (expand(pattern)) end)
      assert(ok, found)
      assert.are.same(wanted, found, pattern .. " " .. tostring(has_fic))
    end
  end
  assert.are.same(vim.fn.glob("#d/$GLOB_UNSET", false, true), (expand("#d/$GLOB_UNSET")))
end)

it("glob applies 'wildignore' to a name with a leading % or # as Vim does", function()
  glob_folder({ "real/a.lua", "real/sub/b.lua", "%d/a.lua", "#d/a.lua", "<d/a.lua", "<d>/a.lua", "z.lua" })
  assert(vim.uv.fs_symlink("real", "#cur"))
  local counts = {}
  for _, ignored in ipairs({ "*/#cur/*", "#cur/*", "./*", "?/*", "%d/*", "*/%d/*", "<d/*", "%d/", "#d/", "./<d>/" }) do
    vim.o.wildignore = ignored
    for _, pattern in ipairs({ "**/*.lua", "#cur/*.lua", "#cur/", "#cur/**/*.lua", "%d/*.lua", "%d/**/*.lua", "%d/", "#d/*", "#d/**/*.lua", "<d/*.lua", "<d>/**/*.lua" }) do
      local wanted = vim.fn.glob(pattern, false, true)
      local is_prefixed = (ignored == "./*" or ignored == "?/*") and (pattern == "**/*.lua" or pattern:find("^<d>"))
      local ok, found = in_named_buffer("word", function() return (expand(pattern)) end)
      assert(ok, found)
      if is_prefixed then wanted = vim.tbl_filter(function(path) return not vim.startswith(path, "<d>") end, wanted) end
      assert.are.same(wanted, found, ignored .. " " .. pattern)
      counts[pattern] = math.max(counts[pattern] or 0, #wanted)
    end
  end
  for pattern, count in pairs(counts) do assert.is_true(count > 0, pattern) end
end)

it("glob changes no ./ inside a path or from a variable", function()
  glob_folder({ "<a>/x./y", "<a>/x./<b>", "<a>b", "c" })
  vim.env.GLOB_S, vim.env.GLOB_UNSET = "b ./c", nil
  for pattern, wanted in pairs({ ["<a>/*/y"] = { "<a>/x./y" }, ["<a>/*/<b>"] = { "<a>/x./<b>" }, ["<a>$GLOB_S$GLOB_UNSET"] = { "<a>b", "./c" } }) do
    assert.are.same(wanted, vim.fn.glob(pattern, false, true), pattern)
    assert.are.same(wanted, (expand(pattern)), pattern)
  end
end)

it("glob runs no command from the text under the cursor", function()
  local dir = glob_folder({ "<cWORD>/a.lua" })
  for _, pattern in ipairs({ "**/*.lua", "<cWORD>", "<cWORD>/**/*.lua", "<cWORD>/*" }) do
    for _, run_ctx in ipairs({ true, false }) do
      local ok, out = in_named_buffer("`touch${IFS}marker`", function()
        if run_ctx then return (drive(function(ctx) return registry.call("tool.glob", { pattern = pattern }, ctx) end)) end
        return (registry.call("tool.glob", { pattern = pattern }, { bufnr = 0 }))
      end)
      assert(ok, out)
      assert.truthy(out:find("<cWORD>", 1, true) == 1, out)
      assert.is_nil(vim.uv.fs_stat(dir .. "/marker"), pattern)
    end
  end
end)

local function glob_tool(pattern)
  return pcall(registry.call, "tool.glob", { pattern = pattern }, { bufnr = 0 })
end

it("the glob tool refuses a pattern in which a shell could run a command", function()
  local dir = glob_folder({ "x" })
  vim.o.shell = vim.fn.exepath("bash")
  for _, open in ipairs({ "${", "$\\{", "{$,x}{" }) do
    local pattern = open .. "GLOB_RAN:=\\$(touch marker)}" .. open .. "GLOB_RAN@P}"
    vim.env.GLOB_RAN = nil
    pcall(vim.fn.glob, pattern)
    assert.is_truthy(vim.uv.fs_stat(dir .. "/marker"), pattern)
    vim.fn.delete(dir .. "/marker")
    vim.env.GLOB_RAN = nil
    local ok, problem = glob_tool(pattern)
    assert.is_false(ok, pattern)
    assert.truthy(tostring(problem):find("every $ must start $NAME or ${NAME}", 1, true), problem)
    assert.is_nil(vim.uv.fs_stat(dir .. "/marker"), pattern)
  end
  for _, pattern in ipairs({ "$\n{GLOB_RAN:=\\$(touch marker)}$\n{GLOB_RAN@P}", "$GLOB_UNSET\n{touch,marker}", "'\n{touch,marker}\n" }) do
    local ok, problem = glob_tool(pattern)
    assert.is_false(ok, pattern)
    assert.truthy(tostring(problem):find("must not contain a line break", 1, true), problem)
    assert.is_nil(vim.uv.fs_stat(dir .. "/marker"), pattern)
  end
end)

it("the glob tool accepts variables beside braces and a plain $", function()
  local dir = glob_folder({ "a.lua", "b.txt", "c$" })
  vim.env.GLOB_FOLDER, vim.env.GLOB_NAME = dir, "a"
  for pattern, wanted in pairs({ ["${GLOB_FOLDER}/*.lua"] = dir .. "/a.lua", ["$GLOB_FOLDER/{a,b}.*"] = dir .. "/a.lua\n" .. dir .. "/b.txt",
    ["${GLOB_NAME}.{lua,txt}"] = "a.lua", ["c$"] = "c$" }) do
    local ok, out = glob_tool(pattern)
    assert(ok, out)
    assert.are.equal(wanted, out, pattern)
  end
end)

it("glob runs no command from a folder name", function()
  local dir = glob_folder({ "`touch marker`/f.lua" })
  assert.are.same({ "`touch marker`/f.lua" }, (expand("**/*.lua")))
  assert.is_nil(vim.uv.fs_stat(dir .. "/marker"))
end)

local function on_first_yield(action)
  return function(ctx)
    local await, count = ctx.await, 0
    ctx.await = function(start)
      count = count + 1
      if count == 1 then action(ctx) end
      return await(start)
    end
  end
end

it("glob stays in its working directory and leaves the new one alone", function()
  local dir = glob_folder(glob_tree)
  local wanted = vim.fn.glob("**/*.lua", false, true)
  local ok, found = with_eager_yields(function()
    return (expand("**/*.lua", on_first_yield(function() vim.cmd("vsplit | lcd /") end)))
  end)
  local after = vim.uv.cwd()
  vim.cmd.close()
  assert(ok, found)
  assert.are.same(wanted, found)
  assert.are.equal("/", after)
  assert.are.equal(dir, vim.uv.cwd())
end)

it("glob says that its working directory is gone", function()
  local dir = glob_folder(glob_tree)
  local ok, problem = with_eager_yields(function()
    return expand("**/*.lua", on_first_yield(function()
      vim.cmd.cd("/")
      vim.fn.delete(dir, "rf")
    end))
  end)
  assert.is_false(ok)
  assert.truthy(tostring(problem):find("glob: cannot return to the working directory " .. dir .. ": ENOENT", 1, true), problem)
  assert.are.equal("/", vim.uv.cwd())
end)

it("glob follows an option that changes while it yields", function()
  glob_folder(glob_tree)
  for name, value in pairs({ wildignore = "*/sub/*", suffixes = ".tar.gz", fileignorecase = not vim.o.fileignorecase, wildignorecase = true }) do
    local kept = vim.o[name]
    local ok, found = with_eager_yields(function()
      return (expand("**/*.lua", on_first_yield(function() vim.o[name] = value end)))
    end)
    local wanted = vim.fn.glob("**/*.lua", false, true)
    vim.o[name] = kept
    assert(ok, found)
    assert.are.same(wanted, found, name)
  end
end)

it("glob stops when the run is cancelled, also during the sort", function()
  local dir = glob_folder(glob_tree)
  for _, last in ipairs({ 1, 15 }) do
    local yields = 0
    local ok, problem = with_eager_yields(function()
      return expand("**/*.lua", function(ctx)
        local await = ctx.await
        ctx.await = function(start)
          yields = yields + 1
          return await(start)
        end
        ctx.cancelled = function() return yields >= last end
      end)
    end)
    assert.are.same({ false, last }, { ok, yields })
    assert.truthy(tostring(problem):find("glob: the run was cancelled", 1, true), problem)
    assert.are.equal(dir, vim.uv.cwd())
  end
end)

it("glob stops after 30 s", function()
  glob_folder(glob_tree)
  local hrtime, now = vim.uv.hrtime, 0
  vim.uv.hrtime = function()
    now = now + 4e9
    return now
  end
  local ok, problem = pcall(expand, "**/*.lua", on_first_yield(function() vim.cmd("vsplit | lcd /") end))
  vim.uv.hrtime = hrtime
  local after = vim.uv.cwd()
  vim.cmd.close()
  assert.is_false(ok)
  assert.truthy(tostring(problem):find("glob: timed out after 30 s expanding **/*.lua; narrow the pattern", 1, true), problem)
  assert.are.equal("/", after)
end)

it("the glob tool starts no process and reports an invalid pattern alike with and without a run", function()
  glob_folder(glob_tree)
  local system, started = vim.system, 0
  vim.system = function(...)
    started = started + 1
    return system(...)
  end
  local out = drive(function(ctx) return registry.call("tool.glob", { pattern = "**/*.lua" }, ctx) end)
  assert.is_false((pcall(expand, "**/a}")))
  local ok, err = pcall(drive, function(ctx) return registry.call("tool.glob", { pattern = "{a" }, ctx) end)
  local sync_ok, sync_err = pcall(registry.call, "tool.glob", { pattern = "{a" }, { bufnr = 0 })
  vim.system = system
  assert.are.equal(table.concat(vim.fn.glob("**/*.lua", false, true), "\n"), out)
  assert.are.equal(0, started)
  assert.are.same({ false, false }, { ok, sync_ok })
  assert.truthy(tostring(err):find("^glob: invalid pattern .*E220"), err)
  assert.are.equal(tostring(sync_err), tostring(err))
end)

-- ---------------------------------------------------------- env prompt git

it("fn.system_prompt_env starts no process in a git repository", function()
  local repo = vim.fn.tempname()
  vim.fn.mkdir(repo, "p")
  assert(vim.system({ "git", "init", "-q", "-b", "trunk", repo }):wait().code == 0)
  assert(vim.system({ "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false",
    "commit", "-q", "--allow-empty", "-m", "init" }):wait().code == 0)
  local cwd = vim.fn.getcwd()
  vim.cmd.cd(repo)
  local started = {}
  local starters = { { vim, "system" }, { vim.fn, "system" }, { vim.fn, "systemlist" }, { vim.fn, "jobstart" }, { vim.uv, "spawn" },
    { io, "popen" }, { os, "execute" } }
  local originals = {}
  for i, starter in ipairs(starters) do originals[i] = starter[1][starter[2]] end
  local function restore()
    for i, starter in ipairs(starters) do starter[1][starter[2]] = originals[i] end
  end
  finally(function()
    restore()
    vim.cmd.cd(cwd)
  end)
  for i, starter in ipairs(starters) do
    starter[1][starter[2]] = function(...)
      started[#started + 1] = starter[2]
      return originals[i](...)
    end
  end
  local first = registry.call("fn.system_prompt_env")
  local second = registry.call("fn.system_prompt_env")
  restore()
  assert.are.same({}, started)
  assert.are.equal("git (branch trunk)", first:match("vcs: ([^\n]*)"))
  assert.are.equal(first, second)
  assert.is_nil(require("straps.provider").git_status_cache)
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
