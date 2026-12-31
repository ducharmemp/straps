local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")

it("no plugin file starts another Neovim", function()
  local found, count = {}, 0
  for _, folder in ipairs({ "lua", "plugin", "ftplugin", "ftdetect", "scripts" }) do
    for _, path in ipairs(vim.fn.globpath(root .. "/" .. folder, "**/*", true, true)) do
      if vim.fn.isdirectory(path) == 0 then
        count = count + 1
        if table.concat(vim.fn.readfile(path, "b"), "\n"):find("progpath", 1, true) then found[#found + 1] = path:sub(#root + 2) end
      end
    end
  end
  assert.is_true(count > 50, "the test read " .. count .. " files")
  assert.are.same({}, found)
end)
