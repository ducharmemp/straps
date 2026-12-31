local M = {}
local windows = {}

function M.is_window(win, bufnr)
  return windows[win] == bufnr
end

function M.open(bufnr, split_cmd)
  if require("straps").config.session_dock ~= true or (split_cmd and split_cmd ~= "" and split_cmd ~= "split") then return end
  local ok, win = pcall(vim.api.nvim_open_win, bufnr, true, { split = "below", win = -1, height = 7 })
  if not ok then return end
  windows[win] = bufnr
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win), once = true, callback = function() windows[win] = nil end,
  })
  return win
end

function M.visible(bufnr)
  for win, buf in pairs(windows) do
    if buf == bufnr and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == bufnr then return true end
  end
  return false
end

local function redraw()
  pcall(vim.cmd, "redrawstatus!")
end

function M.defer(bufnr, entry)
  if type(bufnr) ~= "number" or bufnr <= 0 or not vim.api.nvim_buf_is_valid(bufnr) then return nil end
  local review = require("straps.permission_review")
  entry.bufnr = bufnr
  review.add(entry)
  redraw()
  local released = false
  return function()
    if released then return end
    released = true
    review.remove(entry)
    redraw()
  end
end

function M.has_permission(bufnr)
  for _, entry in ipairs(require("straps.permission_review").entries()) do
    if entry.bufnr == bufnr then return true end
  end
  return false
end

function M.review_permission(bufnr)
  if not M.has_permission(bufnr) then return false end
  return require("straps.permission_review").review(bufnr)
end

function M.confirm(ctx, present, spec)
  local review = require("straps.permission_review")
  local mode = review.mode()
  if not (ctx and ctx.await and ctx.on_cancel and coroutine.running()) then return present() end
  if mode ~= "deferred" and not M.visible(ctx.bufnr) and not (spec and spec.relay and require("straps.relay").active()) then return present() end
  local release_attention = require("straps.attention").wait(ctx, "permission")
  if spec and spec.check then
    local valid, err = pcall(spec.check)
    if not valid then release_attention(); error(err, 0) end
  end
  local undeferred = false
  local ok, choice = ctx.await(function(done)
    local release, close, finished
    local entry = { spec = spec, mode = mode }
    entry.present = function()
      if finished then return end
      if require("straps.attention").modal_open() then
        return vim.notify("straps: answer the open prompt first", vim.log.levels.WARN)
      end
      local success, result = pcall(present)
      if success then return entry.done(result) end
      finished = true
      if close then close() end
      release()
      done(false, result)
    end
    entry.done = function(result)
      if finished then return end
      finished = true
      release()
      done(true, result)
    end
    release = M.defer(ctx.bufnr, entry)
    if not release then
      undeferred = true
      done(true)
      return
    end
    ctx.on_cancel(function()
      entry.done(nil)
      release_attention()
    end)
    if not finished then close = require("straps.relay").permission(ctx, entry) end
  end)
  release_attention()
  if not ok then error(choice, 0) end
  if undeferred then return present() end
  return choice
end

return M
