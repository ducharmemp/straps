local versions, last = {}, 0

local function next_version()
  last = last + 1
  return last
end

return function(bufnr)
  if bufnr == 0 then bufnr = vim.api.nvim_get_current_buf() end
  if versions[bufnr] then return versions[bufnr] end
  local function changed() versions[bufnr] = next_version() end
  if not vim.api.nvim_buf_attach(bufnr, false, { on_lines = changed, on_reload = changed,
    on_detach = function() versions[bufnr] = nil end }) then return next_version() end
  changed()
  return versions[bufnr]
end
