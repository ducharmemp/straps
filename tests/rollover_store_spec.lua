local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local api, uv = vim.api, vim.uv
local state = require("straps.state")
local tools = require("straps.session_tools")
local manifests = require("straps.session_tool_store")
local store = require("straps.rollover_store")
local function valid() return true end
local function disk(path) return table.concat(vim.fn.readfile(path, "b"), "\n") end
local dir, buf, path, snap, state_dir, state_home
local lines = {"%%[straps:system]%%", "new"}
before_each(function()
  dir, state_dir, state_home = vim.fn.tempname(), vim.fn.tempname(), vim.env.XDG_STATE_HOME
  vim.env.XDG_STATE_HOME = state_dir
  require("straps").config.session_dir = dir
  buf = state.new_session()
  path = api.nvim_buf_get_name(buf)
  snap = assert(store.capture(buf))
end)
after_each(function()
  if api.nvim_buf_is_valid(buf) then api.nvim_buf_delete(buf, {force = true}) end
  vim.env.XDG_STATE_HOME = state_home
  vim.fn.delete(dir, "rf")
  vim.fn.delete(state_dir, "rf")
end)
it("switches the same buffer, preserves draft, freezes original, and writes successor on append", function()
  state.open_draft(buf)
  api.nvim_buf_set_lines(buf, -2, -1, true, {"unsent"})
  snap = assert(store.capture(buf))
  local next_path = assert(store.commit(buf, snap, lines, valid))
  assert.are.equal(next_path, api.nvim_buf_get_name(buf))
  assert.are.same(lines, state.transcript_lines(buf))
  assert.are.equal("unsent", state.draft_text(buf))
  state.append(buf, "assistant", nil, "later")
  assert.truthy(disk(next_path):find("later", 1, true))
  assert.are.equal(snap.disk, disk(path))
  local old = state.open_session_file(path)
  assert.are_not.equal(old, buf)
  assert.are.same(snap.lines, state.transcript_lines(old))
  api.nvim_buf_delete(old, {force = true})
  api.nvim_buf_delete(buf, {force = true})
  buf = state.open_session_file(next_path)
  assert.are.equal("unsent", state.draft_text(buf))
  assert.truthy(table.concat(state.transcript_lines(buf), "\n"):find("later", 1, true))
end)
it("keeps carriage returns in the successor and its file", function()
  local text = {"%%[straps:user]%%", "first\r", "a\rb", "\r", "last"}
  local next_path = assert(store.commit(buf, snap, text, valid))
  assert.are.same(text, state.transcript_lines(buf))
  assert.are.equal(table.concat(text, "\n") .. "\n", disk(next_path))
  assert.are.equal("unix", vim.bo[buf].fileformat)
end)
for _, format in ipairs({"dos", "mac"}) do
  it("keeps carriage returns when 'fileformats' is " .. format, function()
    local formats = vim.go.fileformats
    vim.go.fileformats = format
    local text = {"%%[straps:user]%%", "first\r", "last"}
    local next_path, err = store.commit(buf, snap, text, valid)
    vim.go.fileformats = formats
    assert(next_path, err)
    assert.are.same(text, state.transcript_lines(buf))
    assert.are.equal("unix", vim.bo[buf].fileformat)
    assert(store.capture(buf))
  end)
end
for _, formats in ipairs({"dos,unix", "dos", "mac", ""}) do
  it("creates a session that can roll over when 'fileformats' is '" .. formats .. "'", function()
    local saved, format = vim.go.fileformats, vim.go.fileformat
    vim.go.fileformats = formats
    if formats == "" then vim.go.fileformat = "dos" end
    local created = state.new_session()
    local after = vim.go.fileformats
    vim.go.fileformats, vim.go.fileformat = saved, format
    local captured, err = store.capture(created)
    local ends, text = vim.bo[created].fileformat, disk(api.nvim_buf_get_name(created))
    api.nvim_buf_delete(created, {force = true})
    assert(captured, err)
    assert.are.equal(formats, after)
    assert.are.equal("unix", ends)
    assert.is_nil(text:find("\r", 1, true))
  end)
