local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
require("straps.provider").register()
require("straps").config.session_dir = vim.fn.tempname()
dofile(root .. "/plugin/straps.lua")
local state, commands = require("straps.state"), require("straps.image_commands")
local buf, finish, events, releases, purges, notice
local notify, confirm = vim.notify, vim.fn.confirm
local attachments, store = package.loaded["straps.attachments"], package.loaded["straps.attachment_store"]
local function record(event) events[#events + 1] = event end
local function stage(ctx, _, input)
  record(input.path)
  ctx.on_cancel(function() record("cancel") end)
  ctx.await(function(done) finish = done end)
  return "receipt A", function() record(state.last_user_text(ctx.bufnr)) end, function() record("discard") end
end
local function drain()
  local done = false
  vim.schedule(function() done = true end)
  if not vim.wait(1000, function() return done end) then error("schedule timeout") end
end

before_each(function()
  buf = state.new_session()
  vim.api.nvim_set_current_buf(buf)
  state.append_text(buf, "draft")
  events, releases, purges, finish, notice = {}, {}, {}, nil, nil
  vim.notify = function(text) notice = text end
  package.loaded["straps.attachments"] = {
    stage = stage,
    release = function(b, id, excise) releases[#releases + 1] = { b, id, excise }; return id end,
    purge = function(b) purges[#purges + 1] = b end,
  }
  package.loaded["straps.attachment_store"] = { list = function()
    return { { id = "A", receipt = "receipt A" }, { id = "B", receipt = "receipt B", retired = true }, { id = "C", receipt = "receipt C" } }
  end }
end)

after_each(function()
  commands.cancel(buf)
  vim.notify, vim.fn.confirm = notify, confirm
  package.loaded["straps.attachments"], package.loaded["straps.attachment_store"] = attachments, store
  if vim.api.nvim_buf_is_valid(buf) then vim.api.nvim_buf_delete(buf, { force = true }) end
end)

it("stages the file completed in the window's working directory", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir)
  vim.fn.writefile({}, dir .. "/local.png")
  vim.cmd.lcd(dir)
  local matches = vim.fn.getcompletion("StrapsAddImage loc", "cmdline")
  vim.cmd("StrapsAddImage " .. matches[1])
  local expected = vim.fn.getcwd() .. "/local.png"
  vim.cmd.cd(vim.fn.getcwd(-1, -1))
  vim.fn.delete(dir, "rf")
  assert.equals(expected, events[1])
end)
it("commits once after appending to the edited draft", function()
  vim.cmd("StrapsAddImage two words.jpg")
  record(commands.pending(buf))
  vim.cmd("StrapsAddImage second.png")
  state.append_text(buf, " edit")
  finish(); finish(); drain()
  record(commands.pending(buf))
  assert.same({ vim.fn.getcwd() .. "/two words.jpg", true, "draft edit\n\nreceipt A", false }, events)
end)

it("cancels the read on unload and ignores a late result", function()
  vim.cmd("StrapsAddImage file.png")
  vim.api.nvim_buf_delete(buf, { force = true })
  finish(); drain()
  assert.same({ vim.fn.getcwd() .. "/file.png", "cancel" }, events)
end)

it("discards a staged image when the buffer rejects the receipt", function()
  vim.cmd("StrapsAddImage file.png")
  vim.bo[buf].modifiable = false
  finish(); drain()
  vim.bo[buf].modifiable = true
  assert.same({ vim.fn.getcwd() .. "/file.png", "discard" }, events)
end)

it("lists receipts and marks retired images", function()
  vim.cmd("StrapsImages")
  assert.equals("receipt A\nretired: receipt B\nreceipt C", notice)
end)

it("retires the requested image", function()
  vim.cmd("StrapsRemoveImage C")
  assert.same({ { buf, "C", false } }, releases)
end)

it("clears active images without deleting their files", function()
  vim.cmd("StrapsClearImages")
  assert.same({ { buf, "A", false }, { buf, "C", false } }, releases)
end)

it("requires confirmation to delete saved images", function()
  vim.fn.confirm = function() return 1 end
  vim.cmd("StrapsPurgeImages")
  assert.same({}, purges)
  vim.fn.confirm = function() return 2 end
  vim.cmd("StrapsPurgeImages")
  assert.same({ buf }, purges)
end)
