vim.opt.rtp:prepend(vim.fn.getcwd())
local api = vim.api
local state = require('straps.state')
local store = require('straps.attachment_store')
local attachments = require('straps.attachments')
local persist = state.persist
local root, old, path, buf, child

local function image(letter, raw, block)
  local id = letter:rep(32)
  return { id = id, digest = vim.fn.sha256(vim.base64.encode(raw)), bytes = #raw, width = 1, height = 1, block = block,
    media_type = 'image/png', receipt = '[straps image ' .. id .. ': screen.png]', origin = 'user', dest = { provider = 'openai' } }
end

local first = image('a', 'original', 1)

before_each(function()
  root, old = vim.fn.tempname(), vim.env.XDG_DATA_HOME
  vim.fn.mkdir(root, 'p')
  vim.env.XDG_DATA_HOME = root .. '/data'
  path = root .. '/session.straps'
  buf = api.nvim_create_buf(false, false)
  api.nvim_buf_set_name(buf, path)
  state.append(buf, 'user', nil, first.receipt)
  persist(buf)
  store.add(buf, first, 'original')
end)

after_each(function()
  state.persist = persist
  if child then api.nvim_buf_delete(child, { force = true }); child = nil end
  api.nvim_buf_delete(buf, { force = true })
  vim.env.XDG_DATA_HOME = old
  vim.fn.delete(root, 'rf')
end)

it('keeps a snapshot another writer adds after purge saves the session', function()
  local second = image('b', 'new snapshot', 2)
  state.persist = function(target)
    persist(target)
    store.add(path, second, 'new snapshot')
  end
  local ok, err = pcall(attachments.purge, buf)
  local _, bytes = pcall(store.read, path, second)
  assert.equals('new snapshot', bytes)
  assert.is_false(ok)
  assert.matches('attachment store changed', err)
end)

it('copies the selected image when a later block repeats its receipt', function()
  state.append(buf, 'user', nil, first.receipt)
  child = api.nvim_create_buf(false, true)
  state.append(child, 'user', nil, first.receipt)
  attachments.inherit(buf, child, 1)
  local _, bytes = pcall(store.read, child, first)
  assert.equals('original', bytes)
end)
