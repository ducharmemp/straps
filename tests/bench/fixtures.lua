local M = {}

function M.write(path, text)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

M.PER_DIR = 50

function M.tree_path(i)
  return ("d%03d/f%05d.lua"):format(math.floor((i - 1) / M.PER_DIR), i)
end

function M.lines(count)
  local out = {}
  for i = 1, count do out[i] = ("line %d of the fixture file with some words to search"):format(i) end
  return table.concat(out, "\n") .. "\n"
end

function M.tree(dir, files, opts)
  opts = opts or {}
  for i = 1, files do
    local body = { "local M = {}", "", ("function M.f%d(x)"):format(i) }
    local mark = opts.needle_every and (i % opts.needle_every == 0 or i == 1)
    body[#body + 1] = mark and "  return x + 1 -- needle" or "  return x + 1"
    body[#body + 1] = "end"
    body[#body + 1] = ""
    body[#body + 1] = "return M"
    M.write(dir .. "/" .. M.tree_path(i), table.concat(body, "\n") .. "\n")
  end
end

function M.lua_module(path, functions)
  local out = { "local M = {}", "" }
  for i = 1, functions do
    out[#out + 1] = ("function M.fn%d(a, b)"):format(i)
    out[#out + 1] = "  local total = a + b"
    out[#out + 1] = ("  return total * %d"):format(i)
    out[#out + 1] = "end"
    out[#out + 1] = ""
  end
  out[#out + 1] = "return M"
  M.write(path, table.concat(out, "\n") .. "\n")
end

return M
