local M = {}
local png = require("straps.png")
local folder = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h")
local failure = "Could not process the image"

local function inspect(parser, limits, raw)
  local ran, kind, meta = pcall(function() return dofile(parser).inspect(raw, dofile(limits)) end)
  if not ran then return false end
  if not meta then return true end
  return true, kind, meta.width, meta.height
end

local function result(raw, kind, width, height)
  if not kind then return end
  local encoded = vim.base64.encode(raw)
  return { width = width, height = height, bytes = #raw, media_type = "image/" .. kind, digest = vim.fn.sha256(encoded), encoded = encoded }
end

function M.process(raw, done)
  local stopped
  local function finish(meta, err)
    if stopped then return end
    stopped = true
    done(meta, err)
  end
  local function cancel() stopped = true end
  if type(raw) ~= "string" or #raw == 0 or #raw > png.MAX_BYTES then
    vim.schedule(function() finish(nil, "Choose a nonempty PNG, JPEG or static WebP up to 4 MiB") end)
    return cancel
  end
  local function parsed(ran, kind, width, height)
    if stopped then return end
    if not ran then return finish(nil, failure) end
    local meta = result(raw, kind, width, height)
    if not meta then return finish(nil, "Choose a valid PNG, JPEG or static WebP within the image limits") end
    finish(meta)
  end
  local queued = pcall(function()
    assert(vim.uv.new_work(inspect, vim.schedule_wrap(parsed)):queue(folder .. "/image_parse.lua", folder .. "/png.lua", raw))
  end)
  if not queued then vim.schedule(function() finish(nil, failure) end) end
  return cancel
end

function M.await(raw, ctx)
  local meta, err = ctx.await(function(resolve)
    local cancel = M.process(raw, resolve)
    ctx.on_cancel(function()
      cancel()
      resolve(nil, "Image processing stopped")
    end)
  end)
  if not meta then error(err or failure, 0) end
  return meta
end

return M
