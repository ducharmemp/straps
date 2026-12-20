local M = {}
local api = vim.api
local state = require("straps.state")
local stopping = {}
local phone = {}
local submissions = setmetatable({}, { __mode = "v" })

function M.open(bufnr)
  local win = require("straps.since_you_left").window(bufnr)
  if not win then return end
  api.nvim_set_current_win(win)
  state.open_draft(bufnr)
  api.nvim_win_set_cursor(win, { api.nvim_buf_line_count(bufnr), 0 })
  vim.cmd("normal! zb")
  return win
end

local function submit(bufnr, human, text, active)
  local loop = require("straps.loop")
  local id = {}
  submissions[bufnr] = id
  local function deliver()
    if submissions[bufnr] ~= id or not api.nvim_buf_is_loaded(bufnr) then return end
    submissions[bufnr] = nil
    if loop.running(bufnr) then
      if not active or not loop.steer(bufnr, text) then return end
    else
      require("straps.provenance").append(bufnr, text)
    end
    if state.draft_text(bufnr) == text then state.clear_draft(bufnr) end
    if not active then loop.start(bufnr) end
  end
  if human then
    if active then return human.steer(bufnr, text, deliver) end
    return human.send(bufnr, text, deliver)
  end
  return deliver()
end

local function phone_queued(bufnr)
  local queue = vim.b[bufnr].straps_steering
  if type(queue) ~= "table" then return false end
  for _, entry in ipairs(queue) do
    if type(entry) == "table" and entry.phone then return true end
  end
  return false
end

local notice_pending = {}

local function notice_queued(bufnr)
  if notice_pending[bufnr] then return end
  notice_pending[bufnr] = true
  vim.schedule(function()
    notice_pending[bufnr] = nil
    if stopping[bufnr] or not api.nvim_buf_is_loaded(bufnr) or require("straps.loop").running(bufnr) then return end
    if phone_queued(bufnr) then
      vim.notify("straps: a phone message is queued in " .. vim.fs.basename(api.nvim_buf_get_name(bufnr))
        .. " and goes with the next send", vim.log.levels.WARN)
    end
  end)
end

local function each_result(queued, report)
  for _, entry in ipairs(queued or {}) do
    local ok, err = pcall(report, entry)
    if not ok then vim.notify("straps: phone message result handler failed: " .. tostring(err), vim.log.levels.ERROR) end
  end
end

local function flush(bufnr)
  local queued = phone[bufnr]
  phone[bufnr] = nil
  each_result(queued, function(entry)
    local reported = false
    local function report(...)
      reported = true
      return entry.on_result(...)
    end
    local ok, err = pcall(M.deliver, bufnr, entry.text, report)
    if not ok and not reported then entry.on_result("refused", "error: " .. tostring(err)) end
    if not ok and reported then error(err, 0) end
  end)
end

function M.send(bufnr, human, now)
  local loop = require("straps.loop")
  if stopping[bufnr] then return end
  local active = loop.running(bufnr)
  local text = state.draft_text(bufnr)
  if not text or not text:find("%S") then
    if active then return end
    if human then return human.send(bufnr) end
    return require("straps.provenance").start(bufnr)
  end
  if not active or not now then return submit(bufnr, human, text, active) end

  local id = {}
  submissions[bufnr] = nil
  stopping[bufnr] = id
  loop.stop_then(bufnr, function()
    if stopping[bufnr] ~= id then return end
    stopping[bufnr] = nil
    if not api.nvim_buf_is_loaded(bufnr) or loop.running(bufnr) then return flush(bufnr) end
    local ok, err = pcall(submit, bufnr, human, text, false)
    flush(bufnr)
    notice_queued(bufnr)
    if not ok then error(err, 0) end
  end, function()
    if stopping[bufnr] == id then stopping[bufnr] = nil end
    flush(bufnr)
  end)
end

function M.deliver(bufnr, text, on_result)
  local loop = require("straps.loop")
  if require("straps.contextual_human").installed() or loop.contextual_enabled() then
    return on_result("refused", "contextual authorization mode")
  end
  if not api.nvim_buf_is_loaded(bufnr) then return on_result("refused", "session not open") end
  if type(text) ~= "string" or not text:find("%S") then return on_result("refused", "empty message") end
  if stopping[bufnr] then
    local queued = phone[bufnr] or {}
    queued[#queued + 1] = { text = text, on_result = on_result }
    phone[bufnr] = queued
    return
  end
  if loop.steer(bufnr, text, { source = "user", phone = true }) then return on_result("steered") end
  local ready, reason = loop.can_start(bufnr)
  if not ready then return on_result("refused", reason) end
  require("straps.provenance").append(bufnr, text)
  local fired = false
  local watcher = api.nvim_create_autocmd("User", {
    pattern = "StrapsRunStart",
    callback = function(ev)
      if type(ev.data) == "table" and ev.data.bufnr == bufnr then fired = true end
    end,
  })
  local ok, started = pcall(loop.start, bufnr)
  pcall(api.nvim_del_autocmd, watcher)
  if fired or (ok and started) then return on_result("started") end
  return on_result("appended", not ok and tostring(started) or nil)
end

function M.stranded_phone(bufnr)
  local _, reason = require("straps.loop").can_start(bufnr)
  return reason == "fault" and phone_queued(bufnr)
end

function M.cancel(bufnr)
  stopping[bufnr], submissions[bufnr] = nil, nil
  local queued = phone[bufnr]
  phone[bufnr] = nil
  each_result(queued, function(entry) entry.on_result("dropped", "session stopped") end)
end

local group = api.nvim_create_augroup("straps.steering", { clear = true })

api.nvim_create_autocmd("User", {
  group = group,
  pattern = "StrapsRunEnd",
  callback = function(ev)
    local bufnr = type(ev.data) == "table" and ev.data.bufnr
    if type(bufnr) ~= "number" then return end
    notice_queued(bufnr)
  end,
})

api.nvim_create_autocmd("BufUnload", { group = group, callback = function(ev) M.cancel(ev.buf) end })

return M
