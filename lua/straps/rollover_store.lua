local api, uv = vim.api, vim.uv
local state = require("straps.state")
local tools = require("straps.session_tools")
local store = require("straps.session_tool_store")
local M = {}

local function result(ok, value)
  if ok then return value end
  return nil, tostring(value)
end

local function stat(path)
  local st, err, code = uv.fs_lstat(path)
  if code ~= "ENOENT" then assert(st, err) end
  return st
end

local function read(path)
  local st = stat(path)
  if not st then return end
  assert(st.type == "file", "not a regular file: " .. path)
  local fd = assert(uv.fs_open(path, "r", 0))
  local bytes, err = uv.fs_read(fd, st.size + 1, 0)
  assert(uv.fs_close(fd))
  assert(bytes and #bytes == st.size, err or "incomplete read")
  return bytes
end

local function bytes(lines)
  return table.concat(lines, "\n") .. "\n"
end

local function route(buf, meta)
  local provider = require("straps.provider")
  local pin = vim.b[buf].straps_provider or meta.provider
  local model, entry = meta.model, meta.model_entry
  if pin and provider.is_provider(pin) then
    model = vim.b[buf][provider.provider_slot(pin).buf_model_var] or (meta.provider == pin and meta.model or nil)
    if meta.provider ~= pin or meta.model ~= model then entry = provider.model_entry(pin, model, require("straps").config) end
  end
  return {provider = pin, model = model, model_entry = entry, title = meta.title}
end

local function capture(buf)
  assert(api.nvim_buf_is_loaded(buf) and vim.b[buf].straps_session and vim.bo[buf].buftype == "", "requires a saved session")
  local bo = vim.bo[buf]
  assert(not bo.bomb and not state.saved_byte_order_mark(buf) and bo.endofline and (bo.fileencoding == "" or bo.fileencoding == "utf-8"), "unsupported transcript encoding")
  local path = api.nvim_buf_get_name(buf)
  assert(path:match("%.straps$") and uv.fs_realpath(path) == path, "requires a canonical .straps file")
  local full = api.nvim_buf_get_lines(buf, 0, -1, true)
  local lines = state.transcript_lines(buf)
  local disk = read(path)
  assert(disk and state.transcript_bytes(state.saved_transcript_text(buf, disk)) == bytes(lines), "predecessor differs from saved transcript")
  local manifest = read(path .. ".tools.json")
  local revision = manifest and vim.fn.sha256(manifest)
  tools.rollover(buf, path, revision)
  local raw = read(path .. ".meta")
  assert(not raw or raw:match("^%s*{"), "invalid session metadata")
  local st = assert(stat(path))
  return {buf = buf, path = path, tick = api.nvim_buf_get_changedtick(buf), lines = lines, full = full,
    dev = st.dev, ino = st.ino, ctime = st.ctime, modified = bo.modified, fileformat = state.saved_fileformat(buf), route = route(buf, raw and vim.json.decode(raw) or {}),
    disk = disk, meta = raw, manifest = manifest, revision = revision,
    pin = vim.b[buf].straps_pin_saved, codex = vim.b[buf].straps_codex_session_id}
end

function M.capture(buf)
  return result(pcall(capture, buf))
end

function M.with_resaved_file(snap, current)
  if current.disk ~= snap.disk and state.unix_text(current.disk, current.fileformat) ~= bytes(current.full) then return snap end
  return vim.tbl_extend("force", snap, {disk = current.disk, fileformat = current.fileformat, dev = current.dev, ino = current.ino,
    ctime = current.ctime, tick = current.tick, modified = snap.modified and current.modified})
end

local function publish(path, data, artifacts)
  local fd, tmp = uv.fs_mkstemp(path .. ".XXXXXX")
  assert(fd, tmp)
  local ok, err = pcall(function()
    assert(uv.fs_write(fd, data, 0) == #data, "incomplete rollover write")
    assert(uv.fs_fsync(fd))
    local st = assert(uv.fs_fstat(fd))
    assert(uv.fs_link(tmp, path))
    artifacts[#artifacts + 1] = {path = path, dev = st.dev, ino = st.ino, data = data}
  end)
  local closed, ce = uv.fs_close(fd)
  local removed, re = uv.fs_unlink(tmp)
  assert(closed, ce); assert(removed, re); assert(ok, err)
end

local function sync_dir(dir)
  local fd = assert(uv.fs_open(dir, "r", 0))
  local ok, err = uv.fs_fsync(fd)
  assert(uv.fs_close(fd)); assert(ok, err)
end

local function owned(a)
  local st = stat(a.path)
  return st and st.dev == a.dev and st.ino == a.ino and read(a.path) == a.data
end

local function switch_file(buf, path, view, fileformat)
  api.nvim_buf_call(buf, function()
    vim.cmd("silent noautocmd keepalt file " .. vim.fn.fnameescape(path))
    local undoreload = vim.go.undoreload
    vim.go.undoreload = 0
    local ok, err = pcall(state.with_transcript_options, function() vim.cmd("silent noautocmd keepalt edit! ++ff=" .. fileformat) end)
    vim.go.undoreload = undoreload
    assert(ok, err)
  end)
  state.note_loaded(buf)
  state.reset_draft(buf)
  pcall(require("straps.ui").reattach, buf, view)
end

function M.commit(buf, snap, lines, validate, images, remaining)
  local finish_images
  local artifacts, next_path, switched, view = {}, nil, false, nil
  local ok, value = pcall(function()
    local function check()
      assert(validate(), "rollover cancelled")
      local current = capture(buf)
      current.modified = snap.modified
      assert(vim.deep_equal(snap, current), "rollover source changed")
    end
    assert(vim.fn.getcmdwintype() == "", "close the command-line window before rollover")
    snap = M.with_resaved_file(snap, capture(buf))
    check()
    assert(vim.islist(lines) and #lines > 0, "empty successor")
    for _, line in ipairs(lines) do
      assert(type(line) == "string" and not line:find("[\n%z]") and line ~= "%%[straps:draft]%%", "invalid successor line")
    end
    local full = vim.list_extend(vim.deepcopy(lines), vim.list_slice(snap.full, #snap.lines + 1))
    local dir = vim.fs.dirname(snap.path)
    next_path = dir .. "/" .. os.date("%Y%m%d-%H%M%S") .. "-" .. require("straps.oauth").uuid4() .. ".straps"
    assert(not stat(next_path) and not state.find_buf(next_path), "successor exists")
    local rebind = tools.rollover(buf, snap.path, snap.revision)
    local id = require("straps.oauth").uuid4()
    local successor = vim.tbl_extend("force", snap.route, {codex_session_id = id})
    publish(next_path .. ".meta", vim.json.encode(successor), artifacts)
    local rec = store.rollover_record(next_path)
    if snap.manifest then
      publish(next_path .. ".tools.json", snap.manifest, artifacts)
      publish(rec, snap.revision, artifacts)
      sync_dir(vim.fs.dirname(rec))
    else
      assert(not stat(next_path .. ".tools.json") and not stat(rec), "existing successor tools")
    end
    publish(next_path, bytes(full), artifacts)
    sync_dir(dir)
    check()
    for _, a in ipairs(artifacts) do assert(owned(a), "published rollover file changed: " .. a.path) end
    if not snap.manifest then assert(not stat(next_path .. ".tools.json") and not stat(rec), "unexpected successor tools") end
    assert(not state.find_buf(next_path), "successor buffer already exists")
    view = require("straps.ui").session_view(buf)
    if images and (#images > 0 or next(remaining or {})) then
      finish_images = assert(require("straps.attachments").rollover(buf, images, next_path, remaining))
    end
    switched = true
    switch_file(buf, next_path, view, "unix")
    assert(api.nvim_buf_get_name(buf) == next_path and vim.deep_equal(api.nvim_buf_get_lines(buf, 0, -1, true), full), "successor reload failed")
    pcall(require("straps.ui").restore_cursors, buf, view, false)
    vim.b[buf].straps_codex_session_id = id
    if successor.provider then
      vim.b[buf].straps_pin_saved = {provider = successor.provider, model = successor.model,
        entry = successor.model_entry and vim.json.encode(successor.model_entry) or nil, path = next_path}
    end
    rebind(next_path)
    if finish_images then finish_images(true) end
    return next_path
  end)
  if not ok then
    local errors = {tostring(value)}
    if finish_images and not pcall(finish_images, false) then errors[#errors + 1] = 'image rollback failed' end
    if switched then
      local restored, why = pcall(function()
        assert(read(snap.path) == snap.disk, "predecessor changed during rollback")
        switch_file(buf, snap.path, view, snap.fileformat)
        local loaded = api.nvim_buf_get_lines(buf, 0, -1, true)
        assert(bytes(loaded) == state.unix_text(snap.disk, snap.fileformat) and read(snap.path) == snap.disk, "predecessor changed during rollback")
        if not vim.deep_equal(loaded, snap.full) then
          local undolevels = vim.bo[buf].undolevels
          if #vim.fn.undotree(buf).entries == 0 then vim.bo[buf].undolevels = -1 end
          local ok, err = pcall(api.nvim_buf_set_lines, buf, #snap.lines, -1, true, vim.list_slice(snap.full, #snap.lines + 1))
          vim.bo[buf].undolevels = undolevels
          assert(ok, err)
          state.reset_draft(buf)
        end
        pcall(require("straps.ui").restore_cursors, buf, view, true)
        vim.bo[buf].modified = snap.modified
        vim.b[buf].straps_pin_saved, vim.b[buf].straps_codex_session_id = snap.pin, snap.codex
      end)
      if not restored then return nil, value .. "; buffer rollback failed: " .. tostring(why) end
    end
    for i = #artifacts, 1, -1 do
      local a = artifacts[i]
      local removed, why = pcall(function()
        assert(owned(a), "published file changed: " .. a.path)
        assert(uv.fs_unlink(a.path))
      end)
      if not removed then errors[#errors + 1] = "rollback: " .. tostring(why) end
    end
    return nil, table.concat(errors, "; ")
  end
  return value
end

return M