end
it("refuses a draft edited after the snapshot", function()
  state.open_draft(buf)
  snap = assert(store.capture(buf))
  api.nvim_buf_set_lines(buf, -2, -1, true, {"edited"})
  local next_path, err = store.commit(buf, snap, lines, valid)
  assert.is_nil(next_path)
  assert.matches("rollover source changed", err)
end)
it("refuses a draft that another program wrote to the file and keeps it when the session is saved later", function()
  state.open_draft(buf)
  state.persist(buf)
  snap = assert(store.capture(buf))
  local file = assert(io.open(path, "ab"))
  file:write("EXTERNAL DRAFT\n")
  file:close()
  local reset = state.reset_draft
  state.reset_draft = function() error("injected reload failure") end
  local next_path, err = store.commit(buf, snap, lines, valid)
  state.reset_draft = reset
  assert.is_nil(next_path)
  assert.matches("rollover source changed", err)
  state.append(buf, "assistant", nil, "later")
  assert.matches("EXTERNAL DRAFT", disk(path), 1, true)
  assert.is_string(vim.b[buf].straps_save_error)
end)
it("rolls over when the file was replaced by a copy with the same text", function()
  local copy = path .. ".copy"
  assert(uv.fs_copyfile(path, copy))
  assert(uv.fs_rename(copy, path))
  local current = assert(store.capture(buf))
  assert.are_not.equal(snap.ino, current.ino)
  assert(store.commit(buf, snap, lines, valid))
end)
it("leaves a session unmodified when it was saved after the snapshot and the switch fails", function()
  vim.bo[buf].modified = true
  snap = assert(store.capture(buf))
  api.nvim_buf_call(buf, function() vim.cmd("silent write") end)
  local reset, first = state.reset_draft, true
  state.reset_draft = function(b)
    if first then first = false; error("injected reload failure") end
    return reset(b)
  end
  local next_path = store.commit(buf, snap, lines, valid)
  state.reset_draft = reset
  assert.is_nil(next_path)
  assert.is_false(vim.bo[buf].modified)
end)
it("refuses a session whose file has a byte order mark after 'nobomb'", function()
  vim.bo[buf].bomb = true
  state.append(buf, "assistant", nil, "marked")
  vim.bo[buf].bomb = false
  local captured, err = store.capture(buf)
  assert.is_nil(captured)
  assert.matches("unsupported transcript encoding", err)
  state.append(buf, "assistant", nil, "unmarked")
  assert(store.capture(buf))
end)
for _, change in ipairs({{"unix", "dos"}, {"dos", "unix"}, {"mac", "unix"}, {"dos", "mac"}}) do
  local function resaved()
    vim.bo[buf].fileformat = change[1]
    state.append(buf, "assistant", nil, "a\rb")
    snap = assert(store.capture(buf))
    vim.bo[buf].fileformat = change[2]
    api.nvim_buf_call(buf, function() vim.cmd("silent write") end)
    assert.are_not.equal(snap.disk, disk(path))
    return disk(path)
  end
  local name = "a session saved again as " .. change[2] .. " after a snapshot as " .. change[1]
  it("rolls over " .. name, function()
    local saved = resaved()
    local next_path = assert(store.commit(buf, snap, lines, valid))
    assert.are.equal(saved, disk(path))
    assert.are.equal(table.concat(lines, "\n") .. "\n", disk(next_path):sub(1, #table.concat(lines, "\n") + 1))
  end)
  it("restores " .. name .. " when the switch fails", function()
    local saved = resaved()
    local reset, first = state.reset_draft, true
    state.reset_draft = function(b)
      if first then first = false; error("injected reload failure") end
      return reset(b)
    end
    local next_path, err = store.commit(buf, snap, lines, valid)
    state.reset_draft = reset
    assert.is_nil(next_path)
    assert.is_nil(err:find("buffer rollback failed", 1, true))
    assert.are.equal(change[2], vim.bo[buf].fileformat)
    assert.are.same(snap.full, api.nvim_buf_get_lines(buf, 0, -1, true))
    assert.are.equal(saved, disk(path))
  end)
  it("refuses other text in " .. name, function()
    resaved()
    state.append(buf, "assistant", nil, "other text")
    local next_path, err = store.commit(buf, snap, lines, valid)
    assert.is_nil(next_path)
    assert.matches("rollover source changed", err)
  end)
end
for format, line_end in pairs({dos = "\r\n", mac = "\r"}) do
  local function saved_session()
    state.append(buf, "assistant", nil, "a\rb\nend\r")
    state.open_draft(buf)
    api.nvim_buf_set_lines(buf, -2, -1, true, {"unsent"})
    vim.bo[buf].fileformat = format
    state.persist(buf)
    local text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, true), "\n") .. "\n"
    assert.are.equal(format == "mac" and text:gsub("[\r\n]", {["\r"] = "\n", ["\n"] = "\r"}) or text:gsub("\n", line_end), (disk(path)))
    return assert(store.capture(buf))
  end
  it("rolls a session saved with " .. format .. " line endings over to unix line endings", function()
    snap = saved_session()
    local next_path = assert(store.commit(buf, snap, lines, valid))
    assert.are.equal("unix", vim.bo[buf].fileformat)
    assert.are.equal(table.concat(lines, "\n") .. "\n%%[straps:draft]%%\nunsent\n", disk(next_path))
    assert.are.equal(snap.disk, disk(path))
    assert(store.capture(buf))
  end)
  it("rolls over when 'fileformat' changes from " .. format .. " after the file was saved", function()
    snap = saved_session()
    vim.bo[buf].fileformat = "unix"
    local current = assert(store.capture(buf))
    assert.is_true(current.modified)
    current.modified = snap.modified
    assert.are.same(snap, current)
    local next_path = assert(store.commit(buf, snap, lines, valid))
    assert.are.equal("unix", vim.bo[buf].fileformat)
    assert.are.equal(snap.disk, disk(path))
    assert.are.equal(table.concat(lines, "\n") .. "\n%%[straps:draft]%%\nunsent\n", disk(next_path))
  end)
  it("restores a session saved with " .. format .. " line endings when the switch fails after 'fileformat' changed", function()
    snap = saved_session()
    vim.bo[buf].fileformat = "unix"
    local reset, first = state.reset_draft, true
    state.reset_draft = function(b)
      if first then first = false; error("injected reload failure") end
      return reset(b)
    end
    local next_path, err = store.commit(buf, snap, lines, valid)
    state.reset_draft = reset
    assert.is_nil(next_path)
    assert.is_nil(err:find("buffer rollback failed", 1, true))
    assert.are.equal(format, vim.bo[buf].fileformat)
    assert.is_false(vim.bo[buf].modified)
    assert.are.same(snap.full, api.nvim_buf_get_lines(buf, 0, -1, true))
    assert.are.equal(snap.disk, disk(path))
  end)
  it("restores a session saved with " .. format .. " line endings when the switch fails", function()
    snap = saved_session()
    local reset, first = state.reset_draft, true
    state.reset_draft = function(b)
      if first then first = false; error("injected reload failure") end
      return reset(b)
    end
    local next_path, err = store.commit(buf, snap, lines, valid)
    state.reset_draft = reset
    assert.is_nil(next_path)
    assert.matches("injected reload failure", err)
    assert.is_nil(err:find("buffer rollback failed", 1, true))
    assert.are.equal(format, vim.bo[buf].fileformat)
    assert.are.same(snap.full, api.nvim_buf_get_lines(buf, 0, -1, true))
    assert.are.equal(snap.disk, disk(path))
    assert.are.same({path}, vim.fn.glob(dir .. "/*", false, true))
    assert(store.capture(buf))
  end)
  it("opens a session saved with " .. format .. " line endings", function()
    local expected = saved_session().full
    api.nvim_buf_delete(buf, {force = true})
    local formats = vim.go.fileformats
    vim.go.fileformats = format == "dos" and "unix" or "mac"
    buf = state.open_session_file(path)
    vim.go.fileformats = formats
    assert.are.equal(format, vim.bo[buf].fileformat)
    assert.are.same(expected, api.nvim_buf_get_lines(buf, 0, -1, true))
  end)
