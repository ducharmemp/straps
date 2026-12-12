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
  assert(bo.fileformat == "unix" and not bo.bomb and bo.endofline and (bo.fileencoding == "" or bo.fileencoding == "utf-8"), "unsupported transcript encoding")
  local path = api.nvim_buf_get_name(buf)
  assert(path:match("%.straps$") and uv.fs_realpath(path) == path, "requires a canonical .straps file")
  local full = api.nvim_buf_get_lines(buf, 0, -1, true)
  local lines = state.transcript_lines(buf)
  local disk = read(path)
  assert(disk and state.transcript_bytes(disk) == bytes(lines), "predecessor differs from saved transcript")
  local manifest = read(path .. ".tools.json")
  local revision = manifest and vim.fn.sha256(manifest)
  tools.rollover(buf, path, revision)
  local raw = read(path .. ".meta")
  assert(not raw or raw:match("^%s*{"), "invalid session metadata")
  local st = assert(stat(path))
  return {buf = buf, path = path, tick = api.nvim_buf_get_changedtick(buf), lines = lines, full = full,
    dev = st.dev, ino = st.ino, ctime = st.ctime, modified = bo.modified, route = route(buf, raw and vim.json.decode(raw) or {}),
    disk = disk, meta = raw, manifest = manifest, revision = revision,
    pin = vim.b[buf].straps_pin_saved, codex = vim.b[buf].straps_codex_session_id}
end

function M.capture(buf)
  return result(pcall(capture, buf))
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

local function switch_file(buf, path)
  local ui = require("straps.ui")
  local folds_ok, folds = pcall(ui.system_fold_states, buf)
  api.nvim_buf_call(buf, function()
    vim.cmd("silent noautocmd keepalt file " .. vim.fn.fnameescape(path))
    local modelines = vim.o.modelines
    vim.o.modelines = 0
    local ok, err = pcall(vim.cmd, "silent noautocmd keepalt edit!")
    vim.o.modelines = modelines
    assert(ok, err)
  end)
  state.reset_draft(buf)
  if folds_ok then pcall(ui.restore_system_folds, buf, folds) end
end

function M.commit(buf, snap, lines, validate)
  local artifacts, next_path, switched = {}, nil, false
  local ok, value = pcall(function()
    local function check()
      assert(validate(), "rollover cancelled")
      assert(vim.deep_equal(snap, capture(buf)), "rollover source changed")
    end
    check()
    assert(vim.islist(lines) and #lines > 0, "empty successor")
    for _, line in ipairs(lines) do
      assert(type(line) == "string" and not line:find("[\r\n%z]") and line ~= "%%[straps:draft]%%", "invalid successor line")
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
    switched = true
    switch_file(buf, next_path)
    assert(api.nvim_buf_get_name(buf) == next_path and vim.deep_equal(api.nvim_buf_get_lines(buf, 0, -1, true), full), "successor reload failed")
    vim.b[buf].straps_codex_session_id = id
    if successor.provider then
      vim.b[buf].straps_pin_saved = {provider = successor.provider, model = successor.model,
        entry = successor.model_entry and vim.json.encode(successor.model_entry) or nil, path = next_path}
    end
    rebind(next_path)
    return next_path
  end)
  if not ok then
    local errors = {tostring(value)}
    if switched then
      local restored, why = pcall(function()
        assert(read(snap.path) == snap.disk, "predecessor changed during rollback")
        switch_file(buf, snap.path)
        local loaded = api.nvim_buf_get_lines(buf, 0, -1, true)
        assert(bytes(loaded) == snap.disk and read(snap.path) == snap.disk, "predecessor changed during rollback")
        if not vim.deep_equal(loaded, snap.full) then
          api.nvim_buf_set_lines(buf, 0, -1, true, snap.full)
          state.reset_draft(buf)
        end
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
