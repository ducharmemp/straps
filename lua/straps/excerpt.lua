local M = {}

M.line_bytes = 2000
M.diagnostics_reserve = 8192

local LINE_OVERHEAD = 12
local CUT_OVERHEAD = 60
local NOTE_BYTES = 200

local function is_continuation(byte) return byte ~= nil and byte >= 0x80 and byte < 0xC0 end

local function cut_end(data, stop, floor)
  local at = stop
  while at > floor and stop - at < 4 and is_continuation(data:byte(at + 1)) do at = at - 1 end
  return is_continuation(data:byte(at + 1)) and stop or at
end

local function cut_start(data, start)
  local at = start
  while at - start < 4 and is_continuation(data:byte(at)) do at = at + 1 end
  return is_continuation(data:byte(at)) and start or at
end

function M.budget(limit)
  return math.max(limit - M.diagnostics_reserve, math.floor(limit / 2))
end

function M.kept(handle)
  return handle and (handle .. " holds all of it") or "the full data was not kept"
end

function M.clip(data, budget, kept)
  if #data <= budget then return data end
  local half = math.max(0, math.floor((budget - NOTE_BYTES) / 2))
  local stop = cut_end(data, half, 0)
  local start = cut_start(data, #data - half + 1)
  return ("%s\n[straps: %d bytes omitted; %s]\n%s"):format(data:sub(1, stop), start - stop - 1, kept, data:sub(start))
end

function M.selector(input)
  for _, key in ipairs({ "head", "tail" }) do
    local n = input[key]
    if n ~= nil and (type(n) ~= "number" or n < 1 or n ~= math.floor(n) or n == math.huge) then
      return nil, key .. " must be a positive integer"
    end
  end
  local match = input.match
  if match ~= nil and (type(match) ~= "string" or match == "" or match:find("\n", 1, true)) then
    return nil, "match must be a non-empty string without a newline"
  end
  if input.lines ~= nil then
    if input.head or input.tail or match then return nil, "lines cannot be combined with head, tail or match" end
    local text = type(input.lines) == "string" and input.lines or ""
    local first, last = text:match("^(%d+)%-(%d+)$")
    if not first then first = text:match("^%d+$") last = first end
    first, last = tonumber(first), tonumber(last)
    if not first or first < 1 or last < first then return nil, 'lines must be a range such as "120-180"' end
    return { first = first, last = last }
  end
  if not (input.head or input.tail or match) then return { head = 10, tail = 10 } end
  return { head = input.head, tail = input.tail, match = match }
end

local function shown_line(data, number, start, stop)
  if stop - start + 1 <= M.line_bytes then return number .. "\t" .. data:sub(start, stop) end
  local cut = cut_end(data, start + M.line_bytes - 1, start)
  return ("%d\t%s [straps: line cut, %d bytes in all]"):format(number, data:sub(start, cut), stop - start + 1)
end

function M.select(data, selector, budget, kept)
  local half = math.max(0, math.floor((budget - NOTE_BYTES) / 2))
  local first, last = selector.first or 1, selector.last or math.huge
  local head = selector.head or (selector.tail and 0 or math.huge)
  local ring_limit = head == 0 and math.max(0, budget - NOTE_BYTES) or half
  local tail = selector.tail or math.huge
  local front, front_bytes, front_open = {}, 0, true
  local capacity = math.floor(ring_limit / LINE_OVERHEAD) + 2
  local numbers, starts, stops = {}, {}, {}
  local oldest, newest, ring_bytes = 1, 0, 0
  local function cost(start, stop)
    local length = stop - start + 1
    return LINE_OVERHEAD + (length > M.line_bytes and M.line_bytes + CUT_OVERHEAD or length)
  end
  local function drop_oldest()
    local slot = oldest % capacity
    ring_bytes = ring_bytes - cost(starts[slot], stops[slot])
    oldest = oldest + 1
  end
  local match = selector.match
  local match_at = match and data:find(match, 1, true)
  local size, position, line, selected = #data, 1, 0, 0
  while position <= size do
    local newline = data:find("\n", position, true)
    local stop = newline and newline - 1 or size
    line = line + 1
    if match and match_at and match_at < position then match_at = data:find(match, position, true) end
    if line >= first and line <= last and (not match or (match_at and match_at <= stop)) then
      selected = selected + 1
      local bytes = cost(position, stop)
      if front_open and selected <= head and front_bytes + bytes <= half then
        front[#front + 1] = shown_line(data, line, position, stop)
        front_bytes = front_bytes + bytes
      elseif selector.tail or selected <= head then
        front_open = false
        newest = newest + 1
        local slot = newest % capacity
        numbers[slot], starts[slot], stops[slot] = line, position, stop
        ring_bytes = ring_bytes + bytes
        while oldest <= newest and (ring_bytes > ring_limit or newest - oldest + 1 > tail) do drop_oldest() end
      end
    end
    position = stop + 2
  end
  local out = front
  local omitted = selected - #front - (newest - oldest + 1)
  if omitted > 0 then
    out[#out + 1] = ("[straps: %d %s not shown; %s]"):format(omitted,
      (match and "matching " or "") .. (omitted == 1 and "line" or "lines"), kept)
  end
  for index = oldest, newest do
    local slot = index % capacity
    out[#out + 1] = shown_line(data, numbers[slot], starts[slot], stops[slot])
  end
  return table.concat(out, "\n"), line, selected
end

return M
