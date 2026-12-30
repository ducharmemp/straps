vim.opt.rtp:prepend(vim.fn.getcwd())
local api = vim.api
local state = require('straps.state')
local store = require('straps.attachment_store')
local attachments = require('straps.attachments')
local root, old, path, buf
local raw, id = 'snapshot', ('a'):rep(32)
local receipt = '[straps image ' .. id .. ': screen.png]'
local record = { id = id, digest = vim.fn.sha256(vim.base64.encode(raw)), bytes = #raw, width = 1, height = 1,
  media_type = 'image/png', receipt = receipt, origin = 'user', dest = { provider = 'openai' } }

before_each(function()
  root, old = vim.fn.tempname(), vim.env.XDG_DATA_HOME
  vim.fn.mkdir(root, 'p')
  vim.env.XDG_DATA_HOME = root .. '/data'
  path = root .. '/session.straps'
  buf = api.nvim_create_buf(false, false)
  api.nvim_buf_set_name(buf, path)
  state.append(buf, 'user', nil, receipt)
  state.persist(buf)
  store.add(buf, record, raw)
end)

after_each(function()
  api.nvim_buf_delete(buf, { force = true })
  vim.env.XDG_DATA_HOME = old
  vim.fn.delete(root, 'rf')
end)

local function check_refusal()
  local disk = vim.fn.readfile(path)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local ok, err = pcall(attachments.purge, buf)
  assert.same({ record }, store.list(path))
  assert.equals(raw, store.read(path, record))
  assert.same(disk, vim.fn.readfile(path))
  assert.same(lines, api.nvim_buf_get_lines(buf, 0, -1, false))
  assert.is_true(vim.bo[buf].modified)
  assert.is_false(ok)
  assert.matches('Cannot purge images', err)
end

it('keeps the snapshot and local edits when another process changes the session', function()
  api.nvim_buf_set_lines(buf, -1, -1, false, { 'local edit' })
  vim.fn.writefile({ 'external edit' }, path, 'a')
  check_refusal()
end)

it('keeps the snapshot when a local edit removed the receipt without saving', function()
  api.nvim_buf_set_lines(buf, 0, -1, false, { 'local edit' })
  vim.bo[buf].readonly = true
  check_refusal()
end)

it('restores the receipt if the session write fails', function()
  api.nvim_buf_set_lines(buf, -1, -1, false, { 'local edit' })
  vim.bo[buf].readonly = true
  check_refusal()
end)

it('saves the removal and deletes the snapshot', function()
  attachments.purge(buf)
  assert.is_true(vim.tbl_contains(vim.fn.readfile(path), '[straps image removed]'))
  assert.same({}, store.list(path))
end)
