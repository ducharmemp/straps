local api = vim.api
local state = require('straps.state')
local store = require('straps.attachment_store')
local M = {}
local grants = {}

api.nvim_create_autocmd({ 'BufUnload', 'BufWipeout' }, {
  callback = function(ev) grants[ev.buf] = nil end,
})

local function destination(buf)
  local dest, err = require('straps.provider').image_destination(buf, true)
  assert(dest, err or 'Select an image-capable model and check its credentials')
  return dest
end

local function grant(buf, record, dest)
  grants[buf] = grants[buf] or {}
  grants[buf][record.id] = { digest = record.digest, dest = vim.deepcopy(dest), path = api.nvim_buf_get_name(buf) }
end

local function allowed(buf, record, dest)
  local item = grants[buf] and grants[buf][record.id]
  return item and item.digest == record.digest and item.path == api.nvim_buf_get_name(buf) and vim.deep_equal(item.dest, dest)
end

local function receipts(buf, upto)
  local found, blocks = {}, state.list_blocks(buf)
  local lines = api.nvim_buf_get_lines(buf, 0, state.transcript_end(buf), false)
  for i, b in ipairs(blocks) do
    if upto and i > upto then break end
    if b.kind == 'user' or b.kind == 'tool_result' then
      for row = b.first_lnum, b.last_lnum do
        local id = lines[row]:match('^%[straps image (%x+):')
        if id and #id == 32 then
          assert(not found[id], 'Duplicate image receipt. Remove the copy before sending.')
          found[id] = { block = i, line = lines[row], kind = b.kind, attrs = b.attrs, row = row }
        end
      end
    end
  end
  return found
end

local function bound(record, hit)
  if not hit or hit.line ~= record.receipt or (record.block and record.block ~= hit.block) then return false end
  if record.call_id then
    return hit.kind == 'tool_result' and hit.attrs and hit.attrs.id == record.call_id and not hit.attrs.is_error
  end
  return hit.kind == 'user'
end

