local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
local processing = require("straps.image_processing")
local png = vim.base64.decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPoYPgPAAKbAYjX0i0PAAAAAElFTkSuQmCC")
local soi, eoi = "\255\216", "\255\217"
local frame = "\255\192\0\11\8\0\2\0\3\1\1\17\0"
local scan = "\255\218\0\8\1\1\0"
local baseline = scan .. "\0\63\0"
local tables = "\255\219\0\67\0" .. string.rep("\1", 64)
local huffman = "\1" .. string.rep("\0", 16)
tables = tables .. "\255\196\0\38\0" .. huffman .. "\16" .. huffman
local jpeg = soi .. tables .. frame .. baseline .. "\63" .. eoi
local function band(first, last, high, low)
  return scan .. string.char(first, last, high * 16 + low, 127)
end
local header = soi .. tables .. frame:gsub("\192", "\194")
local dc = band(0, 0, 0, 1)
local refine = band(0, 0, 1, 0)
local ac = band(1, 63, 0, 0)
local progressive = header .. dc .. ac .. refine .. eoi

local function await(start)
  local answered, value, err
  start(function(v, e) answered, value, err = true, v, e end)
  if not vim.wait(12000, function() return answered end) then error("Worker did not finish") end
  return value, err
end
local ctx = { await = await, on_cancel = function() end }

for name, raw in pairs({ PNG = png, baseline = jpeg, progressive = progressive }) do
  describe(name, function()
    local meta
    setup(function() meta = processing.await(raw, ctx) end)
    it("reports the media type", function() assert.equals(raw == png and "image/png" or "image/jpeg", meta.media_type) end)
    it("counts input bytes", function() assert.equals(#raw, meta.bytes) end)
    it("reads the width", function() assert.equals(raw == png and 1 or 3, meta.width) end)
    it("reads the height", function() assert.equals(raw == png and 1 or 2, meta.height) end)
    it("preserves the input", function() assert.equals(vim.base64.encode(raw), meta.encoded) end)
    it("hashes the base64 text", function() assert.equals(vim.fn.sha256(vim.base64.encode(raw)), meta.digest) end)
  end)
end

for name, raw in pairs({
  ["a bad PNG checksum"] = png:sub(1, -2) .. "x",
  ["a truncated JPEG"] = jpeg:sub(1, -2),
  ["bytes after EOI"] = jpeg .. "private",
  ["missing tables"] = soi .. frame .. baseline .. "x" .. eoi,
  ["a second frame"] = soi .. tables .. frame .. frame .. baseline .. "x" .. eoi,
  ["a missing scan"] = soi .. tables .. frame .. eoi,
  ["a repeated DC refinement"] = header .. dc .. ac .. refine .. refine .. eoi,
  ["a skipped DC level"] = header .. band(0, 0, 0, 2) .. ac .. refine .. eoi,
  ["overlapping initial AC scans"] = header .. dc .. band(1, 5, 0, 0) .. band(5, 63, 0, 0) .. refine .. eoi,
  ["an AC refinement before coefficient 63"] = header .. dc .. band(1, 62, 0, 1) .. band(1, 63, 1, 0) .. refine .. eoi,
  ["an empty scan"] = soi .. tables .. frame .. baseline .. eoi,
  ["a segment past EOF"] = soi .. "\255\224\255\255" .. jpeg:sub(3),
  ["an unknown component"] = soi .. tables .. frame .. "\255\218\0\8\1\2\0\0\63\0x" .. eoi,
  ["a side over 8192"] = soi .. tables .. frame:sub(1, 5) .. "\32\1" .. frame:sub(8) .. baseline .. "x" .. eoi,
  ["too many pixels"] = soi .. tables .. frame:sub(1, 5) .. "\32\0\32\0" .. frame:sub(10) .. baseline .. "x" .. eoi,
  ["unknown data"] = "private\npath",
}) do
  it("rejects " .. name, function()
    assert.has_error(function() processing.await(raw, ctx) end, "Choose a valid PNG, JPEG or static WebP within the image limits")
  end)
end

it("rejects an input over 4 MiB", function()
  assert.has_error(function() processing.await(string.rep("x", 4194305), ctx) end, "Choose a nonempty PNG, JPEG or static WebP up to 4 MiB")
end)

it("resumes the caller on cancellation", function()
  local cancel = { await = await, on_cancel = function(stop) stop() end }
  assert.has_error(function() processing.await(png, cancel) end, "Image processing stopped")
end)

describe("worker failures", function()
  local system = vim.system
  after_each(function() vim.system = system end)
  it("hides the spawn error", function()
    vim.system = function() error("private path") end
    assert.has_error(function() processing.await(png, ctx) end, "Could not process the image")
  end)
  it("kills a worker that exceeds the output limit", function()
    local signal, collect
    vim.system = function(_, opts)
      collect = opts.stdout
      return { kill = function(_, s) signal = s end }
    end
    processing.process(png, function() end)
    collect(nil, string.rep("x", 1024))
    assert.equals(9, signal)
  end)
  it("ignores a late exit after cancellation", function()
    local exit, called
    vim.system = function(_, _, callback)
      exit = callback
      return { kill = function() end }
    end
    local stop = processing.process(png, function() called = true end)
    stop()
    exit({ code = 1, signal = 0 })
    await(function(resolve) vim.schedule(resolve) end)
    assert.is_nil(called)
  end)
end)
