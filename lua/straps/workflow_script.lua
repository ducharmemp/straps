local function ordered(t)
  local keys = {}
  for key in pairs(t) do
    local kind = type(key)
    assert(kind == "number" or kind == "string" or kind == "boolean", "pairs expects number, string or boolean keys")
    keys[#keys + 1] = key
  end
  table.sort(keys, function(a, b)
    if type(a) ~= type(b) then return type(a) < type(b) end
    if type(a) == "boolean" then return not a and b end
    return a < b
  end)
  local i = 0
  return function()
    i = i + 1
    local key = keys[i]
    if key ~= nil then return key, t[key] end
  end
end

local function encode(item)
  if type(item) ~= "table" then return vim.json.encode(item) end
  local list, parts = vim.islist(item), {}
  for key, value in ordered(item) do
    assert(list or type(key) == "string", "step.each items must be JSON values")
    parts[#parts + 1] = list and encode(value) or vim.json.encode(key) .. ":" .. encode(value)
  end
  local body = table.concat(parts, ",")
  return list and "[" .. body .. "]" or "{" .. body .. "}"
end

local function item_ids(items)
  local ids, counts, seen = {}, {}, {}
  for i, item in ipairs(items) do
    local id
    if type(item) == "table" then id = item.id end
    if id == nil then
      local hash = vim.fn.sha256(encode(item))
      counts[hash] = (counts[hash] or 0) + 1
      id = hash .. ":" .. counts[hash]
    end
    assert(type(id) == "string" and id ~= "", "step.each expects a nonempty string id")
    assert(not seen[id], "duplicate step.each item id: " .. id)
    ids[i], seen[id] = id, true
  end
  return ids
end

local function steps()
  local current = { scope = {}, names = {} }
  local step = {}

  local function reserve(name)
    assert(type(name) == "string" and name ~= "", "expected a nonempty step name")
    assert(not current.names[name], "duplicate step name: " .. name)
    current.names[name] = true
  end

  local function request(kind, name, input)
    local leaf = { kind = kind, name = name, input = vim.deepcopy(input), scope = current.scope }
    local results = coroutine.yield({ leaf })
    return results[1]
  end

  for _, kind in ipairs({ "spawn", "fanout", "check" }) do
    step[kind] = function(name, input)
      assert(kind ~= "check" or #current.scope == 0, "step.check inside step.each")
      assert(type(input) == "table", "step." .. kind .. " expects a table")
      reserve(name)
      return request(kind, name, input)
    end
  end

  function step.each(name, items, fn)
    assert(vim.islist(items) and type(fn) == "function", "step.each expects a list and a function")
    reserve(name)
    local ids, outer, active, values = item_ids(items), current, {}, {}
    request("begin", name, { ids = ids })
    for i, id in ipairs(ids) do
      local scope = { unpack(outer.scope) }
      scope[#scope + 1] = { name = name, id = id }
      active[i] = { co = coroutine.create(function() return fn(items[i], i) end), index = i, scope = scope, names = {} }
    end
    while #active > 0 do
      local batch, waiting = {}, {}
      for _, item in ipairs(active) do
        current = item
        local ok, result = coroutine.resume(item.co, item.results)
        current = outer
        if not ok then error(result, 0) end
        if coroutine.status(item.co) == "dead" then
          if result == nil then result = vim.NIL end
          values[item.index] = result
        else
          item.first = #batch + 1
          for _, leaf in ipairs(result) do batch[#batch + 1] = leaf end
          item.last = #batch
          waiting[#waiting + 1] = item
        end
      end
      active = waiting
      if #batch > 0 then
        local results = coroutine.yield(batch)
        for _, item in ipairs(active) do item.results = vim.list_slice(results, item.first, item.last) end
      end
    end
    request("end", name, { ids = ids })
    return values
  end
  return step
end
local function scalar(value)
  local kind = type(value)
  assert(kind ~= "table" and kind ~= "function", "cannot convert a " .. kind .. " to a workflow string")
  return tostring(value)
end

local function format(pattern, ...)
  assert(type(pattern) == "string", "string.format expects a format string")
  assert(not pattern:gsub("%%%%", ""):find("%%[-+ #0-9.]*p"), "workflow strings cannot include pointers")
  for i = 1, select("#", ...) do scalar(select(i, ...)) end
  return string.format(pattern, ...)
end

local function run(ctx, source, args, dispatch)
  local numbers = vim.deepcopy(math)
  numbers.random, numbers.randomseed = nil, nil
  local strings = vim.deepcopy(string)
  strings.format = format
  local env = {
    args = vim.deepcopy(args), step = steps(), assert = assert, error = error, ipairs = ipairs, pairs = ordered,
    pcall = pcall, xpcall = xpcall, select = select, tonumber = tonumber, tostring = scalar, type = type, unpack = unpack,
    math = numbers, string = strings,
    table = { concat = table.concat, insert = table.insert, remove = table.remove, sort = table.sort, move = table.move },
  }
  local script = assert(load(source, "workflow", "t", env))
  local co = coroutine.create(script)
  local results
  while true do
    assert(not ctx.cancelled or not ctx.cancelled(), "workflow cancelled")
    local ok, result = coroutine.resume(co, results)
    if not ok then error(result, 0) end
    if coroutine.status(co) == "dead" then return result end
    ctx.await(vim.schedule)
    assert(not ctx.cancelled or not ctx.cancelled(), "workflow cancelled")
    vim.json.encode(result)
    local replies = dispatch(result)
    assert(vim.islist(replies) and #replies == #result, "expected one result per workflow step")
    results = vim.deepcopy(replies)
  end
end

return { run = run }
