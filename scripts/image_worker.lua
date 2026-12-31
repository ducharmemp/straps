local png = dofile(vim.fn.fnamemodify(arg[0], ":p:h:h") .. "/lua/straps/png.lua")

local function word(data, p)
  return data:byte(p) * 256 + data:byte(p + 1)
end

local function scan_end(data, p, interval)
  local start, restart = p, 0xd0
  while true do
    local marker = data:find("\255", p, true)
    if not marker then return end
    p = marker + 1
    while data:byte(p) == 0xff do p = p + 1 end
    local code = data:byte(p)
    if not code then return end
    if code >= 0xd0 and code <= 0xd7 then
      if interval == 0 or code ~= restart or marker == start then return end
      restart = 0xd0 + (restart + 1) % 8
      start = p + 1
    elseif code ~= 0 then
      if marker > start then return marker end
      return
    end
    p = p + 1
  end
end

local function jpeg(data)
  local p, interval, components, scanned = 3, 0, {}, {}
  local quantizers, huffman = {}, {}
  local width, height, progressive
  for _ = 1, 8192 do
    if data:byte(p) ~= 0xff then return end
    repeat p = p + 1 until data:byte(p) ~= 0xff
    local code = data:byte(p)
    if code == 0xd9 then
      if p ~= #data or not width then return end
      for id in pairs(components) do if not scanned[id] then return end end
      return { width = width, height = height }
    end
    if p + 2 > #data then return end
    local length = word(data, p + 1)
    local next_marker = p + 1 + length
    if length < 2 or next_marker > #data then return end
    p = p + 3
    if code == 0xc0 or code == 0xc2 then
      if width or length < 11 or data:byte(p) ~= 8 then return end
      progressive = code == 0xc2
      height, width = word(data, p + 1), word(data, p + 3)
      if width == 0 or height == 0 or width > png.MAX_SIDE or height > png.MAX_SIDE or width * height > png.MAX_PIXELS then return end
      local count = data:byte(p + 5)
      if (count ~= 1 and count ~= 3 and count ~= 4) or length ~= 8 + count * 3 then return end
      for i = p + 6, next_marker - 1, 3 do
        local id, sampling, quant = data:byte(i, i + 2)
        local h, v = math.floor(sampling / 16), sampling % 16
        if components[id] or h < 1 or h > 4 or v < 1 or v > 4 or quant > 3 then return end
        components[id] = quant
      end
    elseif code == 0xda then
      if not width or length < 8 then return end
      local count, seen = data:byte(p), {}
      if length ~= 6 + count * 2 then return end
      local first, last, approx = data:byte(next_marker - 3, next_marker - 1)
      local high, low = math.floor(approx / 16), approx % 16
      if progressive then
        if first > last or last > 63 or (first == 0 and last ~= 0) or (first > 0 and count ~= 1) then return end
        if low > 13 or (high ~= 0 and high ~= low + 1) then return end
      elseif first ~= 0 or last ~= 63 or approx ~= 0 then return end
      for i = p + 1, next_marker - 4, 2 do
        local id, tables = data:byte(i, i + 1)
        if not components[id] or seen[id] or tables > 0x33 or tables % 16 > 3 then return end
        if not quantizers[components[id]] then return end
        if first == 0 and high == 0 and not huffman[math.floor(tables / 16)] then return end
        if last > 0 and not huffman[16 + tables % 16] then return end
        if first > 0 and not scanned[id] then return end
        local levels = scanned[id] or {}
        for coefficient = first, last do
          local previous = levels[coefficient]
          if high == 0 then
            if previous ~= nil then return end
          elseif previous ~= high then return end
          levels[coefficient] = low
        end
        scanned[id], seen[id] = levels, true
      end
      next_marker = scan_end(data, next_marker, interval)
      if not next_marker then return end
    elseif code == 0xdd then
      if length ~= 4 then return end
      interval = word(data, p)
    elseif code == 0xdb or code == 0xc4 then
      if length == 2 then return end
      while p < next_marker do
        local info = data:byte(p)
        if info > 0x13 or info % 16 > 3 then return end
        if code == 0xdb then
          quantizers[info % 16] = true
          p = p + (info < 16 and 65 or 129)
        else
          if p + 16 >= next_marker then return end
          local symbols = 0
          for i = p + 1, p + 16 do symbols = symbols + data:byte(i) end
          if symbols == 0 or symbols > 256 then return end
          huffman[info] = true
          p = p + 17 + symbols
        end
      end
      if p ~= next_marker then return end
    elseif code ~= 0xfe and (code < 0xe0 or code > 0xef) then return end
    p = next_marker
  end
