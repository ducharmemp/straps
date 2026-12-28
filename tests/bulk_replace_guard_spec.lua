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

it("sets 'magic' only while the substitutions run, also when they raise", function()
  local findings = require("straps.findings")
  local real, during = findings.locations_do, nil
  local function probe(fails)
    findings.locations_do = function(...)
      during = vim.o.magic
      if fails then error("walk failed") end
      return real(...)
    end
    seed({ "FOO" })
    local ok, out = run({ pattern = "FOO", replacement = "BAR" })
    findings.locations_do = real
    return ok, out, vim.o.magic
  end
  vim.o.magic = false
  local ok, out, after = probe(false)
  local during_success = during
  during = nil
  vim.o.magic = false
  local failed_ok, failed_out, failed_after = probe(true)
  local during_failure = during
  vim.o.magic = true
  assert(ok, tostring(out))
  assert.is_true(during_success)
  assert.is_false(after)
  assert.is_false(failed_ok)
  assert(tostring(failed_out):find("walk failed", 1, true), tostring(failed_out))
  assert.is_true(during_failure)
  assert.is_false(failed_after)
end)

it("keeps accepted spellings of \\~ and \\= unevaluated under nomagic", function()
  local ex = "\\=execute('let g:straps_bulk_hit=1')"
  local cases = {
    { "\\~" .. ex, "~" .. ex:sub(2) },
    { "\\~\\~" .. ex, "~~" .. ex:sub(2) },
    { "\\E" .. ex, ex:sub(2) },
    { "\\0" .. ex, "FOO" .. ex:sub(2) },
    { "a\\~b", "a~b" },
  }
  for _, case in ipairs(cases) do
    vim.g.straps_bulk_hit = 0
    replaced({ pattern = "QQQ", replacement = "" }, { "QQQ" }, { "" })
    vim.o.magic = false
    local ok, err = pcall(replaced, { pattern = "FOO", replacement = case[1] }, { "FOO" }, { case[2] })
    vim.o.magic = true
    assert(ok, case[1] .. ": " .. tostring(err))
    assert.equal(0, vim.g.straps_bulk_hit)
  end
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

local function findings_for(files)
  local items = {}
  for i, bytes in ipairs(files) do
    local path = vim.fn.tempname() .. i .. ".txt"
    local f = assert(io.open(path, "wb"))
    f:write(bytes)
    f:close()
    local buf = vim.fn.bufadd(path)
    registry.call("fn.load_file_buf", buf)
    items[i] = { bufnr = buf, filename = path, lnum = 1, text = "FOO" }
  end
  require("straps.findings").set_locations(0, { title = "t", items = items }, false)
  return items
end

local function bytes_of(path)
  local f = assert(io.open(path, "rb"))
  local bytes = f:read("*a")
  f:close()
  return bytes
end

local function buffer_lines(item)
  return vim.api.nvim_buf_get_lines(item.bufnr, 0, -1, false)
end

it("refuses the whole call when one file changed on disk, without a prompt", function()
  local items = findings_for({ "FOO\n", "FOO\n" })
  vim.fn.writefile({ "FOO", "added outside" }, items[2].filename)
  vim.uv.fs_utime(items[2].filename, os.time() + 5, os.time() + 5)
  local ok, err = run({ pattern = "FOO", replacement = "BAR" })
  assert.is_false(ok)
  assert.truthy(err:find("nothing changed", 1, true), err)
  assert.truthy(err:find(items[2].filename .. ": changed on disk", 1, true), err)
  assert.is_nil(err:find(items[1].filename, 1, true), err)
  assert.equals("FOO\n", bytes_of(items[1].filename))
  assert.equals("FOO\nadded outside\n", bytes_of(items[2].filename))
end)

it("refuses the whole call when another session wrote a file since this session read it", function()
  local items = findings_for({ "FOO\n", "FOO\n" })
  local reader, writer = vim.api.nvim_create_buf(false, true), vim.api.nvim_create_buf(false, true)
  registry.call("tool.read_file", { path = items[1].filename }, { bufnr = reader })
  registry.call("tool.edit_file", { path = items[1].filename, old_string = "FOO", new_string = "FOO by writer" }, { bufnr = writer })
  require("straps.findings").set_locations(reader, { title = "t", items = items }, false)
  local ok, err = pcall(registry.call, "tool.bulk_replace", { pattern = "FOO", replacement = "BAR" }, { bufnr = reader })
  assert.is_false(ok)
  assert.truthy(err:find("modified by another agent (session " .. writer, 1, true), err)
  assert.equals("FOO by writer\n", bytes_of(items[1].filename))
  assert.equals("FOO\n", bytes_of(items[2].filename))
end)

it("refuses the whole call when the replacement does not fit one file's encoding", function()
  local items = findings_for({ "FOO\n", "FOO caf\233\n" })
  local ok, err = run({ pattern = "FOO", replacement = "→" })
  assert.is_false(ok)
  assert.truthy(err:find(items[2].filename .. ": encoded in latin1, which cannot represent \"→\"", 1, true), err)
  assert.equals("FOO\n", bytes_of(items[1].filename))
  assert.equals("FOO caf\233\n", bytes_of(items[2].filename))
end)

it("restores every file when the substituted text does not fit an encoding", function()
  local items = findings_for({ "FOO\n", "\255 caf\233\n" })
  local ok, err = run({ pattern = "FOO\\|\255", replacement = "x", dry_run = true })
  assert.is_false(ok, "a pattern with | is refused")
  ok, err = run({ pattern = "[FOÿ]\\+", replacement = "\\U&" })
  assert.is_false(ok)
  assert.truthy(err:find("cannot represent \"Ÿ\"", 1, true), err)
  assert.same({ "FOO" }, buffer_lines(items[1]))
  assert.same({ "ÿ café" }, buffer_lines(items[2]))
  assert.equals("\255 caf\233\n", bytes_of(items[2].filename))
end)

it("a failed save restores that file and the later ones and names the files already saved", function()
  local items = findings_for({ "FOO\n", "FOO\n", "FOO\n" })
  vim.bo[items[2].bufnr].readonly = true
  local ok, err = run({ pattern = "FOO", replacement = "BAR" })
  assert.is_false(ok)
  assert.truthy(err:find("could not save " .. items[2].filename .. ": E45", 1, true), err)
  assert.truthy(err:find("already saved with the replacement:\n" .. items[1].filename, 1, true), err)
  assert.equals("BAR\n", bytes_of(items[1].filename))
  for i = 2, 3 do
    assert.same({ "FOO" }, buffer_lines(items[i]))
    assert.is_false(vim.bo[items[i].bufnr].modified)
    assert.equals("FOO\n", bytes_of(items[i].filename))
  end
end)

it("a file that changes on disk during the substitution is not overwritten and does not prompt", function()
  local items = findings_for({ "FOO\n" })
  local findings = require("straps.findings")
  local real = findings.locations_do
  findings.locations_do = function(...)
    local ok, err = real(...)
    vim.fn.writefile({ "FOO", "added outside" }, items[1].filename)
    vim.uv.fs_utime(items[1].filename, os.time() + 5, os.time() + 5)
    return ok, err
  end
  local ok, err = run({ pattern = "FOO", replacement = "BAR" })
  findings.locations_do = real
  assert.is_false(ok)
  assert.truthy(err:find("changed on disk", 1, true), err)
  assert.same({ "FOO" }, buffer_lines(items[1]))
  assert.equals("FOO\nadded outside\n", bytes_of(items[1].filename))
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
