local M = {}

local ns = vim.api.nvim_create_namespace("straps_completion")
local pending = {}

local function active()
  local mode = vim.fn.complete_info({ "mode" }).mode
  return mode ~= "" and mode ~= "ctrl_x" and mode ~= "scroll"
end

local function forget()
  pending = {}
  vim.on_key(nil, ns)
end

function M._close_keeping_text()
  local saved = vim.api.nvim_get_option_value("completeopt", { scope = "local", buf = 0 })
  vim.bo.completeopt = "menu"
  local ok, err = pcall(vim.fn.complete, vim.fn.col("."), {})
  vim.bo.completeopt = saved
  assert(ok, err)
end

local function finish_pending()
  if not active() then return forget() end
  if not pending[vim.api.nvim_get_current_buf()] then return end
  if not vim.api.nvim_get_mode().mode:match("^[iR]") then return end
  if pcall(vim.cmd, "noautocmd lua require('straps.completion')._close_keeping_text()") then forget() end
end

local function request(bufnr)
  pending[bufnr] = true
  vim.on_key(finish_pending, ns)
end

function M.finish(bufnr)
  request(bufnr)
  finish_pending()
end

function M.lines_changed(bufnr, first, old_last, new_last)
  if old_last == new_last or pending[bufnr] or not active() then return end
  if vim.api.nvim_get_current_buf() == bufnr then
    local cursor = vim.api.nvim_win_get_cursor(0)[1]
    local replaces_cursor_line = first == cursor - 1 and old_last == cursor
    if first >= cursor or replaces_cursor_line then return end
  end
  request(bufnr)
  vim.schedule(finish_pending)
end

return M
