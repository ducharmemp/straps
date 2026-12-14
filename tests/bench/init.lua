local root = assert(vim.env.STRAPS_BENCH_ROOT, "STRAPS_BENCH_ROOT unset")
local runtime = { root }
for dir in (vim.env.STRAPS_BENCH_RTP or ""):gmatch("[^:]+") do runtime[#runtime + 1] = dir end
local install = vim.fn.fnamemodify(vim.env.VIMRUNTIME, ":h:h:h")
for _, dir in ipairs(vim.opt.runtimepath:get()) do
  if dir:sub(1, #install + 1) == install .. "/" then runtime[#runtime + 1] = dir end
end
vim.o.runtimepath = table.concat(runtime, ",")
vim.o.packpath = vim.env.VIMRUNTIME
package.path = root .. "/tests/?.lua;" .. root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

vim.o.swapfile = false
vim.o.more = false
vim.o.cmdheight = 4
vim.o.shortmess = vim.o.shortmess .. "aFIWsc"
vim.cmd("filetype plugin indent on")
vim.cmd("syntax on")

_G.bench_handled = {}
vim.keymap.set({ "n", "i", "v", "x", "s", "o", "t", "c" }, "<F12>", function()
  _G.bench_handled[#_G.bench_handled + 1] = vim.uv.hrtime()
end)

vim.notify = function() end
