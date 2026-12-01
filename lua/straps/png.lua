local M = { MAX_BYTES = 4194304, MAX_SIDE = 8192, MAX_PIXELS = 16777216 }

local signature = "\137PNG\r\n\26\n"
local function uint(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  return ((a * 256 + b) * 256 + c) * 256 + d
end

local crc_table = {}
for i = 0, 255 do
  local c = i
  for _ = 1, 8 do
    c = bit.bxor(bit.rshift(c, 1), bit.band(c, 1) == 1 and 0xedb88320 or 0)
  end
  crc_table[i] = c
end

local depths = { [0] = {1, 2, 4, 8, 16}, [2] = {8, 16}, [3] = {1, 2, 4, 8}, [4] = {8, 16}, [6] = {8, 16} }
function M.inspect(data)
  if type(data) ~= "string" or #data > M.MAX_BYTES then return nil, "PNG must be at most 4 MiB" end
  if data:sub(1, 8) ~= signature then return nil, "Expected PNG signature" end
  local p, chunks, idat_bytes = 9, 0, 0
  local width, height, color, depth, palette, idat, ended
  while p + 11 <= #data do
    local n, kind = uint(data, p), data:sub(p + 4, p + 7)
    local stop = p + n + 8
    chunks = chunks + 1
    if stop + 3 > #data or chunks > 8192 or not kind:match("^[A-Za-z][A-Za-z][A-Z][A-Za-z]$") then break end
    local c = -1
    for i = p + 4, stop - 1 do
      c = bit.bxor(bit.rshift(c, 8), crc_table[bit.band(bit.bxor(c, data:byte(i)), 255)])
    end
    if bit.bnot(c) ~= bit.tobit(uint(data, stop)) then return nil, "PNG checksum mismatch" end
    if kind == "IHDR" then
      if chunks ~= 1 or n ~= 13 then break end
      width, height = uint(data, p + 8), uint(data, p + 12)
      if width == 0 or height == 0 or width > M.MAX_SIDE or height > M.MAX_SIDE or width * height > M.MAX_PIXELS then
        return nil, "PNG dimensions exceed the allowed range"
      end
      local compression, filter, interlace
      depth, color, compression, filter, interlace = data:byte(p + 16, p + 20)
      if not vim.tbl_contains(depths[color] or {}, depth) or compression ~= 0 or filter ~= 0 or interlace > 1 then break end
    elseif not width then break
    elseif kind == "PLTE" then
      if palette or idat or n < 3 or n > 768 or n % 3 ~= 0 or color == 0 or color == 4 or (color == 3 and n > 3 * 2 ^ depth) then break end
      palette = true
    elseif kind == "IDAT" then
      if ended or (color == 3 and not palette) then break end
      idat, idat_bytes = true, idat_bytes + n
    elseif kind == "IEND" then
      if idat_bytes == 0 or n ~= 0 or stop + 3 ~= #data then break end
      return {width = width, height = height, bytes = #data}
    elseif kind:match("^[A-Z]") or kind == "acTL" or kind == "fcTL" or kind == "fdAT" then
      return nil, "Unsupported PNG chunk"
    elseif idat then ended = true end
    p = stop + 4
  end
  return nil, "Invalid PNG structure"
end

return M
