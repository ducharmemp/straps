local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
local png = require("straps.png")
local decode = vim.base64.decode
local sample = decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPoYPgPAAKbAYjX0i0PAAAAAElFTkSuQmCC")

describe("PNG envelope", function()
  it("reports pixel dimensions and compressed size from the file", function()
    assert.same({ width = 1, height = 1, bytes = 69 }, png.inspect(sample))
  end)
  for name, data in pairs({
    checksum = sample:sub(1, 42) .. "!" .. sample:sub(44), signature = "gif", truncated = sample:sub(1, -2),
    trailing = sample .. "hidden", too_large = string.rep("x", 4194305), absent_data = sample:sub(1, 33) .. sample:sub(-12),
    zero_width = decode("iVBORw0KGgoAAAANSUhEUgAAAAAAAAABCAIAAAB/tTjgAAAADElEQVR4nGPoYPgPAAKbAYjX0i0PAAAAAElFTkSuQmCC"),
    width_limit = decode("iVBORw0KGgoAAAANSUhEUgAAIAEAAAABCAIAAAAW69wJAAAADElEQVR4nGPoYPgPAAKbAYjX0i0PAAAAAElFTkSuQmCC"),
    pixel_limit = decode("iVBORw0KGgoAAAANSUhEUgAAIAAAACAACAIAAAD9yF0OAAAADElEQVR4nGPoYPgPAAKbAYjX0i0PAAAAAElFTkSuQmCC"),
  }) do
    it("rejects " .. name, function() assert.is_nil((png.inspect(data))) end)
  end
end)
