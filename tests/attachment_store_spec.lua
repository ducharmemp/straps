vim.opt.rtp:prepend(vim.fn.getcwd())
local store = require("straps.attachment_store")
local uv, api = vim.uv, vim.api
local root, old, path, dir, scratch, record, blob
local raw = "abc\0xyz"
local refused = "attachment store changed or unavailable"

describe("attachment snapshots", function()
  before_each(function()
    root, old = vim.fn.tempname(), vim.env.XDG_DATA_HOME
    vim.fn.mkdir(root, "p")
    vim.env.XDG_DATA_HOME = root .. "/data"
    path = root .. "/a.straps"
    vim.fn.writefile({}, path)
    dir = vim.fn.stdpath("data") .. "/straps/attachments/" .. vim.fn.sha256(uv.fs_realpath(path))
    scratch = api.nvim_create_buf(false, true)
    record = { id = ("a"):rep(32), digest = vim.fn.sha256(vim.base64.encode(raw)), bytes = #raw, width = 1, height = 1,
      media_type = "image/png", receipt = "receipt", origin = "user", dest = { provider = "openai" } }
    blob = dir .. "/" .. record.digest
  end)

  after_each(function()
    api.nvim_buf_delete(scratch, { force = true })
    vim.env.XDG_DATA_HOME = old
    vim.fn.delete(root, "rf")
  end)

  it("keeps scratch bytes off disk and isolates returned metadata", function()
    store.add(scratch, record, raw)
    store.list(scratch)[1].dest.provider = "other"
    assert.equals("openai", store.list(scratch)[1].dest.provider)
    assert.equals(raw, store.read(scratch, record))
    assert.is_nil(uv.fs_stat(vim.fn.stdpath("data")))
    store.purge(scratch)
    assert.same({}, store.list(scratch))
  end)

  it("allows repeated purge of a file session", function()
    store.add(path, record, raw)
    store.purge(path)
    assert.has_no.errors(function() store.purge(path) end)
  end)

  it("shares a private blob across records in one canonical session", function()
    store.add(path, record, raw)
    local other = vim.tbl_extend("force", record, { id = ("b"):rep(32) })
    uv.fs_symlink(path, root .. "/alias")
    store.add(root .. "/alias", other, raw)
    assert.same({ record, other }, store.list(path))
    assert.equals(raw, store.read(path, other))
    assert.equals(2, #vim.fn.readdir(dir))
    assert.equals(448, bit.band(511, uv.fs_stat(dir).mode))
    assert.equals(384, bit.band(511, uv.fs_stat(blob).mode))
    store.purge(path)
    assert.is_nil(uv.fs_stat(dir))
  end)

  it("rejects stale updates and preserves the retired record", function()
    store.add(path, record, raw)
    local current, stale = store.list(path), store.list(path)
    current[1].retired = true
    store.replace(path, current)
    assert.has_error(function() store.replace(path, stale) end, refused)
    assert.is_true(store.list(path)[1].retired)
  end)

  it("rejects a symlink in place of a snapshot", function()
    store.add(path, record, raw)
    uv.fs_rename(blob, root .. "/secret")
    uv.fs_symlink(root .. "/secret", blob)
    assert.has_error(function() store.read(path, record) end, refused)
  end)

  it("rejects paths in place of digests", function()
    record.digest = "../secret"
    assert.has_error(function() store.add(path, record, raw) end, refused)
  end)

  it("denies reads through a symlink and searches from an ancestor", function()
    store.add(path, record, raw)
    uv.fs_symlink(blob, root .. "/alias")
    local protected = require("straps.protected_paths")
    assert.is_true(protected.attachment_target("read_file", { path = root .. "/alias" }))
    assert.is_true(protected.attachment_target("grep", { path = root }))
    assert.is_false(protected.attachment_target("write_file", { path = path }))
  end)
end)
