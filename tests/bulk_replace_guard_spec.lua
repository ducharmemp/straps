-- tests/bulk_replace_guard_spec.lua — bulk_replace never evaluates or reinterprets agent-supplied text,
-- refuses a findings list with a wiped entry buffer, and changes nothing when a findings-list file is closed,
-- the list's files or texts change, or the run stops while files load.
-- Run from the repo root: busted tests/bulk_replace_guard_spec.lua

local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

require("straps").config.session_dir = vim.fn.tempname()
local registry = require("straps.registry")
require("straps.tools").register()

local function seed(lines)
  local path = vim.fn.tempname() .. ".txt"
  vim.fn.writefile(lines, path)
  vim.fn.setqflist({}, "r", { items = { { filename = path, lnum = 1, col = 1, text = lines[1] } } })
  return path
end

local function lines_of(path)
  return vim.fn.readfile(path)
end

local function run(input)
  return pcall(registry.call, "tool.bulk_replace", input, { bufnr = 0 })
end

local function refused(input, lines, needle)
  for _, dry in ipairs({ false, true }) do
    _G.HIT = nil
    local path = seed(lines or { "FOO" })
    local call = vim.deepcopy(input)
    call.dry_run = dry
    local ok, err = run(call)
    assert(not ok, ("accepted %s (dry_run=%s): %s"):format(vim.inspect(input), tostring(dry), tostring(err)))
    if needle then assert(tostring(err):find(needle, 1, true), tostring(err)) end
    assert.is_nil(_G.HIT)
    assert.same(lines or { "FOO" }, lines_of(path))
  end
end

local function replaced(input, lines, expected)
  _G.HIT = nil
  local path = seed(lines)
  local ok, out = run(input)
  assert(ok, tostring(out))
  assert.is_nil(_G.HIT)
  assert.same(expected, lines_of(path))
  return out
end

it("refuses a replacement that starts with \\=", function()
  refused({ pattern = "FOO", replacement = "\\=luaeval('rawset(_G,[[HIT]],1) and 1')" }, nil, "must not start with")
end)

it("refuses a leading ~ on a fresh state and after an empty replacement", function()
  refused({ pattern = "FOO", replacement = "~\\=luaeval('rawset(_G,[[HIT]],1) and 1')" }, nil, "must not start with")
  replaced({ pattern = "QQQ", replacement = "" }, { "QQQ" }, { "" })
  refused({ pattern = "FOO", replacement = "~\\=luaeval('rawset(_G,[[HIT]],1) and 1')" }, nil, "must not start with")
end)

it("refuses a carriage return in the replacement or the pattern", function()
  refused({ pattern = "FOO", replacement = "a\rb" }, nil, "carriage return")
  refused({ pattern = "F\rOO", replacement = "a" }, nil, "carriage return")
end)

it("refuses a replacement that ends in an odd run of backslashes", function()
  refused({ pattern = "FOO", replacement = "X\\" }, nil, "unescaped backslash")
  refused({ pattern = "FOO", replacement = "X\\\\\\" }, nil, "unescaped backslash")
end)

it("refuses a NUL byte in the replacement or the pattern", function()
  refused({ pattern = "FOO", replacement = "a\0b" }, nil, "NUL")
  refused({ pattern = "F\0OO", replacement = "b" }, nil, "NUL")
end)

it("refuses a replacement that contains every delimiter", function()
  refused({ pattern = "FOO", replacement = "#@!%,;:^$*+=?/-" }, nil, "delimiter")
end)

it("keeps \\~ literal under nomagic", function()
  vim.o.magic = false
  local ok, err = pcall(replaced, { pattern = "FOO", replacement = "\\~\\=luaeval('rawset(_G,[[HIT]],1) and 1')" }, { "FOO" },
    { "~=luaeval('rawset(_G,[[HIT]],1) and 1')" })
  vim.o.magic = true
  assert(ok, tostring(err))
end)

it("treats the round-8 trailing-backslash input as literal text", function()
  replaced({ pattern = "FOO\\", replacement = "X\\#\\=luaeval('rawset(_G,[[HIT]],1) and 1')" }, { "FOO\\" },
    { "X#=luaeval('rawset(_G,[[HIT]],1) and 1')" })
end)

it("accepts escaped backslashes and a mid-string \\=", function()
  replaced({ pattern = "FOO", replacement = "\\\\=x" }, { "FOO" }, { "\\=x" })
  replaced({ pattern = "FOO", replacement = "x\\=y" }, { "FOO" }, { "x=y" })
end)

it("matches an unclosed [ literally, with and without dry_run", function()
  local path = seed({ "x[ x@]abc" })
  local ok, out = run({ pattern = "x[", replacement = "]abc", dry_run = true })
  assert(ok, tostring(out))
  assert(out:find("dry_run", 1, true), out)
  assert.same({ "x[ x@]abc" }, lines_of(path))
  replaced({ pattern = "x[", replacement = "]abc" }, { "x[ x@]abc" }, { "]abc x@]abc" })
end)

