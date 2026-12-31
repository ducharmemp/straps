local M = {}
local api = vim.api
local state = require("straps.state")
local stopping = {}
local phone = {}

function M.open(bufnr)
  local win = require("straps.since_you_left").window(bufnr)
  if not win then return end
  api.nvim_set_current_win(win)
  state.open_draft(bufnr)
  api.nvim_win_set_cursor(win, { api.nvim_buf_line_count(bufnr), 0 })
  vim.cmd("normal! zb")
  return win
end

local function submit(bufnr, text)
  local loop = require("straps.loop")
  local active = loop.running(bufnr)
  if active then
    if not loop.steer(bufnr, text) then return end
  else
    if not loop.can_start(bufnr) then
      vim.notify("straps: session unavailable, kept the draft", vim.log.levels.WARN)
      return
    end
    require("straps.provenance").append(bufnr, text)
  end
  if state.draft_text(bufnr) == text then state.clear_draft(bufnr) end
  if not active then loop.start(bufnr, { submitted = text }) end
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
    if require("straps.delivery").pending(bufnr) then return end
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

function M.send(bufnr, now)
  local loop = require("straps.loop")
  if stopping[bufnr] then return end
  local active = loop.running(bufnr)
  local text = state.draft_text(bufnr)
  if not text or not text:find("%S") then
    if active then return end
    return require("straps.provenance").start(bufnr)
  end
  if not active or not now then return submit(bufnr, text) end

  local id = {}
  stopping[bufnr] = id
  loop.stop_then(bufnr, function(drained)
    if stopping[bufnr] ~= id then return end
    stopping[bufnr] = nil
    if not api.nvim_buf_is_loaded(bufnr) or loop.running(bufnr) then return flush(bufnr) end
    local ok, err = pcall(submit, bufnr, text)
    flush(bufnr)
    if not loop.running(bufnr) then require("straps.delivery").run_ended(bufnr, { cancelled = true, drained = drained }) end
    notice_queued(bufnr)
    if not ok then error(err, 0) end
  end, function(drained)
    if stopping[bufnr] == id then stopping[bufnr] = nil end
    flush(bufnr)
    if not loop.running(bufnr) then require("straps.delivery").run_ended(bufnr, { cancelled = true, drained = drained }) end
  end)
end

M.notice_queued = notice_queued

local function goal_session(bufnr)
  if type(bufnr) ~= "number" or bufnr <= 0 or not api.nvim_buf_is_loaded(bufnr) or vim.b[bufnr].straps_session ~= true then
    return nil, "open a Straps session"
  end
  local registry = require("straps.registry")
  if vim.b[bufnr].straps_parent or registry.scope_parent(bufnr) then return nil, "child session" end
  if registry.granted(bufnr)["spawn:gated"] then return nil, "permission-gated session" end
  return true
end

local function goal_ready(bufnr, appended)
  local session, refusal = goal_session(bufnr)
  if not session then return nil, refusal end
  local loop = require("straps.loop")
  if stopping[bufnr] then return nil, "stop pending" end
  if require("straps.images").pending(bufnr) then return nil, "submission pending" end
  local queue = vim.b[bufnr].straps_steering
  if phone[bufnr] or (type(queue) == "table" and next(queue)) then return nil, "messages queued" end
  if (state.draft_text(bufnr) or "") ~= "" then return nil, "send or clear the draft" end
  if vim.trim(state.last_user_text(bufnr) or "") ~= (appended or "") then return nil, "unsent user message" end
  local ready, reason = loop.can_start(bufnr)
  if not ready then return nil, reason end
  return true
end

function M.goal_ready(bufnr)
  return goal_ready(bufnr)
end
local function goal_arguments(text, review, limit)
  if not state.has_visible_text(text) then return nil, "empty goal" end
  if type(review) ~= "function" then return nil, "goal review requires a function" end
  if type(limit) ~= "number" or limit < 0 or limit > 9007199254740991 or limit % 1 ~= 0 then return nil, "expected a nonnegative integer continuation limit" end
  return true
end

function M.goal_attachable(bufnr)
  local session, refusal = goal_session(bufnr)
  if not session then return nil, refusal end
  if stopping[bufnr] then return nil, "stop pending" end
  return require("straps.loop").goal_attachable(bufnr)
end

function M.attach_goal(bufnr, text, review, limit)
  local valid, reason = goal_arguments(text, review, limit)
  if not valid then return nil, reason end
  local ready
  ready, reason = M.goal_attachable(bufnr)
  if not ready then return nil, reason end
  return require("straps.loop").attach_goal(bufnr, { text = text, review = review, remaining = limit })
end

function M.start_goal(bufnr, text, review, limit)
  local valid, invalid = goal_arguments(text, review, limit)
  if not valid then return nil, invalid end
  local ready, reason = M.goal_ready(bufnr)
  if not ready then return nil, reason end
  local tick = api.nvim_buf_get_changedtick(bufnr)
  local ok, err = pcall(state.append, bufnr, "user", nil, text)
  local failure = "goal appended but not started"
  if not ok then
    if api.nvim_buf_is_loaded(bufnr) and api.nvim_buf_get_changedtick(bufnr) == tick then failure = "cannot append goal" end
    return nil, failure .. ": " .. tostring(err)
  end
  ready, reason = goal_ready(bufnr, vim.trim(text))
  if not ready then return nil, failure .. ": " .. reason end
  local started
  local goal = { text = text, review = review, remaining = limit }
  ok, started = pcall(require("straps.loop").start, bufnr, { goal = goal, submitted = text })
  if not ok then return nil, failure .. ": " .. tostring(started) end
  if not started then return nil, failure end
  return true
end

function M.deliver(bufnr, text, on_result)
  local loop = require("straps.loop")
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
  stopping[bufnr] = nil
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
