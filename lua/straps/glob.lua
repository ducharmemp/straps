local uv = vim.uv
local M = {}

local function suffixes()
  local out = {}
  if vim.o.suffixes == "" then return out end
  if vim.o.suffixes:sub(1, 1) == " " then return nil end
  for _, each in ipairs(vim.split(vim.o.suffixes, ",", { plain = true })) do
    each = each:gsub("^ +", "")
    if #each > 29 or not each:find("^%.?[^., \\]+$") then return nil end
    out[#out + 1] = each
  end
  return out
end

local function parts(pattern)
  local base, rest = pattern:match("^(.-)%*%*/(.+)$")
  if not base or base ~= "" and base:sub(-1) ~= "/" then return nil end
  if pattern:find("[%c`'\"{}\\$]") or pattern:find("//", 1, true) or pattern:find("~", 2, true) then return nil end
  if pattern:sub(1, 1) == "~" and pattern:sub(2, 2) ~= "/" then return nil end
  if ("/" .. pattern .. "/"):find("/../", 1, true) or base:find("[*?%[]") then return nil end
  if rest:find("**", 1, true) or rest:sub(-1) == "/" then return nil end
  if not suffixes() or vim.o.wildignorecase or vim.o.fileignorecase and not rest:find("[*?%[]") then return nil end
  return base, rest
end

local function matches(pattern, is_unfiltered)
  if pattern:find("^[%%#]") then return vim.fn.glob("\\" .. pattern, is_unfiltered or false, true) end
  if not pattern:find("^<%a+>") then return vim.fn.glob(pattern, is_unfiltered or false, true) end
  return vim.tbl_map(function(path) return (path:gsub("^%./<", "<")) end, vim.fn.glob("./" .. pattern, is_unfiltered or false, true))
end

local function escaped(folder) return (vim.fn.escape(folder, "\\*?[]{}`$~'")) end

local function folded(text)
  if not vim.o.fileignorecase then return text end
  return vim.fn.has("nvim-0.13") == 1 and vim.fn.tolower(text) or vim.fn.toupper(text)
end

local function low_priority_test()
  local ends = vim.tbl_map(folded, suffixes())
  return function(path)
    local text = folded(path)
    for _, suffix in ipairs(ends) do if vim.endswith(text, suffix) then return true end end
    return false
  end
end

local STEP = 256

local function in_steps(count, pause, work)
  for first = 1, count, STEP do
    for i = first, math.min(first + STEP - 1, count) do work(i) end
    pause()
  end
end

local function sorted(list, is_before, pause)
  local runs = {}
  for first = 1, #list, STEP do
    local run = vim.list_slice(list, first, math.min(first + STEP - 1, #list))
    table.sort(run, is_before)
    runs[#runs + 1] = run
    pause()
  end
  while #runs > 1 do
    local merged = {}
    for i = 1, #runs, 2 do
      local left, right, out, l, r = runs[i], runs[i + 1] or {}, {}, 1, 1
      in_steps(#left + #right, pause, function(at)
        if r > #right or l <= #left and is_before(left[l], right[r]) then
          out[at], l = left[l], l + 1
        else
          out[at], r = right[r], r + 1
        end
      end)
      merged[#merged + 1] = out
    end
    runs = merged
  end
  return runs[1] or {}
end

local function has_plain_order(path)
  if not path:find("[\128-\255]") then return true end
  if vim.o.fileignorecase then return false end
  for _, at in ipairs(vim.str_utf_pos(path)) do
    if path:byte(at) >= 128 and vim.str_utf_end(path, at) == 0 then return false end
  end
  return true
end

local function ordered(list, pause)
  local keys, first, last, has_low_priority = {}, {}, {}, low_priority_test()
  local is_plain = true
  in_steps(#list, pause, function(i)
    is_plain = is_plain and has_plain_order(list[i])
    keys[list[i]] = folded(list[i]):gsub("/", "\0")
  end)
  if not is_plain then return nil end
  local all = sorted(list, function(a, b)
    if keys[a] ~= keys[b] then return keys[a] < keys[b] end
    return a < b
  end, pause)
  in_steps(#all, pause, function(i) table.insert(has_low_priority(all[i]) and last or first, all[i]) end)
  in_steps(#last, pause, function(i) first[#first + 1] = last[i] end)
  return first
end

local DEPTH = 100

local function folders_in(folder, depth, stack)
  local scan = uv.fs_scandir(folder == "" and "." or folder)
  while scan do
    local name, kind = uv.fs_scandir_next(scan)
    if not name then return true end
    local is_folder = kind == "directory" or kind ~= "file" and (uv.fs_stat(folder .. name) or {}).type == "directory"
    if is_folder and name:sub(1, 1) ~= "." then
      if depth == DEPTH then return false end
      stack[#stack + 1] = { folder .. name .. "/", depth + 1 }
    end
  end
  return true
end

local function walk(base, rest, pause)
  local out, is_too_deep, has_wildcard = {}, false, rest:find("[*?%[]") ~= nil
  local stack = base == "" and { { "", 0 } } or vim.tbl_map(function(path) return { path, 0 } end, matches(base, true))
  while #stack > 0 do
    local folder, depth = unpack(table.remove(stack))
    if depth > 0 or has_wildcard or uv.fs_access(vim.fs.dirname(folder .. rest), "R") then
      vim.list_extend(out, matches(escaped(folder) .. rest))
    end
    is_too_deep = not folders_in(folder, depth, stack) or is_too_deep
    pause()
  end
  if is_too_deep then return nil end
  return ordered(out, pause)
end

local SLICE_MS, LIMIT_MS = 5, 30000
local CHANGED = {}

local function options() return { vim.o.wildignore, vim.o.suffixes, vim.o.fileignorecase, vim.o.wildignorecase } end

local function since(start) return (uv.hrtime() - start) / 1e6 end

local function enter(folder)
  local ok, problem = uv.chdir(folder)
  if not ok then error("glob: cannot return to the working directory " .. folder .. ": " .. problem, 0) end
end

local function direct(pattern)
  local ok, found = pcall(matches, pattern)
  if not ok then error("glob: invalid pattern " .. pattern .. ": " .. tostring(found):gsub("^Vim:", ""), 0) end
  return found
end

function M.refusal(pattern)
  if pattern:find("`", 1, true) then
    return "the pattern must not contain a backtick, because Vim runs the text between backticks as a command"
  end
  if pattern:find("\n", 1, true) then
    return "the pattern must not contain a line break, because a shell can run the text after it as a command"
  end
  local rest = pattern:gsub("%${[%w_]+}", " "):gsub("%$[%w_]+", " ")
  if rest:find("$", 1, true) and rest:find("{", 1, true) then
    return "beside a { outside ${NAME}, every $ must start $NAME or ${NAME}, because a shell can run a command in other ${...} forms;"
      .. " make one call for each {a,b} alternative"
  end
end

function M.expand(pattern, ctx)
  local base, rest = parts(pattern)
  if not base or not (ctx and ctx.await) then return direct(pattern) end
  local folder, before = uv.cwd(), options()
  local outside, began, slice = folder, uv.hrtime(), uv.hrtime()
  local function leave()
    if outside then uv.chdir(outside) end
    outside = nil
  end
  local function pause()
    if since(slice) < SLICE_MS then return end
    if since(began) > LIMIT_MS then error("glob: timed out after 30 s expanding " .. pattern .. "; narrow the pattern", 0) end
    leave()
    ctx.await(function(resume) vim.defer_fn(resume, 0) end)
    if ctx.cancelled and ctx.cancelled() then error("glob: the run was cancelled", 0) end
    outside, slice = uv.cwd(), uv.hrtime()
    if folder then enter(folder) end
    if not vim.deep_equal(before, options()) then error(CHANGED, 0) end
  end
  local ok, found = pcall(walk, base, rest, pause)
  if not ok and found ~= CHANGED then
    leave()
    error(found, 0)
  end
  local direct_ok, list = true, ok and found or nil
  if not list then direct_ok, list = pcall(direct, pattern) end
  leave()
  if not direct_ok then error(list, 0) end
  return list
end

return M
