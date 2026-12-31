local M = {}
local png = require("straps.png")
local worker = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h") .. "/scripts/image_worker.lua"
local failure = "Could not process the image"

local function result(output, bytes)
  local kind, width, height, digest, start = output:match("^(%a+) (%d+) (%d+) (%x+)\n()")
  if kind ~= "png" and kind ~= "jpeg" and kind ~= "webp" then return end
  width, height = tonumber(width), tonumber(height)
  if width < 1 or height < 1 or width > png.MAX_SIDE or height > png.MAX_SIDE or width * height > png.MAX_PIXELS then return end
  if #digest ~= 64 or #output - start + 1 ~= 4 * math.ceil(bytes / 3) then return end
  return { width = width, height = height, bytes = bytes, media_type = "image/" .. kind, digest = digest, encoded = output:sub(start) }
end

function M.process(raw, done)
  local job, stopped
  local function cancel()
    if stopped then return end
    stopped = true
    if job then job:kill(9) end
  end
  local function finish(meta, err)
    if stopped then return end
    stopped = true
    done(meta, err)
  end
  if type(raw) ~= "string" or #raw == 0 or #raw > png.MAX_BYTES then
    vim.schedule(function() finish(nil, "Choose a nonempty PNG, JPEG or static WebP up to 4 MiB") end)
    return cancel
  end
  local bytes, size, chunks = #raw, 0, {}
  local limit = 4 * math.ceil(bytes / 3) + 96
  local function collect(err, data)
    if stopped or not chunks then return end
    if err or (data and size + #data > limit) then
      chunks = nil
      if job then job:kill(9) end
    elseif data then
      size = size + #data
      chunks[#chunks + 1] = data
    end
  end
  local function exited(status)
    if stopped then return end
    job = nil
    if status.code ~= 0 or status.signal ~= 0 or not chunks then return finish(nil, failure) end
    local meta = result(table.concat(chunks), bytes)
    if not meta then return finish(nil, "Choose a valid PNG, JPEG or static WebP within the image limits") end
    finish(meta)
  end
  local argv = { vim.v.progpath, "-u", "NONE", "-i", "NONE", "-l", worker }
  local opts = { stdin = raw, stdout = collect, stderr = false, timeout = 10000, clear_env = true, env = { VIMRUNTIME = vim.env.VIMRUNTIME } }
  local ok, child = pcall(vim.system, argv, opts, vim.schedule_wrap(exited))
  if ok then job = child else vim.schedule(function() finish(nil, failure) end) end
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
