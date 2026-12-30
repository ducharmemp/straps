local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.rtp:prepend(root)
local api = vim.api
local state = require('straps.state')
local store = require('straps.attachment_store')
local attachments = require('straps.attachments')
local provider = require('straps.provider')
local raw, renewals, buf, child, ctx, dest
local function context(b)
  return { bufnr = b, cancelled = function() return false end }
end
local function metadata(bytes)
  local encoded = vim.base64.encode(bytes)
  return { digest = vim.fn.sha256(encoded), encoded = encoded, width = 1, height = 1, bytes = #bytes, media_type = 'image/png' }
end
package.loaded['straps.image_processing'] = { await = metadata }
package.loaded['straps.image_permission'] = {
  acquire = function() return raw, 'screen.png' end,
  renew = function() renewals = renewals + 1; return true end,
}
provider.image_destination = function() return dest end
provider.send_attachments = function(_, _, _, claim) return claim() end
local function attach()
  local receipt, commit = attachments.stage(ctx, nil, { path = 'screen.png' })
  state.add_to_trailing_user(buf, receipt)
  commit()
  return receipt
end
local function dispatch()
  ctx.persistent_images = attachments.prepare(ctx)
  return attachments.dispatch({}, ctx, function() return true end)
end
before_each(function()
  buf, child = api.nvim_create_buf(false, true), api.nvim_create_buf(false, true)
  ctx, raw, dest, renewals = context(buf), 'first', { model = 'test' }, 0
  state.append(buf, 'user', nil, 'Compare')
end)
after_each(function()
  for _, b in ipairs({ buf, child }) do api.nvim_buf_delete(b, { force = true }) end
end)
it('replays independent snapshots after the source disappears', function()
  attach()
  raw = 'second'
  attach()
  raw = nil
  local parts = dispatch()
  assert.equals('first', vim.base64.decode(parts[1].encoded))
  assert.equals('second', vim.base64.decode(parts[2].encoded))
  assert.is_nil(ctx.persistent_images[1].encoded)
  assert.equals(0, renewals)
end)
it('requires approval in a fork and keeps release local', function()
  attach()
  api.nvim_buf_set_lines(child, 0, -1, false, api.nvim_buf_get_lines(buf, 0, -1, false))
  assert.has_error(function() attachments.prepare(context(child)) end)
  attachments.inherit(buf, child)
  local record = attachments.prepare(context(child))[1]
  assert.equals(1, renewals)
  assert.has_error(function() attachments.release(child, record.id, true) end)
  attachments.release(child, record.id, false)
  assert.is_nil(attachments.prepare(context(child)))
  assert.equals(record.id, attachments.prepare(ctx)[1].id)
end)
it('rejects duplicate receipts and changed snapshot content', function()
  local receipt = attach()
  local read = store.read
  store.read = function() return 'other' end
  local ok = pcall(dispatch)
  store.read = read
  assert.is_false(ok)
  state.add_to_trailing_user(buf, receipt)
  assert.has_error(function() attachments.prepare(ctx) end)
end)
it('removes the receipt after a snapshot write fails', function()
  local add = store.add
  store.add = function() error('write failed') end
  local ok = pcall(attach)
  store.add = add
  assert.is_false(ok)
  assert.is_nil(attachments.prepare(ctx))
end)
it('preserves a discovery denial when another account refreshes its catalog', function()
  local caps = require('straps.image_capabilities')
  caps.record('url', 'oauth', { { id = 'model', capabilities = { image_input = false } } }, false, 'a')
  caps.record('url', 'oauth', {}, false, 'b')
  assert.is_false(caps.allows('url', 'oauth', 'model', {}, nil, 'a'))
  assert.is_true(caps.allows('url', 'oauth', 'model', {}, nil, 'b'))
end)
