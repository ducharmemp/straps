local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.env.XDG_DATA_HOME = vim.fn.tempname()
local cfg = require("straps").setup({ model = "example", models = { { id = "example", context = 12000 } },
  context_management = { enabled = true, input_limit = 20000 } }).config
local state = require("straps.state")
local registry = require("straps.registry")
local rollover = require("straps.rollover")
local management = require("straps.context_management")
local call, attachments = registry.call, require("straps.attachments")
local buf, ctx, req, sent, transferred, committed, prepared
local a, b = string.rep("a", 32), string.rep("b", 32)
local user = { receipt = "[straps image " .. a .. ": user]", id = a, width = 1, height = 1, bytes = 64, origin = "user" }
local tool = { receipt = "[straps image " .. b .. ": tool]" .. string.rep("x", 80), id = b, call_id = "2",
  width = 33, height = 64, bytes = 128, origin = "tool" }
local function prepare(request, context)
  return { provider = "anthropic", model = "example", route = "anthropic", model_entry = cfg.models[1],
    calibration_identity = "identity", route_identity = "identity", body = vim.deepcopy(request),
    persistent_images = vim.deepcopy(context.persistent_images) }
end
local function run()
  return rollover.prepare(buf, ctx, req, function() return true end)
end
before_each(function()
  cfg.session_dir = vim.fn.tempname()
  buf = state.new_session()
  ctx = { bufnr = buf, persistent_images = vim.deepcopy({ user, tool }) }
  local lines = require("straps.provenance").user_lines("look\n" .. user.receipt, true)
  vim.list_extend(lines, { '%%[straps:tool_use]%% {"id":"1","name":"read_file"}', '{}', '%%[straps:tool_result]%% {"id":"1"}',
    string.rep("x", 11000), '%%[straps:tool_use]%% {"id":"2","name":"read_image"}', '{}', '%%[straps:tool_result]%% {"id":"2"}', tool.receipt })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  state.persist(buf)
  req = state.parse(buf)
  sent, transferred, committed, prepared = nil, nil, nil, nil
  package.loaded["straps.attachments"] = { successor_receipts = attachments.successor_receipts, rollover = function(_, images, path)
    transferred = vim.deepcopy(images)
    return function(ok) committed = ok and vim.api.nvim_buf_get_name(buf) == path end
  end }
  registry.call = function(name, request, context, ...)
    if name ~= "fn.provider" then return call(name, request, context, ...) end
    prepared = prepare(request, context)
    if context.context_prepare then return prepared end
    context.rollover_guard(prepared)
    sent = prepared
    return { complete = true, stop_reason = "end_turn", content = { { type = "text", text = "handoff\n" .. tool.receipt } } }
  end
end)
after_each(function()
  registry.call, package.loaded["straps.attachments"] = call, attachments
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.fn.delete(cfg.session_dir, "rf")
end)
it("counts each image once and discards calibration when an image changes", function()
  local p = prepare(req, ctx)
  local plain = management.account(prepare(req, {}), ctx).tokens
  assert.equals(plain + 8200 + 32, management.account(p, ctx).tokens)
  require("straps.context_calibration").observe(buf, p, { input_tokens = 8000 }, "identity")
  assert.equals(8064, management.account(p, ctx).tokens)
  p.persistent_images[2].id = "replacement"
  assert.equals(plain + 8232, management.account(p, ctx).tokens)
end)
it("keeps the tool image during reduction and moves its receipt to the successor user message", function()
  local p = prepare(req, ctx)
  rollover.record(buf, rollover.observe(p, { input_tokens = 8000 }, #vim.json.encode(p.body)))
  assert.is_nil((run()))
  p.persistent_images[2].id = "other"
  rollover.record(buf, rollover.observe(p, { input_tokens = 8000 }, #vim.json.encode(p.body)))
  local rolled, guard = run()
  assert.is_true(rolled)
  assert.same({ user, tool }, sent.persistent_images)
  assert.is_truthy(vim.json.encode(sent.body):find(tool.receipt, 1, true))
  local lines = state.transcript_lines(buf)
  assert.equals(1, vim.tbl_count(vim.tbl_filter(function(line) return line == user.receipt end, lines)))
  assert.equals(1, vim.tbl_count(vim.tbl_filter(function(line) return line == tool.receipt end, lines)))
  assert.equals(tool.receipt, lines[#lines])
  assert.is_true(committed)
  local successor = vim.deepcopy({ user, tool })
  successor[1].block, successor[2].block, successor[2].call_id = 2, 4, nil
  assert.same(successor, transferred)
  assert.same(successor, ctx.persistent_images)
  prepared.persistent_images = {}
  assert.has_error(function() guard(prepared) end, "rollover: successor images changed")
end)
it("clears a staged receipt when the destination changes before commit", function()
  package.loaded["straps.attachments"] = attachments
  local images = require("straps.attachments")
  local provider, permission, processing = require("straps.provider"), require("straps.image_permission"), require("straps.image_processing")
  local destination, acquire, await = provider.image_destination, permission.acquire, processing.await
  provider.image_destination = function() return { model = "first" } end
  permission.acquire = function() return "raw", "screen.png" end
  processing.await = function() return { media_type = "image/png", bytes = 3, width = 1, height = 1, digest = string.rep("a", 64) } end
  ctx.cancelled = function() return false end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "%%[straps:user]%%", "look" })
  local receipt, commit = images.stage(ctx, nil, {})
  state.append(buf, "user", nil, receipt)
  provider.image_destination = function() return { model = "second" } end
  local ok = pcall(commit)
  provider.image_destination, permission.acquire, processing.await = destination, acquire, await
  assert.is_false(ok)
  assert.is_nil(images.prepare(ctx))
end)
it("keeps released receipts without copying their bytes to the successor or a fork", function()
  package.loaded["straps.attachments"] = attachments
  local store = require("straps.attachment_store")
  local retired = vim.tbl_extend("force", user, { retired = true, digest = string.rep("a", 64), dest = {}, block = 1, media_type = "image/png" })
  store.add(buf, retired, string.rep("x", retired.bytes))
  local lines = state.transcript_lines(buf)
  lines[#lines] = string.rep("y", 17000)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  state.persist(buf)
  req, ctx.persistent_images = state.parse(buf), nil
  assert.is_true((run()))
  assert.is_nil(attachments.prepare(ctx))
  assert.has_error(function() store.read(buf, retired) end)
  local child = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(child, 0, -1, false, state.transcript_lines(buf))
  attachments.inherit(buf, child)
  assert.is_true(store.list(child)[1].retired)
  vim.api.nvim_buf_delete(child, { force = true })
end)
