-- Keep child lookup when relative PATH entries depend on a different cwd.
return function(name, cwd)
  if cwd and cwd ~= vim.fn.getcwd() then
    for _, dir in ipairs(vim.split(vim.env.PATH or '', package.config:sub(1, 1) == '\\' and ';' or ':', { plain = true })) do
      if not dir:match '^/' and not dir:match '^%a:[/\\]' then return name end
    end
  end
  local path = vim.fn.exepath(name)
  return path ~= '' and path or name
end
