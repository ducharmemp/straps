local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

vim.cmd("filetype on")
vim.cmd("runtime plugin/editorconfig.lua")
vim.cmd("runtime plugin/gzip.vim")

local straps = require("straps").setup({})
straps.config.session_dir = vim.fn.tempname()
local registry = require("straps.registry")
require("straps.editor").register()

local unpack = unpack or table.unpack
local function pack(...) return { n = select("#", ...), ... } end

local work = assert(vim.uv.fs_realpath(vim.fn.tempname():match("^(.*)/") or "/tmp"))
work = work .. "/quiet_load_" .. tostring(vim.uv.hrtime())
vim.fn.mkdir(work, "p")
vim.fn.chdir(work)

local serial = 0
local function write(name, text)
  serial = serial + 1
  local path = work .. "/" .. serial .. "/" .. name
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = assert(io.open(path, "w")); f:write(text); f:close()
  return path
end

local function touch_later(path, text)
  local f = assert(io.open(path, "w")); f:write(text); f:close()
  local t = os.time() + 5
  vim.uv.fs_utime(path, t, t)
end

local counts = {}
local events = { "BufReadPre", "BufReadPost", "BufNewFile", "BufEnter", "BufWinEnter", "BufWritePost", "BufFilePost", "FileType" }
local fake = vim.api.nvim_create_augroup("quiet_load_fake_plugin", {})
vim.api.nvim_create_autocmd(events, {
  group = fake,
  callback = function(ev)
    local name = vim.api.nvim_buf_get_name(ev.buf)
    counts[name] = counts[name] or {}
    counts[name][ev.event] = (counts[name][ev.event] or 0) + 1
  end,
})
local function count(path, event) return (counts[path] or {})[event] or 0 end
local function read_family(path)
  return count(path, "BufReadPre") + count(path, "BufReadPost") + count(path, "BufNewFile")
    + count(path, "BufEnter") + count(path, "BufWinEnter")
end

local function drive(thunk, bufnr)
  local out, raised, finished, co
  local ctx = {
    bufnr = bufnr or 0,
    await = function(start)
      local resolved = false
      start(function(...)
        if resolved then return end
        resolved = true
        local a = pack(...)
        vim.schedule(function()
          if coroutine.status(co) == "suspended" then coroutine.resume(co, unpack(a, 1, a.n)) end
        end)
      end)
      return coroutine.yield()
    end,
  }
  co = coroutine.create(function()
    local ok, r = pcall(thunk, ctx)
    if ok then out = r else raised = tostring(r) end
    finished = true
  end)
  assert(coroutine.resume(co))
  vim.wait(5000, function() return finished end, 10)
  assert(finished, "drive: thunk did not finish")
  return out, raised
end

local function tool(name, input, bufnr)
  return drive(function(ctx) return registry.call("tool." .. name, input, ctx) end, bufnr)
end

