local M = {}

local function parse_ipv4(text)
  local octets = { text:match("^([0-9]+)%.([0-9]+)%.([0-9]+)%.([0-9]+)$") }
  if #octets ~= 4 then return nil end
  local bytes = {}
  for i, octet in ipairs(octets) do
    if #octet > 3 or (#octet > 1 and octet:sub(1, 1) == "0") then return nil end
    local value = tonumber(octet)
    if value > 255 then return nil end
    bytes[i] = value
  end
  return bytes
end

local function parse_groups(text, allow_ipv4_tail)
  local bytes = {}
  if text == "" then return bytes end
  local parts = vim.split(text, ":", { plain = true })
  for i, part in ipairs(parts) do
    if part:match("^[0-9A-Fa-f]+$") and #part <= 4 then
      local value = tonumber(part, 16)
      bytes[#bytes + 1] = math.floor(value / 256)
      bytes[#bytes + 1] = value % 256
    elseif allow_ipv4_tail and i == #parts then
      local tail = parse_ipv4(part)
      if not tail then return nil end
      for _, byte in ipairs(tail) do bytes[#bytes + 1] = byte end
    else
      return nil
    end
  end
  return bytes
end

local function parse_ipv6(text)
  local first = text:find("::", 1, true)
  if not first then
    local bytes = parse_groups(text, true)
    return bytes and #bytes == 16 and bytes or nil
  end
  local head, tail = parse_groups(text:sub(1, first - 1), false), parse_groups(text:sub(first + 2), true)
  if not head or not tail or #head + #tail > 14 then return nil end
  local bytes = {}
  for _, byte in ipairs(head) do bytes[#bytes + 1] = byte end
  for _ = 1, 16 - #head - #tail do bytes[#bytes + 1] = 0 end
  for _, byte in ipairs(tail) do bytes[#bytes + 1] = byte end
  return bytes
end

function M.parse(text)
  if type(text) ~= "string" then return nil end
  local bytes = parse_ipv4(text)
  if bytes then return "ipv4", bytes end
  bytes = parse_ipv6(text)
  if bytes then return "ipv6", bytes end
  return nil
end

local function internal_ipv4(a, b)
  if a == 0 or a == 10 or a == 127 or a >= 224 then return true end
  if a == 100 and b >= 64 and b <= 127 then return true end
  if a == 169 and b == 254 then return true end
  if a == 172 and b >= 16 and b <= 31 then return true end
  if a == 192 and b == 168 then return true end
  if a == 198 and (b == 18 or b == 19) then return true end
  return false
end

local function has_prefix(bytes, prefix)
  for i, byte in ipairs(prefix) do
    if bytes[i] ~= byte then return false end
  end
  return true
end

local IPV4_MAPPED = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff }
local NAT64 = { 0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0 }
local UNSPECIFIED_OR_LOOPBACK = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }

function M.internal(text)
  local family, bytes = M.parse(text)
  if not family then return nil end
  if family == "ipv4" then return internal_ipv4(bytes[1], bytes[2]) end
  if has_prefix(bytes, UNSPECIFIED_OR_LOOPBACK) and bytes[16] <= 1 then return true end
  if bytes[1] == 0xfc or bytes[1] == 0xfd or bytes[1] == 0xff then return true end
  if bytes[1] == 0xfe and bytes[2] >= 0x80 and bytes[2] <= 0xbf then return true end
  if has_prefix(bytes, IPV4_MAPPED) or has_prefix(bytes, NAT64) then return internal_ipv4(bytes[13], bytes[14]) end
  return false
end

return M