it("accepts a pattern containing # and @", function()
  replaced({ pattern = "a#b@c", replacement = "Z" }, { "1 a#b@c 2" }, { "1 Z 2" })
end)

it("restores the search register and direction after success and after an error", function()
  vim.fn.setreg("/", "prior")
  vim.v.searchforward = 0
  replaced({ pattern = "FOO", replacement = "BAR" }, { "FOO" }, { "BAR" })
  assert.are.equal("prior", vim.fn.getreg("/"))
  assert.are.equal(0, vim.v.searchforward)
  seed({ "FOO" })
  local ok = run({ pattern = "\\(", replacement = "BAR" })
  assert.is_false(ok)
  assert.are.equal("prior", vim.fn.getreg("/"))
  assert.are.equal(0, vim.v.searchforward)
end)

it("reports a failure when the findings walk raises, and restores the search register", function()
  local findings = require("straps.findings")
  local real = findings.locations_do
  vim.fn.setreg("/", "prior")
  local path = seed({ "FOO" })
  findings.locations_do = function() error("walk failed", 0) end
  local ok, err = run({ pattern = "FOO", replacement = "BAR" })
  findings.locations_do = real
  assert.is_false(ok)
  assert(tostring(err):find("substitution failed: walk failed", 1, true), tostring(err))
  assert.are.equal("prior", vim.fn.getreg("/"))
  assert.same({ "FOO" }, lines_of(path))
end)

it("N after the tool keeps a prior ? search direction", function()
  local buf = vim.api.nvim_create_buf(true, true)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "mark", "x", "mark", "x", "mark" })
  vim.api.nvim_win_set_cursor(0, { 5, 0 })
  vim.cmd("silent! normal! ?mark\r")
  assert.are.equal(3, vim.fn.line("."))
  replaced({ pattern = "FOO", replacement = "BAR" }, { "FOO" }, { "BAR" })
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  vim.cmd("silent! normal! N")
  assert.are.equal(5, vim.fn.line("."))
end)

it("names the command that ran in the success message", function()
  local out = replaced({ pattern = "FOO", replacement = "B#R" }, { "FOO" }, { "B#R" })
  assert(out:find("`smagic@@B#R@ge`", 1, true), out)
  assert(out:find("`FOO`", 1, true), out)
end)

it("leaves search highlighting off when it was off before", function()
  vim.o.hlsearch = true
  vim.fn.setreg("/", "prior")
  vim.cmd("nohlsearch")
  assert.are.equal(0, vim.v.hlsearch)
  replaced({ pattern = "FOO", replacement = "BAR" }, { "FOO" }, { "BAR" })
  assert.are.equal(0, vim.v.hlsearch)
  vim.o.hlsearch = false
end)

local unpack = unpack or table.unpack
local function pack(...) return { n = select("#", ...), ... } end
local findings = require("straps.findings")

local function drive(thunk, ctx_extra)
  local out, raised, finished, co
  local ctx = {
    await = function(start)
      local resolved = false
      start(function(...)
        if resolved then return end
        resolved = true
        local a = pack(...)
        vim.schedule(function()
          if coroutine.status(co) == "suspended" then
            local ok, e = coroutine.resume(co, unpack(a, 1, a.n))
            if not ok then finished, raised = true, e end
          end
        end)
      end)
      return coroutine.yield()
    end,
  }
  for k, v in pairs(ctx_extra or {}) do ctx[k] = v end
  co = coroutine.create(function()
    local ok, r = pcall(thunk, ctx)
    if ok then out = r else raised = tostring(r) end
    finished = true
  end)
  local ok, err = coroutine.resume(co)
  if not ok then error(err) end
  vim.wait(8000, function() return finished end, 10)
  assert(finished, "drive: thunk did not finish")
  return out, raised
end

local function session_with(count)
  local s = vim.api.nvim_create_buf(false, true)
  vim.b[s].straps_session = true
  finally(function() pcall(vim.api.nvim_buf_delete, s, { force = true }) end)
  local items, paths = {}, {}
  for i = 1, count do
    local path = vim.fn.tempname() .. ".txt"
    vim.fn.writefile({ "FOO" }, path)
    paths[i] = path
    items[i] = { filename = path, lnum = 1, col = 1, text = "FOO" }
  end
  findings.set_locations(s, { title = "t", items = items })
  return s, paths
end

local function yield_every_step()
  local saved = findings.slice_ms
  findings.slice_ms = 0
  finally(function() findings.slice_ms = saved end)
end

local function on_read(path, fn)
  local group = vim.api.nvim_create_augroup("bulk_replace_on_read", {})
  local quiet_groups = require("straps").config.quiet_load_groups
  require("straps").config.quiet_load_groups = { "bulk_replace_on_read" }
  finally(function() require("straps").config.quiet_load_groups = quiet_groups; pcall(vim.api.nvim_del_augroup_by_id, group) end)
  vim.api.nvim_create_autocmd("BufReadPost", { group = group, pattern = path, once = true, callback = fn })
end

local function untouched(paths)
  for _, p in ipairs(paths) do assert.same({ "FOO" }, lines_of(p)) end
