local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local text_version = require("straps.text_version")
local api = vim.api
local buf

before_each(function()
  vim.cmd("edit " .. vim.fn.fnameescape(vim.fn.tempname()))
  buf = api.nvim_get_current_buf()
  api.nvim_buf_set_lines(buf, 0, -1, false, { "one", "two" })
  vim.cmd("silent write")
end)
after_each(function() api.nvim_buf_delete(buf, { force = true }) end)

local function insert() api.nvim_buf_set_text(buf, 0, 0, 0, 0, { "x" }) end

for name, change in pairs({
  ["an edit"] = insert,
  ["an undo"] = function() vim.cmd("silent undo") end,
  ["an edit without autocommands"] = function() vim.cmd("noautocmd normal! ix") end,
  ["a reload"] = function() vim.cmd("silent edit!") end,
  ["an edit after a reload"] = function() vim.cmd("silent edit!"); text_version(buf); insert() end,
  ["an unload"] = function() vim.cmd("enew"); api.nvim_buf_delete(buf, { force = true, unload = true }) end,
  ["an edit after an unload"] = function()
    vim.cmd("enew")
    api.nvim_buf_delete(buf, { force = true, unload = true })
    text_version(buf)
    vim.fn.bufload(buf)
    insert()
  end,
}) do
  it("rises after " .. name, function()
    local before = text_version(buf)
    assert.are.equal(before, text_version(buf))
    change()
    assert.is_true(text_version(buf) > before)
  end)
end

it("stays the same after a save and an option change", function()
  local before, tick = text_version(buf), api.nvim_buf_get_changedtick(buf)
  vim.bo[buf].fileformat = "dos"
  vim.cmd("silent write")
  assert.is_true(api.nvim_buf_get_changedtick(buf) > tick)
  assert.are.equal(before, text_version(buf))
end)

it("follows the current buffer for buffer number 0", function()
  assert.are.equal(text_version(buf), text_version(0))
  vim.cmd("enew")
  local other = api.nvim_get_current_buf()
  local before = text_version(0)
  api.nvim_buf_set_lines(other, 0, -1, false, { "other" })
  assert.is_true(text_version(0) > before)
  assert.are.equal(text_version(other), text_version(0))
  api.nvim_buf_delete(other, { force = true })
end)

it("counts each buffer on its own", function()
  local other = api.nvim_create_buf(false, true)
  local before = text_version(buf)
  text_version(other)
  api.nvim_buf_set_lines(other, 0, -1, false, { "other" })
  assert.are.equal(before, text_version(buf))
  api.nvim_buf_delete(other, { force = true })
end)