local function active(buf)
  local records, found, images = store.list(buf), receipts(buf), {}
  for _, record in ipairs(records) do
    local hit = found[record.id]
    found[record.id] = nil
    if not record.retired and (not record.excised or hit) then
      assert(bound(record, hit), 'Image receipt changed or missing. Restore it or use :StrapsRemoveImage ' .. record.id)
      images[#images + 1] = record
    end
  end
  assert(not next(found), 'Unknown image receipt. Remove the receipt and attach the image again.')
  return images
end

local function limits(images)
  local total = 0
  for _, record in ipairs(images) do total = total + record.bytes end
  assert(#images <= 8 and total <= 16777216, 'Image limit reached (8 images, 16 MiB). Release images before attaching more.')
end

local function current(ctx, dest, name)
  assert(not ctx.cancelled() and api.nvim_buf_is_loaded(ctx.bufnr) and name == api.nvim_buf_get_name(ctx.bufnr)
    and vim.deep_equal(destination(ctx.bufnr), dest), 'Image submission changed. Submit again.')
end

function M.stage(ctx, call_id, source)
  local buf = ctx.bufnr
  local dest, name = destination(buf), api.nvim_buf_get_name(buf)
  local raw, filename, remember = require('straps.image_permission').acquire(ctx, source, dest)
  local meta = require('straps.image_processing').await(raw, ctx)
  current(ctx, dest, name)
  local id = vim.uv.random(16):gsub('.', function(c) return ('%02x'):format(c:byte()) end)
  filename = vim.fn.strcharpart(vim.fs.basename(filename):gsub('[%c%[%]]', '_'), 0, 120)
  local receipt = ('[straps image %s: %s, %s, %dx%d, %d bytes]'):format(id, filename, meta.media_type, meta.width, meta.height, meta.bytes)
  local record = { id = id, receipt = receipt, filename = filename, media_type = meta.media_type, digest = meta.digest,
    bytes = meta.bytes, width = meta.width, height = meta.height, origin = call_id and 'tool' or 'user', call_id = call_id, dest = dest }
  local images = active(buf)
  images[#images + 1] = record
  limits(images)
  local function discard() raw = nil end
  local function save()
    current(ctx, dest, name)
    assert(raw, 'Image approval expired')
    local hit = receipts(buf)[id]
    assert(bound(record, hit), 'Image receipt changed before the session saved it')
    record.block = hit.block
    assert(vim.bo[buf].buftype ~= '' or name == '' or not vim.bo[buf].modified, 'Save the session before attaching images')
    store.add(buf, record, raw)
  end
  local committed = false
  local function commit()
    assert(not committed, 'Image already attached')
    local ok, err = pcall(save)
    if not ok then
      discard()
      if api.nvim_buf_is_loaded(buf) then
        for row, line in ipairs(state.transcript_lines(buf)) do
          if line == receipt then api.nvim_buf_set_lines(buf, row - 1, row, false, { '[straps image storage failed]' }) end
        end
        if name == api.nvim_buf_get_name(buf) then state.persist(buf) end
      end
      error(err, 0)
    end
    committed = true
    discard()
    grant(buf, record, dest)
    if remember then remember() end
  end
  return receipt, commit, discard
end

function M.prepare(ctx)
  local buf = ctx.bufnr
  local images = active(buf)
  if #images == 0 then return end
  limits(images)
  local dest, name = destination(buf), api.nvim_buf_get_name(buf)
  for _, record in ipairs(images) do
    if not allowed(buf, record, dest) then
      assert(require('straps.image_permission').renew(ctx, vim.deepcopy(record), dest), 'Image replay declined')
      current(ctx, dest, name)
      grant(buf, record, dest)
    end
  end
  assert(vim.deep_equal(images, active(buf)), 'Images changed during approval. Submit again.')
  return images
end

function M.dispatch(request, ctx, valid)
  local buf, images = ctx.bufnr, active(ctx.bufnr)
  local name, dest = api.nvim_buf_get_name(buf), destination(buf)
  assert(#images > 0 and vim.deep_equal(images, ctx.persistent_images), 'Image selection changed. Submit again.')
  local parts = {}
  for _, record in ipairs(images) do
    assert(allowed(buf, record, dest), 'Image approval expired. Submit again.')
    local meta = require('straps.image_processing').await(store.read(buf, record), ctx)
    for _, key in ipairs({ 'digest', 'media_type', 'bytes', 'width', 'height' }) do
      assert(meta[key] == record[key], 'Image snapshot changed. Remove it and attach the original again.')
    end
    parts[#parts + 1] = vim.tbl_extend('force', record, { encoded = meta.encoded })
  end
  local function claim()
    current(ctx, dest, name)
    assert(parts and valid() and vim.deep_equal(images, active(buf)), 'Image request changed. Submit again.')
    for _, record in ipairs(images) do assert(allowed(buf, record, dest), 'Image approval expired') end
    local result = parts
    parts = nil
    return result
  end
  return require('straps.provider').send_attachments(request, ctx, dest, claim)
end

function M.release(buf, id, agent)
  local records = store.list(buf)
  for _, record in ipairs(records) do
    if record.id == id then
      assert(not agent or record.origin == 'tool', 'Only the user can release a user attachment')
      record.retired = true
      store.replace(buf, records)
      if grants[buf] then grants[buf][id] = nil end
      return 'Released image ' .. id .. ' from future requests.'
    end
  end
  error('Unknown image. Use :StrapsImages to list attachments.', 0)
end

function M.excised(buf, edits)
  local records, changed = store.list(buf), false
  for _, record in ipairs(records) do
    for _, edit in ipairs(edits) do
      if record.call_id and record.block == edit.block then
        record.excised, changed = true, true
        if grants[buf] then grants[buf][record.id] = nil end
      end
    end
  end
  if changed then store.replace(buf, records) end
end

function M.purge(buf)
  local records = store.list(buf)
  local name = api.nvim_buf_get_name(buf)
  local file = vim.bo[buf].buftype == '' and name ~= '' and not state.has_uri_scheme(name)
  local conflict = file and state.save_conflict(buf)
  if conflict then error('Cannot purge images: ' .. conflict, 0) end
  local found = receipts(buf)
  local modified = vim.bo[buf].modified
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  for _, hit in pairs(found) do lines[hit.row] = '[straps image removed]' end
  if next(found) then api.nvim_buf_set_lines(buf, 0, -1, false, lines) end
  if file and vim.bo[buf].modified then
    state.persist(buf)
    if vim.bo[buf].modified then
      if next(found) then
        for _, hit in pairs(found) do lines[hit.row] = hit.line end
        api.nvim_buf_set_lines(buf, 0, -1, false, lines)
        vim.bo[buf].modified = modified
      end
      error('Cannot purge images. Save the session and try again.', 0)
    end
  end
  grants[buf] = nil
  store.rollback(buf, records)
end

local function copy(source, target, records)
  if #records == 0 then return function() end end
  local destination = store.list(target)
  assert(#destination == 0, 'Attachment destination already exists')
  local copied = false
  local function rollback()
    if copied then store.rollback(target, destination) end
  end
  local ok, err = pcall(function()
    local originals = {}
    for _, record in ipairs(store.list(source)) do originals[record.id] = record end
    for _, record in ipairs(records) do
      local original = assert(originals[record.id], 'Source image disappeared')
      assert(record.digest == original.digest and record.origin == original.origin, 'Source image changed')
      assert(record.retired == original.retired, 'Image release changed')
      local raw
      if not record.retired then raw = store.read(source, original) end
      store.copy(target, destination, record, raw)
      copied = true
    end
  end)
  if not ok then rollback(); error(err, 0) end
  return rollback
end

function M.inherit(source, child, upto)
  local found, records = receipts(child), {}
  local expected = {}
  local source_hits = receipts(source, upto)
  for _, record in ipairs(store.list(source)) do
    local original = source_hits[record.id]
    local block = record.block or (original and original.block)
    if not record.retired and (not record.excised or original) and (not upto or not block or block <= upto) then
      assert(bound(record, original), 'Source image receipt changed')
      expected[record.id] = true
    end
    local hit = found[record.id]
    if hit then
      assert(record.retired or expected[record.id], 'Fork includes an unauthorized receipt')
      record.block = hit.block
      assert(record.retired or bound(record, hit), 'Fork receipt changed')
      records[#records + 1] = record
      found[record.id], expected[record.id] = nil, nil
    end
  end
  assert(not next(found) and not next(expected), 'Fork image selection changed')
  return copy(source, child, records)
end

function M.successor_receipts(scratch, images)
  local found = receipts(scratch)
  for _, image in ipairs(images) do
    local hit = found[image.id]
    assert(bound(image, hit), 'Rollover image receipt changed')
    image.block = hit.block
    found[image.id] = nil
  end
  return found
end

function M.rollover(buf, images, next_path, remaining)
  local records, approved = {}, {}
  local previous = active(buf)
  assert(#images == #previous, 'Rollover image selection changed')
  for i, record in ipairs(previous) do
    assert(record.id == images[i].id, 'Rollover image order changed')
    assert(allowed(buf, record, destination(buf)), 'Rollover requires image approval')
    approved[i] = grants[buf][record.id]
    record.call_id, record.block, record.excised = nil, images[i].block, nil
    assert(record.block and vim.deep_equal(record, images[i]), 'Rollover image changed')
    records[i] = record
  end
  for _, record in ipairs(store.list(buf)) do
    local hit = remaining[record.id]
    if hit then
      assert(record.retired, 'Rollover includes an unapproved image')
      record.call_id, record.block = nil, hit.block
      records[#records + 1] = record
      remaining[record.id] = nil
    end
  end
  assert(not next(remaining), 'Unknown rollover image receipt')
  local rollback = copy(buf, next_path, records)
  return function(success)
    if not success then return rollback() end
    for i, item in ipairs(approved) do grant(buf, records[i], item.dest) end
  end
end

return M