end
it("does not overwrite a successor that another process changed after the switch", function()
  local next_path = assert(store.commit(buf, snap, lines, valid))
  vim.fn.writefile({"external"}, next_path)
  local notify = vim.notify
  vim.notify = function() end
  state.append(buf, "assistant", nil, "later")
  vim.notify = notify
  assert.are.equal("external\n", disk(next_path))
  assert.truthy(vim.b[buf].straps_save_error)
end)
it("preserves pin and trusted tools with independent revisions", function()
  local id = state.codex_session_id(buf)
  assert(state.set_session_pin(buf, "openai", "test-model", {id = "test-model"}))
  local spec = {kind = "tool", name = "tool.hello", source = "return function() return 1 end"}
  tools.update(buf, {spec})
  snap = assert(store.capture(buf))
  local next_path = assert(store.commit(buf, snap, lines, valid))
  assert.are_not.equal(id, state.codex_session_id(buf))
  local provider, model, _, entry = state.session_pin(next_path)
  assert.are.same({"openai", "test-model", {id = "test-model"}}, {provider, model, entry})
  assert.are.equal(next_path, vim.b[buf].straps_pin_saved.path)
  assert.is_true(manifests.read(next_path).trusted)
  tools.update(buf, {})
  assert.are.same({}, manifests.read(next_path).tools)
  assert.are.same({spec}, manifests.read(path).tools)
end)
it("refuses changed live and saved predecessors", function()
  api.nvim_buf_set_lines(buf, -1, -1, true, {"edit"})
  assert.is_nil(store.commit(buf, snap, lines, valid))
  vim.fn.writefile({"external"}, path)
  assert.is_nil(store.capture(buf))
  assert.are.equal("external\n", disk(path))
end)
it("rolls back published files when cancellation arrives before switching", function()
  local count = 0
  local next_path, err = store.commit(buf, snap, lines, function() count = count + 1; return count == 1 end)
  assert.is_nil(next_path); assert.matches("cancelled", err)
  assert.are.same({path}, vim.fn.glob(dir .. "/*", false, true))
  assert.are.equal(path, api.nvim_buf_get_name(buf))
end)
it("does not overwrite a file created during publication", function()
  local link, collision = uv.fs_link, nil
  uv.fs_link = function(from, to)
    if to:match("%.straps$") then vim.fn.writefile({"racer"}, to); collision = to end
    return link(from, to)
  end
  local next_path, err = store.commit(buf, snap, lines, valid)
  uv.fs_link = link
  assert.is_nil(next_path); assert.matches("EEXIST", err)
  assert.are.equal("racer\n", disk(collision))
  assert.is_nil(uv.fs_lstat(collision .. ".meta"))
end)
it("restores live path and bytes when post-switch verification fails", function()
  local reset = state.reset_draft
  local first = true
  state.reset_draft = function(b)
    if first then first = false; error("injected reload failure") end
    return reset(b)
  end
  local next_path, err = store.commit(buf, snap, lines, valid)
  state.reset_draft = reset
  assert.is_nil(next_path); assert.matches("injected reload failure", err)
  assert.are.equal(path, api.nvim_buf_get_name(buf))
  assert.are.same(snap.full, api.nvim_buf_get_lines(buf, 0, -1, true))
  assert.are.same({path}, vim.fn.glob(dir .. "/*", false, true))
end)
it("ignores transcript modelines when reloading and restores the global scan limit", function()
  local limit = vim.o.modelines
  vim.o.modelines = 5
  vim.bo[buf].modeline = true
  vim.bo[buf].tabstop = 4
  local next_path, err = store.commit(buf, snap, {"vim: set ts=7:"}, valid)
  local after = vim.o.modelines
  vim.o.modelines = limit
  assert(next_path, err)
  assert.are.equal(4, vim.bo[buf].tabstop)
  assert.are.equal(5, after)
end)
it("does not restore a stale draft over a predecessor changed during rollback reload", function()
  state.open_draft(buf)
  api.nvim_buf_set_lines(buf, -2, -1, true, {"unsent"})
  snap = assert(store.capture(buf))
  local call = api.nvim_buf_call
  local switches = 0
  api.nvim_buf_call = function(b, fn)
    switches = switches + 1
    if switches == 2 then vim.fn.writefile({"external"}, path) end
    local result = call(b, fn)
    if switches == 1 then error("injected reload failure") end
    return result
  end
  local _, err = store.commit(buf, snap, lines, valid)
  api.nvim_buf_call = call
  assert.matches("predecessor changed during rollback", err)
  assert.are.same({"external"}, api.nvim_buf_get_lines(buf, 0, -1, true))
  assert.are.equal("external\n", disk(path))
end)