end

it("refuses a findings list whose buffer was wiped before the call", function()
  local s, paths = session_with(2)
  vim.api.nvim_buf_delete(vim.fn.bufnr(paths[2]), { force = true })
  local ok, err = pcall(registry.call, "tool.bulk_replace", { pattern = "FOO", replacement = "BAR" }, { bufnr = s })
  assert.is_false(ok)
  assert.are.equal("bulk_replace: " .. paths[2] .. " is no longer open; run grep again to refresh the findings list", err)
  local dry_ok, dry_err = pcall(registry.call, "tool.bulk_replace", { pattern = "FOO", replacement = "BAR", dry_run = true }, { bufnr = s })
  assert.is_false(dry_ok)
  assert.are.equal(err, dry_err)
  untouched(paths)
end)

it("stops before any change when cancelled while files load", function()
  yield_every_step()
  local s, paths = session_with(2)
  local cancelled = false
  on_read(paths[1], function() cancelled = true end)
  local _, err = drive(function(ctx)
    return registry.call("tool.bulk_replace", { pattern = "FOO", replacement = "BAR" }, ctx)
  end, { bufnr = s, cancelled = function() return cancelled end })
  assert.are.equal("bulk_replace: cancelled before any change", err)
  assert.is_false(vim.api.nvim_buf_is_loaded(vim.fn.bufnr(paths[2])), "loaded a file after the cancel")
  untouched(paths)
end)

it("refuses when the findings list is replaced while files load", function()
  yield_every_step()
  local s, paths = session_with(2)
  on_read(paths[1], function()
    vim.schedule(function() findings.set_locations(s, { title = "other", items = { { filename = paths[1], lnum = 1, text = "x" } } }) end)
  end)
  local _, err = drive(function(ctx)
    return registry.call("tool.bulk_replace", { pattern = "FOO", replacement = "BAR" }, ctx)
  end, { bufnr = s })
  assert.are.equal("bulk_replace: the findings list changed while files loaded; nothing changed; call bulk_replace again to act on the current list", err)
  untouched(paths)
end)

for _, change in ipairs({ "text", "file" }) do
  it("refuses when the findings list keeps its length and changes only its " .. change .. " while files load", function()
    yield_every_step()
    local s, paths = session_with(2)
    local extra = vim.fn.tempname() .. ".txt"
    vim.fn.writefile({ "FOO" }, extra)
    on_read(paths[1], function()
      vim.schedule(function()
        local second = change == "text" and { filename = paths[2], lnum = 1, col = 1, text = "other" }
          or { filename = extra, lnum = 1, col = 1, text = "FOO" }
        findings.set_locations(s, { title = "t", items = { { filename = paths[1], lnum = 1, col = 1, text = "FOO" }, second } })
      end)
    end)
    local _, err = drive(function(ctx)
      return registry.call("tool.bulk_replace", { pattern = "FOO", replacement = "BAR" }, ctx)
    end, { bufnr = s })
    assert.are.equal("bulk_replace: the findings list changed while files loaded; nothing changed; call bulk_replace again to act on the current list", err)
    untouched(paths)
    assert.same({ "FOO" }, lines_of(extra))
  end)
end

it("refuses when a file is closed while files load", function()
  yield_every_step()
  local s, paths = session_with(2)
  on_read(paths[1], function(ev)
    vim.schedule(function() vim.api.nvim_buf_delete(ev.buf, { force = true }) end)
  end)
  local _, err = drive(function(ctx)
    return registry.call("tool.bulk_replace", { pattern = "FOO", replacement = "BAR" }, ctx)
  end, { bufnr = s })
  assert.are.equal("bulk_replace: " .. paths[1] .. " was closed while files loaded; nothing changed; call bulk_replace again", err)
  untouched(paths)
end)

it("stops before any change when cancelled while the last file loads", function()
  local s, paths = session_with(2)
  local cancelled = false
  on_read(paths[2], function() cancelled = true end)
  local _, err = drive(function(ctx)
    return registry.call("tool.bulk_replace", { pattern = "FOO", replacement = "BAR" }, ctx)
  end, { bufnr = s, cancelled = function() return cancelled end })
  assert.are.equal("bulk_replace: cancelled before any change", err)
  untouched(paths)
  for _, p in ipairs(paths) do assert.same({ "FOO" }, vim.api.nvim_buf_get_lines(vim.fn.bufnr(p), 0, -1, false)) end
end)

it("names a file whose buffer is wiped before its own load as closed", function()
  yield_every_step()
  local s, paths = session_with(2)
  on_read(paths[1], function()
    vim.schedule(function() vim.cmd("bwipeout! " .. vim.fn.bufnr(paths[2])) end)
  end)
  local _, err = drive(function(ctx)
    return registry.call("tool.bulk_replace", { pattern = "FOO", replacement = "BAR" }, ctx)
  end, { bufnr = s })
  assert.are.equal("bulk_replace: " .. paths[2] .. " was closed while files loaded; nothing changed; call bulk_replace again", err)
  untouched(paths)
end)
