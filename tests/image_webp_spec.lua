vim.opt.rtp:prepend(vim.fn.getcwd())
local processing = require("straps.image_processing")
local ctx = { on_cancel = function() end }
function ctx.await(start)
  local result
  start(function(meta, err) result = { meta, err } end)
  if not vim.wait(12000, function() return result end) then error("The image check did not finish") end
  return result[1], result[2]
end

local lossy = vim.base64.decode("UklGRjoAAABXRUJQVlA4IC4AAACwAQCdASoCAAEAAgA0JaACdAEO/gLsAM4+b/zhItX/zYH/t5/4I96RV6u8gAAA")
local lossless = vim.base64.decode("UklGRh4AAABXRUJQVlA4TBEAAAAvAQAAAA+w//Mf8x8VMqL/AQA=")
local alpha = vim.base64.decode("UklGRmAAAABXRUJQVlA4WAoAAAAQAAAAAQAAAAAAQUxQSAMAAAAAQP8AVlA4IDYAAABwAgCdASoCAAEAAgA0JaACdLoB+AH4AAMyrEZgAM4+b/zhItX/1ODBz5+UR/6MG/yi+WMAAAA=")
local transparent = vim.base64.decode("UklGRh4AAABXRUJQVlA4TBIAAAAvAQAAEA+w//MfD/qPChnR/wA=")
local function replace(raw, pos, bytes)
  return raw:sub(1, pos - 1) .. bytes .. raw:sub(pos + #bytes)
end
local function append(raw, chunk)
  return replace(raw .. chunk, 5, string.char(#raw + #chunk - 8))
end
local metadata = append(replace(alpha, 21, "\20"), "XMP \2\0\0\0ok")
for name, raw in pairs({ VP8 = lossy, VP8L = lossless, ALPH = alpha, transparent = transparent, metadata = metadata }) do
  it("preserves " .. name, function()
    local meta = processing.await(raw, ctx)
    assert.same({ "image/webp", 2, 1, true }, { meta.media_type, meta.width, meta.height, vim.base64.decode(meta.encoded) == raw })
  end)
end

for name, raw in pairs({
  padded_alpha = replace(alpha, 39, "\1"),
  short_alpha = replace(replace(replace(alpha:sub(1, 40) .. alpha:sub(43), 5, "\94"), 35, "\2"), 39, "\1"),
  padded_lossless = replace(replace(lossless:sub(1, 27) .. "\0", 5, "\20"), 17, "\7"),
  short_lossless = replace(replace(lossless:sub(1, 26), 5, "\18"), 17, "\6"),
  size = lossy .. "x", signature = replace(lossless, 9, "WAVE"), chunk = replace(lossy, 17, "\255"),
  padding = replace(lossless, #lossless, "x"), animation = replace(alpha, 21, "\18"),
  frame = append(alpha, "ANMF\2\0\0\0xx"), duplicate = append(lossy, lossy:sub(13)),
  mixed = append(lossy, lossless:sub(13)), canvas = replace(alpha, 25, "\2"),
  alpha_size = replace(alpha, 35, "\4"), flags = replace(alpha, 21, "\0"),
  alpha_control = replace(alpha, 39, "\2"), reserved = replace(alpha, 22, "\1"),
  metadata_flag = replace(metadata, 21, "\16"), interframe = replace(lossy, 21, "\177"),
  partition = replace(lossy, 22, "\255"), sync = replace(lossy, 24, "x"),
  version = replace(lossless, 25, "\32"), lossless_signature = replace(lossless, 21, "x"),
  zero_width = replace(lossy, 27, "\0"), side = replace(lossy, 27, "\1\32"),
  pixels = replace(lossy, 27, "\1\16\0\16"), missing = replace(alpha:sub(1, 30), 5, "\22"),
}) do
  it("rejects invalid WebP: " .. name, function()
    assert.has_error(function() processing.await(raw, ctx) end, "Choose a valid PNG, JPEG or static WebP within the image limits")
  end)
end
