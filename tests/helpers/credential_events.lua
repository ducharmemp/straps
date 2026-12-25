return function(fn)
  local seen = {}
  local id = vim.api.nvim_create_autocmd("User", { pattern = "StrapsCredentialsChanged",
    callback = function(ev) seen[#seen + 1] = ev.data end })
  local ok, err = pcall(fn)
  vim.api.nvim_del_autocmd(id)
  assert(ok, tostring(err))
  return seen
end
