local M = {}
local api = vim.api
local registry = require("straps.registry")
local jobs = {}

local function warn(reason)
  vim.notify("straps: " .. tostring(reason), vim.log.levels.WARN)
end

function M.pending(buf)
  return jobs[buf] ~= nil
end

function M.cancel(buf)
  local job = jobs[buf]
  if not job then return end
  jobs[buf] = nil
  for handler in pairs(job.handlers) do pcall(handler) end
end

api.nvim_create_autocmd("BufUnload", { callback = function(ev) M.cancel(ev.buf) end })

local function idle(buf)
  return api.nvim_buf_is_loaded(buf) and vim.b[buf].straps_session and not require("straps.loop").running(buf)
    and not require("straps.images").pending(buf)
end

function M.add(buf, path)
  if not idle(buf) or M.pending(buf) or buf ~= api.nvim_get_current_buf() then return warn("select an idle session buffer") end
  if path:sub(1, 1) ~= "/" and path:sub(1, 2) ~= "~/" then path = vim.fn.getcwd() .. "/" .. path end
  local job = { handlers = {} }
  local name = api.nvim_buf_get_name(buf)
  local ctx = { bufnr = buf }
  jobs[buf] = job
  function ctx.cancelled() return jobs[buf] ~= job end
  function ctx.on_cancel(fn, keep)
    if ctx.cancelled() then return pcall(fn) end
    local function handler() fn() end
    job.handlers[handler] = keep or false
    return function() job.handlers[handler] = nil end
  end
  local function check_session()
    if ctx.cancelled() or not idle(buf) or api.nvim_buf_get_name(buf) ~= name then error("image session changed", 0) end
  end
  local co = coroutine.create(function()
    local receipt, commit, discard = require("straps.attachments").stage(ctx, nil, { path = path })
    ctx.on_cancel(discard, true)
    check_session()
    require("straps.state").add_to_trailing_user(buf, receipt)
    check_session()
    commit()
  end)
  local function resume(...)
    if ctx.cancelled() then return end
    local prev = registry.set_active_scope(buf)
    local ok, err = coroutine.resume(co, ...)
    registry.set_active_scope(prev)
    if ctx.cancelled() then return end
    if not ok then
      M.cancel(buf)
      warn(err)
    elseif coroutine.status(co) == "dead" then
      jobs[buf] = nil
    end
  end
  function ctx.await(start)
    check_session()
    local resolved = false
    start(vim.schedule_wrap(function(...)
      if resolved or ctx.cancelled() then return end
      resolved = true
      for handler, keep in pairs(job.handlers) do if not keep then job.handlers[handler] = nil end end
      resume(...)
    end))
    return coroutine.yield()
  end
  resume()
end

function M.list(buf)
  local lines = {}
  for _, item in ipairs(require("straps.attachment_store").list(buf)) do
    lines[#lines + 1] = (item.retired and "retired: " or "") .. item.receipt
  end
  vim.notify(#lines == 0 and "straps: no images in this session" or table.concat(lines, "\n"))
end

function M.remove(buf, id)
  vim.notify(require("straps.attachments").release(buf, id, false))
end

function M.clear(buf)
  M.cancel(buf)
  require("straps.loop").cancel_tool_image(buf)
  for _, item in ipairs(require("straps.attachment_store").list(buf)) do
    if not item.retired then require("straps.attachments").release(buf, item.id, false) end
  end
end

function M.purge(buf)
  if not idle(buf) or M.pending(buf) then return warn("select an idle session buffer") end
  local name = api.nvim_buf_get_name(buf)
  local prompt = ("Delete all saved images for session %d, including retired images? You cannot undo this deletion."):format(buf)
  if vim.fn.confirm(prompt, "&Cancel\n&Delete", 1) ~= 2 then return end
  if not idle(buf) or M.pending(buf) or api.nvim_buf_get_name(buf) ~= name then return warn("image session changed") end
  require("straps.attachments").purge(buf)
end

return M
