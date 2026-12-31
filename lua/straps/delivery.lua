local M = {}
local api = vim.api
local pending = {}
local waiting = {}
local serial = 0

local REASONS = {
  closed = "its buffer is not loaded",
  not_session = "it is not a session",
  stopped = "you stopped it",
  unsent = "its transcript ends with text that was not sent",
  running = "a run is active",
  context = "a context operation is active",
  image = "it waits for image approval",
  fault = "a context transaction requires reconciliation",
}

local function loop() return require("straps.loop") end
local function state() return require("straps.state") end

local function has_unsent_text(bufnr)
  return (state().last_user_text(bufnr) or ""):find("%S") ~= nil
end

local function refusal(bufnr)
  if not api.nvim_buf_is_loaded(bufnr) then return "closed" end
  if vim.b[bufnr].straps_session ~= true then return "not_session" end
  if vim.b[bufnr].straps_watch_paused == true then return "stopped" end
  if has_unsent_text(bufnr) then return "unsent" end
  local ready, reason = loop().can_start(bufnr)
  if not ready then return reason end
end

local function append(bufnr, text, source)
  if not api.nvim_buf_is_valid(bufnr) then return end
  state().ensure_loaded(bufnr)
  local unsent = has_unsent_text(bufnr)
  if unsent and source == "user" then
    require("straps.provenance").insert_before_trailing(bufnr, text)
  elseif unsent then
    state().insert_before_trailing_user(bufnr, text)
  elseif source == "user" then
    require("straps.provenance").append(bufnr, text)
  else
    state().append(bufnr, "user", nil, text)
  end
  if source ~= "harness" then require("straps.relay").message(bufnr, source, text) end
  if not unsent then state().ensure_trailing_user(bufnr) end
end

local function read_queue(bufnr)
  local queue = vim.b[bufnr].straps_steering
  return type(queue) == "table" and queue or {}
end

local function write_queue(bufnr, queue)
  vim.b[bufnr].straps_steering = #queue > 0 and queue or nil
end

local function split_queue(bufnr, matches)
  local taken, kept = {}, {}
  for _, entry in ipairs(read_queue(bufnr)) do
    table.insert(matches(entry) and taken or kept, entry)
  end
  return taken, kept
end

local function take(bufnr, matches)
  local taken, kept = split_queue(bufnr, matches)
  if #taken > 0 then write_queue(bufnr, kept) end
  return taken
end

local function from_other(entry)
  local _, source = loop().steering_entry(entry)
  return source == "agent" or source == "harness"
end

local function append_queued(bufnr)
  for _ = 1, #split_queue(bufnr, from_other) do
    local first = split_queue(bufnr, from_other)[1]
    if not first then return end
    local text, source = loop().steering_entry(first)
    append(bufnr, text, source)
    local removed = false
    take(bufnr, function(entry)
      if removed or not from_other(entry) then return false end
      removed = true
      return true
    end)
  end
end

local function clear_late(bufnr)
  local queue = read_queue(bufnr)
  for _, entry in ipairs(queue) do
    if type(entry) == "table" then entry.late = nil end
  end
  write_queue(bufnr, queue)
end

local function report(bufnr, source, reason)
  if source ~= "user" then return end
  vim.notify(("straps: message added to %s without starting it: %s"):format(
    require("straps.ui").session_label(bufnr), REASONS[reason] or reason), vim.log.levels.WARN)
end

local function begin(bufnr, source)
  local ok, started = pcall(loop().start, bufnr, { source = source })
  if (ok and started) or loop().running(bufnr) then return true end
  return false, ok and "the run did not start" or tostring(started)
end

local function hold(bufnr, source)
  local token = { source = source }
  pending[bufnr] = pending[bufnr] or {}
  pending[bufnr][token] = true
  if vim.b[bufnr].straps_parent then vim.b[bufnr].straps_spawn_started_ms = vim.uv.now() end
  return token
end

local function release(bufnr, token)
  local tokens = pending[bufnr]
  if not tokens then return end
  tokens[token] = nil
  if next(tokens) == nil then pending[bufnr] = nil end
end

local function scoped(bufnr, fn)
  local registry = require("straps.registry")
  local previous = registry.set_active_scope(bufnr)
  local ok, err = pcall(fn)
  registry.set_active_scope(previous)
  if not ok then vim.notify("straps: message delivery failed: " .. tostring(err), vim.log.levels.ERROR) end
end

local function later(bufnr, token, fn)
  vim.schedule(function()
    local result
    scoped(bufnr, function()
      if api.nvim_buf_is_valid(bufnr) then result = fn() end
    end)
    if token and result == "context" then
      waiting[bufnr] = waiting[bufnr] or {}
      table.insert(waiting[bufnr], { token = token, fn = fn })
    elseif token then
      release(bufnr, token)
    end
  end)
