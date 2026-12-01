vim.opt.rtp:prepend(vim.fn.getcwd())
local store = require("straps.session_tool_store")
local uv = vim.uv
local specs = { { name = "tool.sample", kind = "tool", source = "return function() return 1 end" } }
local root, path, side, old_state, rename

local function foreign()
  local origin = root .. "/origin.straps"
  vim.fn.writefile({}, origin)
  local revision = store.commit(origin, nil, specs)
  assert(uv.fs_copyfile(origin .. ".tools.json", side))
  return revision
end

local function refused(revision, reviewed)
  local calls = 0
  local ok = pcall(store.admit, path, revision, reviewed, function() calls = calls + 1 end)
  assert.same({ false, 0 }, { ok, calls })
end

describe("session tool store", function()
  before_each(function()
    old_state, rename = vim.env.XDG_STATE_HOME, uv.fs_rename
    root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    vim.env.XDG_STATE_HOME = root .. "/state"
    path = root .. "/session.straps"
    side = path .. ".tools.json"
    vim.fn.writefile({}, path)
  end)

  after_each(function()
    uv.fs_rename = rename
    vim.env.XDG_STATE_HOME = old_state
    vim.fn.delete(root, "rf")
  end)

  it("rejects malformed scheduling flags when loading a manifest", function()
    foreign()
    local json = vim.json.decode(table.concat(vim.fn.readfile(side), "\n"))
    for _, field in ipairs({ "read", "write" }) do
      json.tools[1][field] = "true"
      vim.fn.writefile({ vim.json.encode(json) }, side, "b")
      local ok, err = pcall(store.read, path)
      assert.is_false(ok)
      assert.matches(field .. " must be a boolean", err, 1, true)
      json.tools[1][field] = nil
    end
  end)
  it("rechecks changed bytes after review", function()
    local reviewed = foreign()
    local json = vim.json.decode(table.concat(vim.fn.readfile(side), "\n"))
    json.tools[1].source = "return function() return 2 end"
    vim.fn.writefile({ vim.json.encode(json) }, side, "b")
    refused(reviewed, true)
    assert.is_false(store.read(path).trusted)
  end)

  it("rechecks removal after review", function()
    local reviewed = foreign()
    assert(uv.fs_unlink(side))
    refused(reviewed, true)
  end)

  it("requires separate review for identical bytes at a foreign path", function()
    local revision = foreign()
    refused(revision, false)
    assert.same(specs, store.admit(path, revision, true, function(s) return s.tools end))
    assert.same(revision, store.admit(path, revision, false, function(s) return s.revision end))
  end)

  it("preserves a removal against stale writers and admissions", function()
    local before = store.commit(path, nil, specs)
    local removed = store.commit(path, before, {})
    local ok = pcall(store.commit, path, before, specs)
    assert.is_false(ok)
    refused(before, false)
    assert.same({ revision = removed, trusted = true, tools = {} }, store.read(path))
  end)

  it("holds the writer lock during admission and releases it afterwards", function()
    local revision = store.commit(path, nil, specs)
    local ok, err
    store.admit(path, revision, false, function() ok, err = pcall(store.commit, path, revision, {}) end)
    assert.is_false(ok)
    assert.matches("busy", err)
    local next_revision = store.commit(path, revision, {})
    assert.same(next_revision, store.read(path).revision)
  end)

  it("propagates a callback denial and retains explicit review of the bytes", function()
    local revision = foreign()
    local ok, err = pcall(store.admit, path, revision, true, function() error("callback denied") end)
    assert.is_false(ok)
    assert.matches("callback denied", err)
    assert.same(revision, store.admit(path, revision, false, function(s) return s.revision end))
  end)

  it("revokes trust before deleting the transcript", function()
    local revision = store.commit(path, nil, specs)
    local backup = root .. "/backup"
    assert(uv.fs_copyfile(side, backup))
    store.delete(path, function(target)
      assert.is_nil(uv.fs_stat(side))
      assert(uv.fs_unlink(target))
    end)
    assert.is_nil(uv.fs_stat(path))
    vim.fn.writefile({}, path)
    assert(uv.fs_copyfile(backup, side))
    refused(revision, false)
  end)

  it("rejects both revisions after an interrupted trust record replacement", function()
    local old = store.commit(path, nil, specs)
    local backup = root .. "/backup"
    assert(uv.fs_copyfile(side, backup))
    uv.fs_rename = function(from, to)
      if to ~= side then return nil, "interrupted trust write" end
      return rename(from, to)
    end
    local ok, err = pcall(store.commit, path, old, {})
    uv.fs_rename = rename
    assert.is_false(ok)
    assert.matches("interrupted trust write", err)
    local current = store.read(path)
    assert.same({}, current.tools)
    refused(current.revision, false)
    assert(uv.fs_copyfile(backup, side))
    refused(old, false)
  end)
end)