local cleanups = {}
local function cleanup(fn) cleanups[#cleanups + 1] = fn end
after_each(function()
  for i = #cleanups, 1, -1 do pcall(cleanups[i]) end
  cleanups = {}
end)

local function with_config(key, value)
  local saved = straps.config[key]
  straps.config[key] = value
  cleanup(function() straps.config[key] = saved end)
end

local function show(buf)
  local win = vim.api.nvim_get_current_win()
  local prev = vim.api.nvim_win_get_buf(win)
  vim.api.nvim_win_set_buf(win, buf)
  cleanup(function() if vim.api.nvim_buf_is_valid(prev) then vim.api.nvim_win_set_buf(win, prev) end end)
end

it("read_file loads an unloaded file without BufRead-family events and with FileType", function()
  local path = write("plain.lua", "local x = 1\n")
  local out, err = tool("read_file", { path = path })
  assert(out and not err, err)
  local buf = vim.fn.bufnr(path)
  assert.equals(0, read_family(path))
  assert.equals(1, count(path, "FileType"))
  assert.equals("lua", vim.bo[buf].filetype)
  assert.is_true(vim.b[buf].straps_quiet_load)
end)

it("applies a modeline after editorconfig, as a plain read does", function()
  local path = write("m.txt", "hello\n# vim: set sw=7 :\n")
  local f = assert(io.open(vim.fn.fnamemodify(path, ":h") .. "/.editorconfig", "w"))
  f:write("root = true\n[*]\nindent_style = space\nindent_size = 3\n"); f:close()
  tool("read_file", { path = path })
  assert.equals(7, vim.bo[vim.fn.bufnr(path)].shiftwidth)
end)

it("applies a modeline after editorconfig on the first display, as a plain read does", function()
  local path = write("shown_m.txt", "hello\n# vim: set sw=7 :\n")
  local f = assert(io.open(vim.fn.fnamemodify(path, ":h") .. "/.editorconfig", "w"))
  f:write("root = true\n[*]\nindent_style = space\nindent_size = 3\n"); f:close()
  with_config("quiet_load_groups", false)
  tool("read_file", { path = path })
  local buf = vim.fn.bufnr(path)
  assert.is_true(vim.b[buf].straps_quiet_load)
  assert.is_false(vim.bo[buf].expandtab)
  show(buf)
  assert.is_nil(vim.b[buf].straps_quiet_load)
  assert.is_true(vim.bo[buf].expandtab)
  assert.equals(7, vim.bo[buf].shiftwidth)
end)

it("runs editorconfig through the default allowlist", function()
  local path = write("e.txt", "hello\n")
  local f = assert(io.open(vim.fn.fnamemodify(path, ":h") .. "/.editorconfig", "w"))
  f:write("root = true\n[*]\nindent_style = space\nindent_size = 3\n"); f:close()
  tool("read_file", { path = path })
  local buf = vim.fn.bufnr(path)
  assert.equals(3, vim.bo[buf].shiftwidth)
  assert.is_true(vim.bo[buf].expandtab)
end)

it("leaves an already loaded buffer alone", function()
  local path = write("loaded.lua", "return 1\n")
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  local before = vim.deepcopy(counts[path] or {})
  tool("read_file", { path = path })
  assert.same(before, counts[path] or {})
  assert.is_nil(vim.b[buf].straps_quiet_load)
end)

it("fires BufReadPost once, on the first display in a window", function()
  local path = write("shown.lua", "return 2\n")
  tool("read_file", { path = path })
  local buf = vim.fn.bufnr(path)
  vim.api.nvim_buf_call(buf, function() end)
  assert.equals(0, count(path, "BufReadPost"))
  vim.api.nvim_buf_call(buf, function() vim.api.nvim_exec_autocmds("BufWinEnter", { buffer = buf }) end)
  assert.equals(0, count(path, "BufReadPost"))
  show(buf)
  assert.equals(1, count(path, "BufReadPost"))
  assert.is_nil(vim.b[buf].straps_quiet_load)
  vim.cmd("enew")
  local scratch = vim.api.nvim_get_current_buf()
  cleanup(function() pcall(vim.api.nvim_buf_delete, scratch, { force = true }) end)
  show(buf)
  assert.equals(1, count(path, "BufReadPost"))
end)

it("counts a float as a display", function()
  local path = write("float.lua", "return 3\n")
  tool("read_file", { path = path })
  local buf = vim.fn.bufnr(path)
  local win = vim.api.nvim_open_win(buf, false, { relative = "editor", row = 1, col = 1, width = 10, height = 2 })
  cleanup(function() pcall(vim.api.nvim_win_close, win, true) end)
  assert.equals(1, count(path, "BufReadPost"))
  assert.is_nil(vim.b[buf].straps_quiet_load)
end)

it("a real read clears b:straps_quiet_load, so the display does not fire BufReadPost again", function()
  local path = write("reread.lua", "return 4\n")
  tool("read_file", { path = path })
  local buf = vim.fn.bufnr(path)
  vim.api.nvim_buf_call(buf, function() vim.cmd("edit!") end)
  assert.is_nil(vim.b[buf].straps_quiet_load)
  show(buf)
  assert.equals(1, count(path, "BufReadPost"))
end)

it("runs listed augroups at load, inside the loaded buffer, and skips unlisted ones", function()
  local path = write("groups.txt", "x\n")
  local listed = vim.api.nvim_create_augroup("quiet_load_listed", {})
  local unlisted = vim.api.nvim_create_augroup("quiet_load_unlisted", {})
  cleanup(function() vim.api.nvim_del_augroup_by_id(listed); vim.api.nvim_del_augroup_by_id(unlisted) end)
  local unlisted_ran = false
  vim.api.nvim_create_autocmd("BufReadPost", { group = listed, pattern = path, callback = function() vim.bo.shiftwidth = 11 end })
  vim.api.nvim_create_autocmd("BufReadPost", { group = unlisted, pattern = path, callback = function() unlisted_ran = true end })
  with_config("quiet_load_groups", { "quiet_load_listed" })
  local current = vim.api.nvim_get_current_buf()
  local current_sw = vim.bo[current].shiftwidth
  tool("read_file", { path = path })
  assert.equals(11, vim.bo[vim.fn.bufnr(path)].shiftwidth)
  assert.equals(current_sw, vim.bo[current].shiftwidth)
  assert.is_false(unlisted_ran)
end)

it("always runs the StrapsFindingsMarks group, even when the allowlist is false", function()
  local path = write("findings.txt", "x\n")
  local ran = 0
  local id = vim.api.nvim_create_autocmd("BufReadPost", { group = "StrapsFindingsMarks", pattern = path, callback = function() ran = ran + 1 end })
  cleanup(function() pcall(vim.api.nvim_del_autocmd, id) end)
  with_config("quiet_load_groups", false)
  tool("read_file", { path = path })
  assert.equals(1, ran)
end)

it("runs StrapsFindingsMarks once when the allowlist also lists it", function()
  local path = write("findings_listed.txt", "x\n")
  local ran = 0
  local id = vim.api.nvim_create_autocmd("BufReadPost", { group = "StrapsFindingsMarks", pattern = path, callback = function() ran = ran + 1 end })
  cleanup(function() pcall(vim.api.nvim_del_autocmd, id) end)
  with_config("quiet_load_groups", { "StrapsFindingsMarks" })
  tool("read_file", { path = path })
  assert.equals(1, ran)
end)

it("set_findings loads its files quietly and places their marks with no allowlisted groups", function()
  local path = write("found.txt", "one\ntwo\n")
  with_config("quiet_load_groups", false)
  local session = require("straps.state").new_session()
  vim.cmd("split")
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, session)
  cleanup(function() pcall(vim.api.nvim_win_close, win, true); pcall(vim.api.nvim_buf_delete, session, { force = true }) end)
  local _, err = tool("set_findings", { items = { { path = path, line = 2, text = "here" } }, open = false }, session)
  assert.is_nil(err)
  local buf = vim.fn.bufnr(path)
  assert.equals(0, read_family(path))
  assert.is_true(vim.b[buf].straps_quiet_load)
  local placed = {}
  for _, d in ipairs(vim.diagnostic.get(buf)) do
    if vim.diagnostic.get_namespace(d.namespace).name == "straps.findings." .. session then placed[#placed + 1] = d end
  end
  assert.equals(1, #placed)
  assert.equals(1, placed[1].lnum)
  local tracking = vim.api.nvim_get_namespaces()["straps_findings_tracking"]
  assert.equals(1, #vim.api.nvim_buf_get_extmarks(buf, tracking, 0, -1, {}))
end)

it("bulk_replace loads its files quietly", function()
  local path = write("bulk.txt", "FOO\n")
  vim.fn.setqflist({}, "r", { items = { { filename = path, lnum = 1, col = 1, text = "FOO" } } })
  cleanup(function() vim.fn.setqflist({}, "r") end)
  local _, err = tool("bulk_replace", { pattern = "FOO", replacement = "BAR" })
  assert.is_nil(err)
  assert.same({ "BAR" }, vim.fn.readfile(path))
  assert.equals(0, read_family(path))
  assert.is_true(vim.b[vim.fn.bufnr(path)].straps_quiet_load)
end)

it("patch_file loads its file quietly", function()
  local path = write("patched.lua", "return 24\n")
  local _, err = tool("patch_file", { path = path, hunks = { { start_line = 1, end_line = 1, new_text = "return 25" } } })
  assert.is_nil(err)
  assert.same({ "return 25" }, vim.fn.readfile(path))
  assert.equals(0, read_family(path))
  assert.is_true(vim.b[vim.fn.bufnr(path)].straps_quiet_load)
end)

it("reloads a quiet buffer quietly when the file changes on disk, and the write still errors", function()
  local path = write("changed.lua", "return 5\n")
  tool("read_file", { path = path })
  touch_later(path, "return 6\n")
  local _, err = tool("edit_file", { path = path, old_string = "6", new_string = "7" })
  assert(err and err:find("changed on disk", 1, true), err)
  assert.equals("return 6", vim.api.nvim_buf_get_lines(vim.fn.bufnr(path), 0, 1, false)[1])
  assert.equals(0, read_family(path))
end)

it("keeps a conflict across the first display, and a later write clears it", function()
  local path = write("conflict.lua", "return 8\n")
  tool("read_file", { path = path })
  local buf = vim.fn.bufnr(path)
  vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "return 9" })
  touch_later(path, "return 10\n")
  local _, err = tool("edit_file", { path = path, old_string = "9", new_string = "11" })
  assert(err and err:find("changed on disk", 1, true), err)
  assert.is_true(vim.b[buf].straps_conflict)
  show(buf)
  assert.is_true(vim.b[buf].straps_conflict)
  vim.api.nvim_buf_call(buf, function() vim.cmd("silent write!") end)
  assert.is_nil(vim.b[buf].straps_conflict)
end)

it("keeps write_file's end-of-line options across the first display", function()
  local path = write("eol.txt", "old\n")
  local f = assert(io.open(vim.fn.fnamemodify(path, ":h") .. "/.editorconfig", "w"))
  f:write("root = true\n[*]\ninsert_final_newline = true\n"); f:close()
  local _, err = tool("write_file", { path = path, content = "no newline" })
  assert.is_nil(err)
  local buf = vim.fn.bufnr(path)
  show(buf)
  assert.is_false(vim.bo[buf].fixendofline)
  assert.is_false(vim.bo[buf].endofline)
  assert.is_nil(vim.b[buf].straps_tool_nofixeol)
  vim.api.nvim_buf_call(buf, function() vim.cmd("silent write") end)
  local f2 = assert(io.open(path, "rb")); local bytes = f2:read("*a"); f2:close()
  assert.equals("no newline", bytes)
end)

it("keeps editorconfig's trailing-whitespace trim after the first display of a written file", function()
  local path = write("trim.txt", "old\n")
  local f = assert(io.open(vim.fn.fnamemodify(path, ":h") .. "/.editorconfig", "w"))
  f:write("root = true\n[*]\ninsert_final_newline = true\ntrim_trailing_whitespace = true\n"); f:close()
  with_config("quiet_load_groups", {})
  local _, err = tool("write_file", { path = path, content = "x  \ny" })
  assert.is_nil(err)
  local buf = vim.fn.bufnr(path)
  show(buf)
  vim.api.nvim_buf_call(buf, function() vim.cmd("silent write") end)
  local f2 = assert(io.open(path, "rb")); local bytes = f2:read("*a"); f2:close()
  assert.equals("x\ny", bytes)
end)

it("a quiet reload after an outside write drops write_file's end-of-line mark", function()
  local path = write("reloaded_eol.txt", "old\n")
  local f = assert(io.open(vim.fn.fnamemodify(path, ":h") .. "/.editorconfig", "w"))
  f:write("root = true\n[*]\ninsert_final_newline = true\n"); f:close()
  local _, err = tool("write_file", { path = path, content = "new" })
  assert.is_nil(err)
  local buf = vim.fn.bufnr(path)
  assert.is_true(vim.b[buf].straps_tool_nofixeol)
  local t = os.time() + 5
  vim.uv.fs_utime(path, t, t)
  assert.equals("clean", registry.call("fn.reconcile_buf", buf))
  assert.is_true(vim.b[buf].straps_tool_nofixeol)
  touch_later(path, "external")
  vim.uv.fs_utime(path, t + 5, t + 5)
  assert.equals("reloaded", registry.call("fn.reconcile_buf", buf))
  assert.is_nil(vim.b[buf].straps_tool_nofixeol)
  assert.is_true(vim.b[buf].straps_quiet_load)
end)

it("a sticky-conflict reload drops write_file's end-of-line mark", function()
  local path = write("sticky_eol.txt", "old\n")
  local _, err = tool("write_file", { path = path, content = "new" })
  assert.is_nil(err)
  local buf = vim.fn.bufnr(path)
  assert.is_true(vim.b[buf].straps_tool_nofixeol)
  touch_later(path, "ext\n")
  local status = registry.call("fn.reconcile_buf", buf, { no_reload = true })
  assert.is_nil(status)
  assert.is_true(vim.b[buf].straps_conflict)
  assert.equals("reloaded", registry.call("fn.reconcile_buf", buf))
  assert.is_nil(vim.b[buf].straps_tool_nofixeol)
end)

it("setup replaces the default quiet_load_groups with the user's list", function()
  local saved = vim.deepcopy(straps.config)
  cleanup(function() straps.config = saved end)
  require("straps").setup({ quiet_load_groups = {} })
  assert.same({}, straps.config.quiet_load_groups)
end)

it("leaves editorconfig's insert_final_newline = false in effect after the first display", function()
  local path = write("keepeol.txt", "abc\n")
  local f = assert(io.open(vim.fn.fnamemodify(path, ":h") .. "/.editorconfig", "w"))
  f:write("root = true\n[*]\ninsert_final_newline = false\n"); f:close()
  with_config("quiet_load_groups", {})
  tool("read_file", { path = path })
  local buf = vim.fn.bufnr(path)
  assert.is_true(vim.bo[buf].fixendofline)
  show(buf)
  assert.is_false(vim.bo[buf].fixendofline)
  vim.api.nvim_buf_call(buf, function()
    vim.cmd("silent write")
  end)
  local f2 = assert(io.open(path, "rb")); local bytes = f2:read("*a"); f2:close()
  assert.equals("abc", bytes)
end)

it("restores eventignore after a load, and after a load that raises", function()
  local saved_ei = vim.o.eventignore
  vim.o.eventignore = "CursorHold"
  cleanup(function() vim.o.eventignore = saved_ei end)
  local path = write("ok.lua", "return 12\n")
  tool("read_file", { path = path })
  assert.equals("CursorHold", vim.o.eventignore)
  local bad = write("bad.lua", "x\n")
  local buf = vim.fn.bufadd(bad)
  local real = vim.fn.bufload
  vim.fn.bufload = function(b) real(b); error("boom") end
  local ok = pcall(registry.call, "fn.load_file_buf", buf)
  vim.fn.bufload = real
  assert.is_false(ok)
  assert.equals("CursorHold", vim.o.eventignore)
  assert.is_true(vim.b[buf].straps_quiet_load)
end)

it("loads a file that a BufReadCmd autocmd produces with every event", function()
  local path = write("made.special", "on disk\n")
  local id = vim.api.nvim_create_autocmd("BufReadCmd", { pattern = "*.special", callback = function(ev)
    vim.api.nvim_buf_set_lines(ev.buf, 0, -1, false, { "produced" })
  end })
  cleanup(function() pcall(vim.api.nvim_del_autocmd, id) end)
  local buf = vim.fn.bufadd(path)
  registry.call("fn.load_file_buf", buf)
  assert.equals("produced", vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1])
  assert.is_nil(vim.b[buf].straps_quiet_load)
end)