end

local function wake(bufnr, message, token)
  if loop().steer(bufnr, message.text, message.steer) then return end
  local reason = token.cancelled and "stopped" or refusal(bufnr)
  if reason == "context" then return reason end
  if reason then
    append(bufnr, message.text, message.source)
    return report(bufnr, message.source, reason)
  end
  serial = serial + 1
  local id = serial
  local queue = read_queue(bufnr)
  queue[#queue + 1] = { text = message.text, source = message.source, id = id }
  write_queue(bufnr, queue)
  local started, why = begin(bufnr, message.source)
  if started then return end
  local function same(entry) return type(entry) == "table" and entry.id == id end
  if #split_queue(bufnr, same) > 0 then
    append(bufnr, message.text, message.source)
    take(bufnr, same)
  end
  report(bufnr, message.source, why)
end

function M.pending(bufnr)
  local tokens = pending[bufnr]
  if not tokens then return false end
  for token in pairs(tokens) do
    if not token.cancelled and token.source ~= "user" then return true, "agent" end
  end
  for token in pairs(tokens) do
    if not token.cancelled then return true, "user" end
  end
  return false
end

function M.cancel(bufnr)
  for token in pairs(pending[bufnr] or {}) do token.cancelled = true end
end

function M.notify(bufnr, text, opts)
  if type(bufnr) ~= "number" or not api.nvim_buf_is_valid(bufnr) then return end
  if type(text) ~= "string" or text == "" then return end
  opts = opts or {}
  local source = opts.source or "harness"
  local wants_run = opts.wake
  if wants_run == nil then wants_run = source ~= "user" end
  local message = { text = text, source = source, steer = { quiet = opts.quiet, source = source, wake = wants_run } }
  if source == "user" then loop().note_user_activity(bufnr) end
  if loop().steer(bufnr, text, message.steer) then return "steer" end
  local reason = wants_run and refusal(bufnr)
  if not wants_run or (reason and reason ~= "context") then
    later(bufnr, nil, function()
      if loop().steer(bufnr, text, message.steer) then return end
      append(bufnr, text, source)
      if wants_run then report(bufnr, source, reason) end
    end)
    return "append"
  end
  local token = hold(bufnr, source)
  later(bufnr, token, function() return wake(bufnr, message, token) end)
  return "wake"
end

function M.context_ended(bufnr)
  local held = waiting[bufnr]
  waiting[bufnr] = nil
  for _, each in ipairs(held or {}) do later(bufnr, each.token, each.fn) end
end

local function wants_extra_run(bufnr, info)
  local registry = require("straps.registry")
  local decision = coroutine.create(registry.try_call)
  local previous = registry.set_active_scope(bufnr)
  local ok, result = coroutine.resume(decision, "fn.start_for_unread", bufnr, info)
  registry.set_active_scope(previous)
  if ok and coroutine.status(decision) ~= "dead" then ok, result = false, "it yielded; it must return its result at once" end
  if not ok then
    vim.notify("straps: fn.start_for_unread failed: " .. tostring(result), vim.log.levels.ERROR)
    return false
  end
  return result == true and api.nvim_buf_is_valid(bufnr)
end

function M.run_ended(bufnr, run)
  if not api.nvim_buf_is_valid(bufnr) or (run.cancelled and run.after_stop) then return end
  local left, source = split_queue(bufnr, from_other), "harness"
  if #left == 0 then return end
  local messages = {}
  for _, entry in ipairs(left) do
    if entry.source == "agent" then source = "agent" end
    messages[#messages + 1] = { text = entry.text, source = entry.source, wake = entry.wake ~= false, late = entry.late == true }
  end
  local wants_run = wants_extra_run(bufnr, { messages = messages, read = run.drained == true, stopped = run.cancelled == true })
  local token = wants_run and hold(bufnr, source) or nil
  later(bufnr, token, function()
    if loop().running(bufnr) then return end
    if select(2, loop().can_start(bufnr)) == "fault" then return end
    if token and not token.cancelled and #split_queue(bufnr, from_other) > 0 then
      local reason = refusal(bufnr)
      if reason == "context" then return reason end
      if not reason then
        clear_late(bufnr)
        if begin(bufnr, source) then return end
      end
    end
    append_queued(bufnr)
    if token then require("straps.steering").notice_queued(bufnr) end
  end)
end

api.nvim_create_autocmd("BufWipeout", {
  group = api.nvim_create_augroup("straps_delivery", { clear = true }),
  callback = function(event) pending[event.buf], waiting[event.buf] = nil, nil end,
})

return M
