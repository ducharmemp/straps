local offline = arg[1] == "--offline"
local model = offline and "fixture-model" or vim.env.STRAPS_VISION_MODEL
if not offline then
  assert(vim.env.STRAPS_LIVE_VISION == "1" and model and model:match("%S"),
    "Set STRAPS_LIVE_VISION=1 and STRAPS_VISION_MODEL to send generated images to OpenAI, or pass --offline")
  assert(not arg[1], "Unexpected argument")
end

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")
vim.opt.rtp:prepend(root)
math.randomseed(tonumber(vim.uv.hrtime()))

local function uint(n)
  return string.char(bit.rshift(n, 24), bit.band(bit.rshift(n, 16), 255), bit.band(bit.rshift(n, 8), 255), bit.band(n, 255))
end

local function chunk(kind, bytes)
  local data, crc = kind .. bytes, -1
  for i = 1, #data do
    crc = bit.bxor(crc, data:byte(i))
    for _ = 1, 8 do
      crc = bit.bxor(bit.rshift(crc, 1), bit.band(crc, 1) == 1 and 0xedb88320 or 0)
    end
  end
  return uint(#bytes) .. data .. uint(bit.bnot(crc))
end

local function uncompressed(data)
  local parts, a, b = { "\120\001" }, 1, 0
  for i = 1, #data, 65535 do
    local block = data:sub(i, i + 65534)
    local lo, hi = #block % 256, math.floor(#block / 256)
    parts[#parts + 1] = string.char(i + #block > #data and 1 or 0, lo, hi, 255 - lo, 255 - hi) .. block
    for j = 1, #block do
      a = (a + block:byte(j)) % 65521
      b = (b + a) % 65521
    end
  end
  return table.concat(parts) .. uint(65536 * b + a)
end

local colors = { "red", "green", "blue", "yellow" }
local palette = string.char(255,255,255, 230,0,0, 0,155,0, 0,60,255, 255,225,0, 0,0,0)
local shapes = { "circle", "square", "triangle", "diamond" }
local glyphs = {
  [0] = {14,17,17,17,17,17,14}, {4,12,4,4,4,4,14}, {14,17,1,2,4,8,31}, {30,1,1,14,1,1,30}, {2,6,10,18,31,2,2},
  {31,16,16,30,1,1,30}, {14,16,16,30,17,17,14}, {31,1,2,4,8,8,8}, {14,17,17,14,17,17,14}, {14,17,17,15,1,1,14},
}

local function pixel(cell, x, y)
  if y >= 135 and y < 191 and x >= 80 and x < 120 then
    local row = glyphs[cell.digit][1 + math.floor((y - 135) / 8)]
    return bit.band(row, bit.lshift(1, 4 - math.floor((x - 80) / 8))) ~= 0 and 5 or 0
  end
  x, y = math.abs(x - 100), y - 70
  local inside = { x*x + y*y <= 2500, math.max(x, math.abs(y)) <= 48,
    y <= 50 and x * 2 <= y + 56, x + math.abs(y) <= 56 }
  return inside[cell.shape] and cell.color or 0
end

local function render(cells)
  local rows = {}
  for y = 0, 399 do
    local row = { "\0" }
    for x = 0, 399 do
      local cell = cells[1 + 2 * math.floor(y / 200) + math.floor(x / 200)]
      row[x + 2] = string.char(pixel(cell, x % 200, y % 200))
    end
    rows[y + 1] = table.concat(row)
  end
  return "\137PNG\r\n\26\n" .. chunk("IHDR", uint(400) .. uint(400) .. "\8\3\0\0\0") .. chunk("PLTE", palette)
    .. chunk("IDAT", uncompressed(table.concat(rows))) .. chunk("IEND", "")
end

local function fixture()
  local paint, forms = {1,2,3,4}, {1,2,3,4}
  local cells, answers = {}, {}
  for i = 1, 4 do
    local c = table.remove(paint, math.random(#paint))
    local s = table.remove(forms, math.random(#forms))
    local d = math.random(0, 9)
    cells[i] = { color = c, shape = s, digit = d }
    answers[i] = { colors[c], shapes[s], tostring(d) }
  end
  return render(cells), answers
end

local function score(text, expected)
  local ok, answer = pcall(vim.json.decode, text)
  return ok and vim.deep_equal(answer, expected)
end

local function approve(path, raw, bufnr)
  local used = false
  return function(ctx, source, dest)
    assert(not used and ctx.bufnr == bufnr and source.path == path, "Unexpected image request")
    assert(dest.provider == "openai" and dest.model == model, "Unexpected image destination")
    used = true
    return raw, vim.fs.basename(path)
  end, function() return used end
end

local function filename()
  local hex = vim.uv.random(16):gsub(".", function(c) return ("%02x"):format(c:byte()) end)
  return hex .. ".png"
end

if offline then
  local name = filename()
  assert(#name == 36 and name:match("^%x+%.png$") and name ~= filename())
  local raw, expected = fixture()
  local info = assert(require("straps.png").inspect(raw))
  assert(info.width == 400 and info.height == 400)
  local data = assert(raw:find("IDAT", 1, true)) + 4
  local function sample(i, x, y)
    local offset = (200 * math.floor((i - 1) / 2) + y) * 401 + 1 + 200 * ((i - 1) % 2) + x
    return raw:byte(data + 2 + 5 * (1 + math.floor(offset / 65535)) + offset)
  end
  assert(score(vim.json.encode(expected), expected))
  for i = 1, 4 do
    local color, shape, digit = unpack(expected[i])
    local ink = sample(i, 100, 70)
    assert(colors[ink] == color and ink ~= 0)
    assert(sample(i, 145, 25) == (shape == "square" and ink or 0))
    assert(sample(i, 130, 40) == ((shape == "circle" or shape == "square") and ink or 0))
    assert(sample(i, 145, 115) == ((shape == "triangle" or shape == "square") and ink or 0))
    for row = 1, 7 do
      local bits = 0
      for col = 0, 4 do bits = bits * 2 + (sample(i, 84 + 8 * col, 131 + 8 * row) == 5 and 1 or 0) end
      assert(bits == glyphs[tonumber(digit)][row])
    end
    for field = 1, 3 do
      local wrong = vim.deepcopy(expected)
      wrong[i][field] = field == 3 and tostring((tonumber(wrong[i][field]) + 1) % 10) or expected[i % 4 + 1][field]
      assert(not score(vim.json.encode(wrong), expected))
    end
  end
  local swapped = vim.deepcopy(expected)
  swapped[1], swapped[2] = swapped[2], swapped[1]
  assert(not score(vim.json.encode(swapped), expected))
  assert(not score("invalid", expected))
  local acquire, used = approve("a.png", raw, 1)
  local ctx, source, dest = { bufnr = 1 }, { path = "a.png" }, { provider = "openai", model = model }
  assert(not pcall(acquire, ctx, { path = "b.png" }, dest))
  assert(not pcall(acquire, ctx, source, { provider = "other", model = model }))
  assert(not pcall(acquire, ctx, source, { provider = "openai", model = "other" }))
  assert(not pcall(acquire, { bufnr = 2 }, source, dest))
  assert(not used())
  local bytes, label = acquire(ctx, source, dest)
  assert(bytes == raw and label == "a.png" and used())
  assert(not pcall(acquire, ctx, source, dest))
  print("Offline fixture, score and approval checks passed")
  return
end

local question = [[Read both two by two grids in the order attached. Read each in row order, left to right, top to bottom.
Return a JSON array of two grids. Each grid is an array of four arrays of three strings: lowercase color, lowercase shape,
digit below the shape. Use red, green, blue or yellow and circle, square, triangle or diamond. Return no other text.]]

local tmp = assert(vim.uv.fs_mkdtemp(vim.fn.tempname() .. "XXXXXX"))
local function run()
  vim.api.nvim_set_current_dir(tmp)
  vim.env.XDG_DATA_HOME = tmp .. "/data"
  require("straps").setup({ provider = "openai", openai_model = model, max_turns = 3, session_dir = tmp .. "/sessions",
    context_management = { input_limit = 200000 } })
  dofile(root .. "/plugin/straps.lua")
  local state, loop = require("straps.state"), require("straps.loop")
  local registry = require("straps.registry")
  local permission = require("straps.image_permission")
  local commands = require("straps.image_commands")
  assert(registry.get("tool.view_image"), "Missing view_image")
  registry.define({ name = "hook.confirm", kind = "hook", source = [[return function(name, input, ctx)
    return name == "view_image" and ctx.bufnr == _G.vision_buf and _G.vision_paths[input.path] ~= nil
  end]] })
  for _, mode in ipairs({ "view_image", "StrapsAddImage" }) do
    local buf = state.new_session()
    vim.api.nvim_set_current_buf(buf)
    local dest = assert(require("straps.provider").image_destination(buf, true))
    assert(dest.provider == "openai" and dest.model == model, "Unexpected image destination")
    vim.b[buf].straps_tool_filter = { "view_image" }
    local paths, checks, expected, acquisitions = {}, {}, {}, {}
    for i = 1, 2 do
      local raw, grid = fixture()
      while i == 2 and grid[1][1] == expected[1][1][1] do raw, grid = fixture() end
      expected[i] = grid
      local path = tmp .. "/" .. filename()
      paths[i] = path
      acquisitions[path], checks[i] = approve(path, raw, buf)
    end
    local next_path = 1
    permission.acquire = function(ctx, source, target)
      assert(source.path == paths[next_path], "Unexpected fixture order")
      next_path = next_path + 1
      return assert(acquisitions[source.path], "Unexpected fixture")(ctx, source, target)
    end
    _G.vision_buf, _G.vision_paths = buf, mode == "view_image" and acquisitions or {}
    local prompt = mode == "view_image" and "Call view_image once for each path in order: " .. table.concat(paths, ", ") .. ". " or ""
    state.append_text(buf, prompt .. question)
    if mode == "StrapsAddImage" then
      for i, path in ipairs(paths) do
        vim.cmd("StrapsAddImage " .. vim.fn.fnameescape(path))
        assert(vim.wait(10000, function() return not commands.pending(buf) end) and checks[i](), "Attachment failed")
      end
    end
    loop.start(buf)
    assert(vim.wait(180000, function() return not loop.running(buf) end), "Vision request timed out")
    assert(checks[1]() and checks[2](), mode .. " did not acquire both fixtures")
    local messages = state.messages(buf)
    local last = messages[#messages]
    local answer = last.content[#last.content]
    assert(last.role == "assistant" and answer.type == "text", mode .. " produced no answer")
    assert(score(answer.text, expected), mode .. " failed exact match")
    print(model .. " " .. mode .. " matched all eight cells in order")
    require("straps.attachments").purge(buf)
  end
end

local ok, err = pcall(run)
vim.api.nvim_set_current_dir(root)
assert(vim.fn.delete(tmp, "rf") == 0, "Could not remove " .. tmp)
if not ok then error(err, 0) end