it("loads with every event while a one-shot read hook for every file is pending, then quietly", function()
  local first = write("first_setup.lua", "return 30\n")
  local second = write("second_setup.lua", "return 31\n")
  local setups = 0
  vim.api.nvim_create_autocmd("BufReadPre", { pattern = "*", once = true, callback = function() setups = setups + 1 end })
  tool("read_file", { path = first })
  assert.equals(1, setups)
  assert.is_nil(vim.b[vim.fn.bufnr(first)].straps_quiet_load)
  tool("read_file", { path = second })
  assert.equals(1, setups)
  assert.is_true(vim.b[vim.fn.bufnr(second)].straps_quiet_load)
end)

it("an allowlisted group that raises does not stop later groups or findings", function()
  local path = write("raising.txt", "x\n")
  local bad = vim.api.nvim_create_augroup("quiet_load_raising", {})
  local good = vim.api.nvim_create_augroup("quiet_load_after", {})
  cleanup(function() vim.api.nvim_del_augroup_by_id(bad); vim.api.nvim_del_augroup_by_id(good) end)
  local after, findings = 0, 0
  vim.api.nvim_create_autocmd("BufReadPost", { group = bad, pattern = path, callback = function() error("raised") end })
  vim.api.nvim_create_autocmd("BufReadPost", { group = good, pattern = path, callback = function() after = after + 1 end })
  local id = vim.api.nvim_create_autocmd("BufReadPost", { group = "StrapsFindingsMarks", pattern = path, callback = function() findings = findings + 1 end })
  cleanup(function() pcall(vim.api.nvim_del_autocmd, id) end)
  with_config("quiet_load_groups", { "quiet_load_raising", "quiet_load_after" })
  local warned = {}
  local notify = vim.notify
  vim.notify = function(msg, level) warned[#warned + 1] = { msg = msg, level = level } end
  cleanup(function() vim.notify = notify end)
  local out, err = tool("read_file", { path = path })
  vim.notify = notify
  assert(out and not err, err)
  assert.equals(1, after)
  assert.equals(1, findings)
  assert.equals(1, #warned)
  assert.equals(vim.log.levels.WARN, warned[1].level)
  assert(warned[1].msg:find("quiet_load_raising", 1, true) and warned[1].msg:find("raised", 1, true), warned[1].msg)
end)

it("a display whose BufReadPost deletes the buffer does not raise", function()
  local path = write("deleted.txt", "old\n")
  local f = assert(io.open(vim.fn.fnamemodify(path, ":h") .. "/.editorconfig", "w"))
  f:write("root = true\n[*]\ninsert_final_newline = true\n"); f:close()
  local _, err = tool("write_file", { path = path, content = "new" })
  assert.is_nil(err)
  local buf = vim.fn.bufnr(path)
  assert.is_true(vim.b[buf].straps_tool_nofixeol)
  local id = vim.api.nvim_create_autocmd("BufReadPost", { pattern = path, callback = function(ev)
    vim.api.nvim_buf_delete(ev.buf, { force = true })
  end })
  cleanup(function() pcall(vim.api.nvim_del_autocmd, id) end)
  local win = vim.api.nvim_get_current_win()
  local prev = vim.api.nvim_win_get_buf(win)
  cleanup(function() if vim.api.nvim_buf_is_valid(prev) then vim.api.nvim_win_set_buf(win, prev) end end)
  assert.is_true(pcall(vim.api.nvim_win_set_buf, win, buf))
  assert.is_false(vim.api.nvim_buf_is_valid(buf))
end)

it("keeps the user's own eventignore in effect during the load", function()
  local saved_ei = vim.o.eventignore
  vim.o.eventignore = "CursorHold"
  cleanup(function() vim.o.eventignore = saved_ei end)
  local seen
  local real = vim.fn.bufload
  vim.fn.bufload = function(b) seen = vim.o.eventignore; return real(b) end
  cleanup(function() vim.fn.bufload = real end)
  tool("read_file", { path = write("user_ei.lua", "return 1\n") })
  vim.fn.bufload = real
  assert(seen and seen:find("CursorHold", 1, true) and seen:find("BufReadPost", 1, true), tostring(seen))
end)

it("matches a BufReadPre pattern with a slash against the full name", function()
  local path = write("sub/slashy.zz", "x\n")
  local id = vim.api.nvim_create_autocmd("BufReadPre", { pattern = "*/sub/*.zz", callback = function() end })
  cleanup(function() pcall(vim.api.nvim_del_autocmd, id) end)
  tool("read_file", { path = path })
  assert.is_nil(vim.b[vim.fn.bufnr(path)].straps_quiet_load)
end)

it("matches a BufReadPre pattern without a slash against the file name", function()
  local path = write("exact.name", "x\n")
  local id = vim.api.nvim_create_autocmd("BufReadPre", { pattern = "exact.name", callback = function() end })
  cleanup(function() pcall(vim.api.nvim_del_autocmd, id) end)
  tool("read_file", { path = path })
  assert.is_nil(vim.b[vim.fn.bufnr(path)].straps_quiet_load)
end)

it("drops write_file's end-of-line mark when the buffer is unloaded and loaded again", function()
  local path = write("stale_eol.txt", "old\n")
  local f = assert(io.open(vim.fn.fnamemodify(path, ":h") .. "/.editorconfig", "w"))
  f:write("root = true\n[*]\ninsert_final_newline = true\n"); f:close()
  local _, err = tool("write_file", { path = path, content = "new" })
  assert.is_nil(err)
  local buf = vim.fn.bufnr(path)
  vim.cmd("bunload " .. buf)
  assert.is_true(vim.b[buf].straps_tool_nofixeol)
  touch_later(path, "external\n")
  tool("read_file", { path = path })
  show(buf)
  assert.is_true(vim.bo[buf].fixendofline)
end)

it("skips a listed group that does not exist, without a warning", function()
  local path = write("missing_group.txt", "x\n")
  with_config("quiet_load_groups", { "quiet_load_not_installed" })
  local warned = 0
  local notify = vim.notify
  vim.notify = function() warned = warned + 1 end
  cleanup(function() vim.notify = notify end)
  local out, err = tool("read_file", { path = path })
  vim.notify = notify
  assert(out and not err, err)
  assert.equals(0, warned)
  assert.is_true(vim.b[vim.fn.bufnr(path)].straps_quiet_load)
end)

it("edit_file loads an unloaded file quietly", function()
  local path = write("edited_cold.lua", "return 26\n")
  local _, err = tool("edit_file", { path = path, old_string = "26", new_string = "27" })
  assert.is_nil(err)
  assert.same({ "return 27" }, vim.fn.readfile(path))
  assert.equals(0, read_family(path))
end)

it("fires OptionSet for eventignore once per load and once per reconcile", function()
  local path = write("opt.lua", "return 13\n")
  local seen = 0
  local id = vim.api.nvim_create_autocmd("OptionSet", { pattern = "eventignore", callback = function() seen = seen + 1 end })
  cleanup(function() pcall(vim.api.nvim_del_autocmd, id) end)
  local buf = vim.fn.bufadd(path)
  registry.call("fn.load_file_buf", buf)
  assert.equals(1, seen)
  registry.call("fn.reconcile_buf", buf)
  assert.equals(2, seen)
end)

it("write_file on a new path fires FileType once and no BufNewFile", function()
  local path = work .. "/new/" .. tostring(vim.uv.hrtime()) .. ".lua"
  local _, err = tool("write_file", { path = path, content = "return 14\n" })
  assert.is_nil(err)
  assert.equals(0, count(path, "BufNewFile"))
  assert.equals(1, count(path, "FileType"))
end)

it("edit_file on a quiet buffer still fires BufWritePost", function()
  local path = write("written.lua", "return 15\n")
  tool("read_file", { path = path })
  local _, err = tool("edit_file", { path = path, old_string = "15", new_string = "16" })
  assert.is_nil(err)
  assert.equals(1, count(path, "BufWritePost"))
  assert.equals(0, count(path, "BufReadPost"))
end)

it("loads every file with every event when quiet_tool_loads is false", function()
  with_config("quiet_tool_loads", false)
  local path = write("loud.lua", "return 17\n")
  tool("read_file", { path = path })
  assert.equals(1, count(path, "BufReadPost"))
  assert.is_nil(vim.b[vim.fn.bufnr(path)].straps_quiet_load)
end)

it("loads a gzip file with every event, so read_file returns the decompressed text", function()
  local path = write("z.txt", "compressed text\n")
  vim.fn.system({ "gzip", path })
  assert.equals(0, vim.v.shell_error)
  path = path .. ".gz"
  local out, err = tool("read_file", { path = path })
  assert.is_nil(err)
  assert(out:find("compressed text", 1, true), out)
  assert(count(path, "BufReadPost") > 0)
  assert.is_nil(vim.b[vim.fn.bufnr(path)].straps_quiet_load)
end)

it("the editor tools' load_buf loads quietly", function()
  local path = write("diag.lua", "return 18\n")
  local _, err = tool("diagnostics", { path = path })
  assert.is_nil(err)
  assert.equals(0, read_family(path))
  assert.is_true(vim.b[vim.fn.bufnr(path)].straps_quiet_load)
end)

it("load_buf fires no FileType on an already loaded buffer with a filetype", function()
  local path = write("typed.lua", "return 19\n")
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  local before = count(path, "FileType")
  tool("diagnostics", { path = path })
  assert.equals(before, count(path, "FileType"))
end)

it("LSP column mapping loads quietly", function()
  local path = write("cols.lua", "local é, value = 1\n")
  local loc = require("straps.editor").symbol_location({
    location = { uri = vim.uri_from_fname(path), range = { start = { line = 0, character = 9 } } },
  }, "utf-16")
  assert(loc and loc:find(":1:11", 1, true), tostring(loc))
  assert.equals(0, read_family(path))
  assert.is_true(vim.b[vim.fn.bufnr(path)].straps_quiet_load)
end)

it("show_diff loads quietly", function()
  local path = write("diffed.lua", "return 20\n")
  cleanup(function()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if vim.w[w].straps_view == "diff" then pcall(vim.api.nvim_win_close, w, true) end
    end
  end)
  local _, err = tool("show_diff", { path = path, content = "return 21\n" })
  assert.is_nil(err)
  assert.equals(0, read_family(path))
  assert.is_true(vim.b[vim.fn.bufnr(path)].straps_quiet_load)
end)

it("the pipeline's buffer input loads quietly", function()
  local path = write("piped.lua", "return 22\n")
  local data = require("straps.pipeline").read_buffer(path, 100000)
  assert(data and data:find("return 22", 1, true), tostring(data))
  assert.equals(0, read_family(path))
  assert.is_true(vim.b[vim.fn.bufnr(path)].straps_quiet_load)
end)

it("leaves filetype detection off for a user who turned it off", function()
  vim.cmd("filetype off")
  cleanup(function() vim.cmd("filetype on") end)
  local path = write("off.lua", "return 23\n")
  tool("read_file", { path = path })
  assert(vim.api.nvim_exec2("filetype", { output = true }).output:find("detection:OFF", 1, true))
  local plain = write("noextension", "plain words\n")
  tool("diagnostics", { path = plain })
  assert(vim.api.nvim_exec2("filetype", { output = true }).output:find("detection:OFF", 1, true))
end)