end

local function webp(data)
  local function le(pos, count)
    local value = 0
    for i = pos + count - 1, pos, -1 do value = value * 256 + data:byte(i) end
    return value
  end
  if data:sub(9, 12) ~= "WEBP" or le(5, 4) ~= #data - 8 then return end
  local pos, seen, features = 13, {}, 0
  local flags, canvas_w, canvas_h, width, height
  local metadata = { ICCP = 32, EXIF = 8, ["XMP "] = 4 }
  while pos <= #data do
    if pos + 7 > #data then return end
    local tag, size, start = data:sub(pos, pos + 3), le(pos + 4, 4), pos + 8
    pos = start + size + size % 2
    if pos > #data + 1 or (size % 2 == 1 and data:byte(pos - 1) ~= 0) then return end
    if seen[tag] or size == 0 then return end
    seen[tag] = true
    if tag == "VP8X" then
      if start ~= 21 or size ~= 10 then return end
      flags = le(start, 4)
      if flags > 60 or flags % 4 ~= 0 then return end
      canvas_w, canvas_h = le(start + 4, 3) + 1, le(start + 7, 3) + 1
    elseif tag == "VP8 " then
      if width or size <= 10 or data:sub(start + 3, start + 5) ~= "\157\1\42" then return end
      local header = le(start, 3)
      local partition = math.floor(header / 32)
      if bit.band(header, 25) ~= 16 or partition == 0 or partition >= size - 10 then return end
      width, height = le(start + 6, 2), le(start + 8, 2)
    elseif tag == "VP8L" then
      if width or seen.ALPH or size < 8 or data:byte(start) ~= 47 then return end
      local header = le(start + 1, 4)
      if header >= 2 ^ 29 then return end
      width, height = header % 16384 + 1, math.floor(header / 16384) % 16384 + 1
      if header >= 2 ^ 28 then features = features + 16 end
    elseif tag == "ALPH" then
      if not flags or width or size < 2 then return end
      local control = data:byte(start)
      if control >= 32 or control % 4 > 1 then return end
      if control % 4 == 0 and size ~= 1 + canvas_w * canvas_h then return end
      if control % 4 == 1 and size < 4 then return end
      features = features + 16
    elseif metadata[tag] then
      if not flags or (tag == "ICCP" and (width or seen.ALPH)) then return end
      features = features + metadata[tag]
    else
      return
    end
  end
  if not width or width == 0 or height == 0 or width > png.MAX_SIDE or height > png.MAX_SIDE or width * height > png.MAX_PIXELS then return end
  if flags and (width ~= canvas_w or height ~= canvas_h or features ~= flags) then return end
  return { width = width, height = height }
end
local data = io.stdin:read(png.MAX_BYTES + 1)
if not data or #data > png.MAX_BYTES then return end
local kind, meta
if data:sub(1, 2) == "\255\216" then
  kind, meta = "jpeg", jpeg(data)
elseif data:sub(1, 4) == "RIFF" then
  kind, meta = "webp", webp(data)
else
  kind, meta = "png", png.inspect(data)
end
if not meta then return end
local encoded = vim.base64.encode(data)
io.stdout:write(kind, " ", meta.width, " ", meta.height, " ", vim.fn.sha256(encoded), "\n", encoded)
