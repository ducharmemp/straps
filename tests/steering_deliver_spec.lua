local script = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(script, ":p:h:h")
vim.opt.runtimepath:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

require("straps").setup({ session_dir = vim.fn.tempname(), render = false, stop_backstop_ms = 5000 })
local state, ui, loop = require("straps.state"), require("straps.ui"), require("straps.loop")
local steering, provenance, registry = require("straps.steering"), require("straps.provenance"), require("straps.registry")
local management = require("straps.context_management")
local api = vim.api
vim.cmd.source(vim.fn.fnameescape(root .. "/plugin/straps.lua"))
local operation
loop.install_human_operations(function(op) operation = op end)

local function check(label, actual, expected)
  if vim.env.STRAPS_DELIVER_COUNTERFACTUAL == label then expected = { counterfactual = label } end
  assert(vim.deep_equal(actual, expected), label .. ": got " .. vim.inspect(actual))
end

local notices
local notify = vim.notify
local saved = {}

before_each(function()
  notices = {}
  vim.notify = function(msg, ...)
    notices[#notices + 1] = msg
    return notify(msg, ...)
  end
  _G.__deliver = { requests = {}, slow = { [1] = true }, resumes = {} }
  registry.define({ name = "fn.provider", kind = "fn", source = [[
return function(req, ctx)
  local data = _G.__deliver
  data.requests[#data.requests + 1] = req.messages
  if data.slow[#data.requests] then
    ctx.await(function(resolve) data.resumes[#data.resumes + 1] = resolve end)
  end
  ctx.emit({ type = "text_delta", text = "response" })
  return { stop_reason = "end_turn", content = { { type = "text", text = "response" } } }
end
]] })
  saved = {
    stop_then = loop.stop_then, contextual_enabled = loop.contextual_enabled, append = provenance.append,
    ensure_scope = registry.ensure_scope, begin = require("straps.images").begin,
    has_pending = management.has_pending, snapshot_pending = management.snapshot_pending,
  }
end)

after_each(function()
  vim.notify = notify
  loop.stop_then, loop.contextual_enabled, provenance.append = saved.stop_then, saved.contextual_enabled, saved.append
  registry.ensure_scope, require("straps.images").begin = saved.ensure_scope, saved.begin
  management.has_pending, management.snapshot_pending = saved.has_pending, saved.snapshot_pending
  pcall(registry.remove, "hook.on_turn_start")
end)

local function session()
  local buf = state.new_session()
  ui.show_session(buf, "none")
  return buf
end

local function draft(buf, text)
  api.nvim_buf_set_lines(buf, state.draft_row(buf) + 1, -1, false, { text })
end

local function recorder()
  local results = {}
  return results, function(result, reason) results[#results + 1] = { result, reason } end
end

local function settle(buf)
  assert(vim.wait(3000, function() return not loop.running(buf) end, 5), "run did not finish")
  local drained = false
  vim.schedule(function() drained = true end)
  assert(vim.wait(3000, function() return drained end, 5), "scheduled work did not finish")
end

local function drain()
  local drained = false
  vim.schedule(function() drained = true end)
  assert(vim.wait(3000, function() return drained end, 5), "scheduled work did not finish")
end

local function start_watchers()
  return #api.nvim_get_autocmds({ event = "User", pattern = "StrapsRunStart" })
end

local function resume(n)
  assert(vim.wait(3000, function() return _G.__deliver.resumes[n] ~= nil end, 5), "request " .. n .. " did not await")
  _G.__deliver.resumes[n]()
end

local function last_request()
  local data = _G.__deliver
  return vim.json.encode(data.requests[#data.requests])
end

local function before(text, first, second)
  local a, b = text:find(first, 1, true), text:find(second, 1, true)
  return a ~= nil and b ~= nil and a < b
end

local function queued_notice()
  local count = 0
  for _, msg in ipairs(notices) do
    if msg:find("phone message is queued", 1, true) then count = count + 1 end
  end
  return count
end

local function running(buf, text)
  draft(buf, text or "initial request")
  vim.cmd.StrapsSend()
  assert(vim.wait(3000, function() return _G.__deliver.resumes[1] ~= nil end, 5), "first request did not await")
end

it("starts an idle session with the phone text as a submitted block", function()
  _G.__deliver.slow = {}
  local buf = session()
  local results, on_result = recorder()
  steering.deliver(buf, "phone hello", on_result)
  settle(buf)
  check("idle-result", results, { { "started" } })
  check("idle-submitted", provenance.get(buf).latest, "phone hello")
  check("idle-request", last_request():find("phone hello", 1, true) ~= nil, true)
end)

it("refuses blank text without changing the transcript", function()
  local buf = session()
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local results, on_result = recorder()
  steering.deliver(buf, " \n\t", on_result)
  check("blank-result", results, { { "refused", "empty message" } })
  check("blank-transcript", api.nvim_buf_get_lines(buf, 0, -1, false), lines)
  check("blank-idle", loop.running(buf), false)
end)

it("reports started when the first resume fails after the run registered", function()
  _G.__deliver.slow = {}
  local revokes = 0
  require("straps.images").begin = function()
    return {
      check = function() end,
      revoke = function()
        revokes = revokes + 1
        if revokes == 1 then error("revoke failed") end
      end,
    }
  end
  local buf = session()
  local results, on_result = recorder()
  steering.deliver(buf, "phone resume", on_result)
  settle(buf)
  check("resume-result", results, { { "started" } })
  check("resume-idle", loop.running(buf), false)
end)

it("reports appended when the start raises before registering a run", function()
  local other = session()
  registry.ensure_scope = function()
    api.nvim_exec_autocmds("User", { pattern = "StrapsRunStart", data = { bufnr = other } })
    error("scope failed")
  end
  local buf = session()
  local watchers = start_watchers()
  local results, on_result = recorder()
  steering.deliver(buf, "phone appended", on_result)
  check("appended-watchers", start_watchers(), watchers)
  registry.ensure_scope = saved.ensure_scope
  check("appended-result", results[1][1], "appended")
  check("appended-reason", results[1][2]:find("scope failed", 1, true) ~= nil, true)
  check("appended-transcript", provenance.get(buf).latest, "phone appended")
  check("appended-idle", loop.running(buf), false)
end)

it("steers a running session with a phone entry", function()
  local buf = session()
  running(buf)
  local results, on_result = recorder()
  steering.deliver(buf, "phone steer", on_result)
  check("steer-result", results, { { "steered" } })
  local queue = vim.b[buf].straps_steering
  check("steer-entry", queue[#queue], { text = "phone steer", source = "user", phone = true })
  check("steer-not-stranded", steering.stranded_phone(buf), false)
  resume(1)
  settle(buf)
end)

it("refuses under contextual authorization mode", function()
  loop.contextual_enabled = function() return true end
  local buf = session()
  local results, on_result = recorder()
  steering.deliver(buf, "phone contextual", on_result)
  check("contextual-result", results, { { "refused", "contextual authorization mode" } })
  check("contextual-transcript", provenance.get(buf).latest, nil)
end)

it("refuses when the contextual human adapter is installed", function()
  local human = require("straps.contextual_human")
  local installed = human.installed
  human.installed = function() return true end
  local buf = session()
  local results, on_result = recorder()
  steering.deliver(buf, "phone human", on_result)
  human.installed = installed
  check("human-result", results, { { "refused", "contextual authorization mode" } })
end)

it("refuses during a context reservation", function()
  local buf = session()
  local release
  assert(operation(buf, function(ctx) ctx.await(function(resolve) release = resolve end) end, false, true))
  local results, on_result = recorder()
  steering.deliver(buf, "phone context", on_result)
  check("context-result", results, { { "refused", "context" } })
  release()
end)

it("notifies when a steered phone entry is left queued because the typed send-now submit raised", function()
  local buf = session()
  running(buf)
  steering.deliver(buf, "phone left", function() end)
  local finish
  loop.stop_then = function(_, on_finish) finish = on_finish end
  draft(buf, "typed left")
  vim.cmd.StrapsSendNow()
  loop.stop_then = saved.stop_then
  loop.stop(buf)
  resume(1)
  settle(buf)
  check("left-before", queued_notice(), 0)
  provenance.append = function(b, text)
    if text == "typed left" then error("typed submit failed", 0) end
    return saved.append(b, text)
  end
  pcall(finish)
  drain()
  check("left-notice", queued_notice(), 1)
  check("left-names", notices[#notices]:find(vim.fs.basename(api.nvim_buf_get_name(buf)), 1, true) ~= nil, true)
end)

it("refuses an unloaded session", function()
  local buf = session()
  vim.cmd.enew()
  vim.cmd("bunload! " .. buf)
  local results, on_result = recorder()
  steering.deliver(buf, "phone unloaded", on_result)
  check("unloaded-result", results, { { "refused", "session not open" } })
end)

it("refuses during a replay reservation and leaves the transcript", function()
  local buf = session()
  local release
  assert(operation(buf, function(ctx) ctx.await(function(resolve) release = resolve end) end, true))
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local results, on_result = recorder()
  steering.deliver(buf, "phone reserved", on_result)
  check("reservation-result", results, { { "refused", "replay" } })
  check("reservation-transcript", api.nvim_buf_get_lines(buf, 0, -1, false), lines)
  release()
end)

it("leaves a stranded phone entry after a fault without a run-end notice and refuses later messages", function()
  local buf = session()
  local fault = false
  _G.__deliver.slow = {}
  _G.__deliver.on_turn = function()
    steering.deliver(buf, "phone stranded", function() end)
    fault = true
  end
  registry.define({ name = "hook.on_turn_start", kind = "hook", source = "return function() _G.__deliver.on_turn() end" })
  management.has_pending = function(...) return fault or saved.has_pending(...) end
  management.snapshot_pending = function(...)
    if fault then error("snapshot failed") end
    return saved.snapshot_pending(...)
  end
  draft(buf, "start")
  pcall(vim.cmd.StrapsSend)
  settle(buf)
  check("fault-notice", queued_notice(), 0)
  check("fault-stranded", steering.stranded_phone(buf), true)
  local results, on_result = recorder()
  steering.deliver(buf, "phone after fault", on_result)
  check("fault-result", results, { { "refused", "fault" } })
end)

it("reports no stranded phone message after a fault when only typed steering is queued", function()
  local buf = session()
  local fault = false
  _G.__deliver.slow = {}
  _G.__deliver.on_turn = function()
    loop.steer(buf, "typed stranded", { quiet = true })
    fault = true
  end
  registry.define({ name = "hook.on_turn_start", kind = "hook", source = "return function() _G.__deliver.on_turn() end" })
  management.has_pending = function(...) return fault or saved.has_pending(...) end
  management.snapshot_pending = function(...)
    if fault then error("snapshot failed") end
    return saved.snapshot_pending(...)
  end
  draft(buf, "start")
  pcall(vim.cmd.StrapsSend)
  settle(buf)
  check("typed-fault-queued", #vim.b[buf].straps_steering, 1)
  check("typed-fault-stranded", steering.stranded_phone(buf), false)
end)

it("send-now carries a steered phone entry into the new run without a notice", function()
  _G.__deliver.slow = { [1] = true }
  local buf = session()
  running(buf)
  steering.deliver(buf, "phone before stop", function() end)
  draft(buf, "typed now")
  vim.cmd.StrapsSendNow()
  resume(1)
  settle(buf)
  check("sendnow-notice", queued_notice(), 0)
  check("sendnow-order", before(last_request(), "typed now", "phone before stop"), true)
end)

it("delivers a phone message queued during a send-now stop after the typed text", function()
  _G.__deliver.slow = { [1] = true, [2] = true }
  local buf = session()
  running(buf)
  draft(buf, "typed during stop")
  vim.cmd.StrapsSendNow()
  local results, on_result = recorder()
  steering.deliver(buf, "phone during stop", on_result)
  check("stop-queued", results, {})
  resume(1)
  assert(vim.wait(3000, function() return #results == 1 end, 5), "phone message was not delivered")
  check("stop-result", results, { { "steered" } })
  resume(2)
  settle(buf)
  check("stop-order", before(last_request(), "typed during stop", "phone during stop"), true)
end)

it("reports dropped when the session unloads during a send-now stop", function()
  local buf = session()
  running(buf)
  draft(buf, "typed unload")
  vim.cmd.StrapsSendNow()
  local results, on_result = recorder()
  steering.deliver(buf, "phone unload", on_result)
  vim.cmd.enew()
  api.nvim_buf_delete(buf, { force = true })
  check("unload-result", results, { { "dropped", "session stopped" } })
end)

it("reports dropped on StrapsStop during a send-now stop and never delivers afterward", function()
  local buf = session()
  running(buf)
  draft(buf, "typed stop")
  vim.cmd.StrapsSendNow()
  local results, on_result = recorder()
  steering.deliver(buf, "phone stopped", on_result)
  vim.cmd.StrapsStop()
  resume(1)
  settle(buf)
  vim.wait(20, function() return false end)
  check("stopcmd-result", results, { { "dropped", "session stopped" } })
  check("stopcmd-transcript", table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):find("phone stopped", 1, true), nil)
end)

it("reports refused with the error when a queued delivery raises", function()
  local buf = session()
  running(buf)
  local abort
  loop.stop_then = function(_, _, on_abort) abort = on_abort end
  draft(buf, "typed queued raise")
  vim.cmd.StrapsSendNow()
  local results, on_result = recorder()
  steering.deliver(buf, "phone queued raise", on_result)
  local steer = loop.steer
  loop.steer = function() error("steer failed", 0) end
  abort()
  loop.steer = steer
  check("queued-raise-result", results, { { "refused", "error: steer failed" } })
  resume(1)
  settle(buf)
end)

it("flushes queued phone messages when the stop is aborted", function()
  local buf = session()
  running(buf)
  local abort
  loop.stop_then = function(_, _, on_abort) abort = on_abort end
  draft(buf, "typed abort")
  vim.cmd.StrapsSendNow()
  local results, on_result = recorder()
  steering.deliver(buf, "phone abort", on_result)
  check("abort-queued", results, {})
  abort()
  check("abort-result", results, { { "steered" } })
  resume(1)
  settle(buf)
end)

it("flushes queued phone messages when the typed submit raises, and re-raises", function()
  local buf = session()
  running(buf)
  local finish
  loop.stop_then = function(_, on_finish) finish = on_finish end
  draft(buf, "typed raise")
  vim.cmd.StrapsSendNow()
  local results, on_result = recorder()
  steering.deliver(buf, "phone raise", on_result)
  loop.stop_then = saved.stop_then
  loop.stop(buf)
  resume(1)
  settle(buf)
  provenance.append = function(b, text)
    if text == "typed raise" then error("typed submit failed", 0) end
    return saved.append(b, text)
  end
  local ok, err = pcall(finish)
  check("raise-error", { ok, err }, { false, "typed submit failed" })
  check("raise-result", results, { { "started" } })
  settle(buf)
end)

it("keeps typed text then phone text in order", function()
  local buf = session()
  running(buf, "typed first")
  steering.deliver(buf, "phone second", function() end)
  resume(1)
  settle(buf)
  check("typed-phone", before(last_request(), "typed first", "phone second"), true)
end)

it("keeps phone text then typed text in order", function()
  local buf = session()
  local results, on_result = recorder()
  steering.deliver(buf, "phone first", on_result)
  check("phone-typed-start", results, { { "started" } })
  draft(buf, "typed second")
  vim.cmd.StrapsSend()
  resume(1)
  settle(buf)
  check("phone-typed", before(last_request(), "phone first", "typed second"), true)
end)

it("does not notify when a cancelled run leaves only typed steering", function()
  local buf = session()
  running(buf)
  loop.steer(buf, "typed cancelled")
  loop.stop(buf)
  resume(1)
  settle(buf)
  check("typed-cancel-queued", #vim.b[buf].straps_steering, 1)
  check("typed-cancel-notice", queued_notice(), 0)
end)

it("notifies once for run ends in the same tick", function()
  local buf = session()
  running(buf)
  steering.deliver(buf, "phone twice", function() end)
  loop.stop(buf)
  resume(1)
  settle(buf)
  notices = {}
  api.nvim_exec_autocmds("User", { pattern = "StrapsRunEnd", data = { bufnr = buf } })
  api.nvim_exec_autocmds("User", { pattern = "StrapsRunEnd", data = { bufnr = buf } })
  drain()
  check("same-tick-notice", queued_notice(), 1)
end)

it("gives no queued notice for a run end while a run is active", function()
  local buf = session()
  running(buf)
  steering.deliver(buf, "phone while running", function() end)
  api.nvim_exec_autocmds("User", { pattern = "StrapsRunEnd", data = { bufnr = buf } })
  drain()
  check("running-notice", queued_notice(), 0)
  resume(1)
  settle(buf)
end)

it("reports every queued result when one result handler raises", function()
  local buf = session()
  running(buf)
  local abort
  loop.stop_then = function(_, _, on_abort) abort = on_abort end
  draft(buf, "typed handler")
  vim.cmd.StrapsSendNow()
  local results, on_result = recorder()
  local raising_calls = 0
  steering.deliver(buf, "phone raising", function()
    raising_calls = raising_calls + 1
    error("handler failed")
  end)
  steering.deliver(buf, "phone after raising", on_result)
  abort()
  check("handler-result", results, { { "steered" } })
  local reported = 0
  for _, msg in ipairs(notices) do
    if msg:find("result handler failed", 1, true) then reported = reported + 1 end
  end
  check("handler-notice", reported, 1)
  check("handler-calls", raising_calls, 1)
  resume(1)
  settle(buf)
end)

it("notifies once when a cancelled run leaves a phone entry, and the next start sends it", function()
  local buf = session()
  running(buf)
  steering.deliver(buf, "phone cancelled", function() end)
  loop.stop(buf)
  resume(1)
  settle(buf)
  check("cancel-notice", queued_notice(), 1)
  _G.__deliver.slow = {}
  loop.start(buf)
  settle(buf)
  check("cancel-drained", last_request():find("phone cancelled", 1, true) ~= nil, true)
  check("cancel-notice-once", queued_notice(), 1)
end)

it("keeps one run-end autocmd after the module reloads", function()
  package.loaded["straps.steering"] = nil
  require("straps.steering")
  local ends = #api.nvim_get_autocmds({ event = "User", pattern = "StrapsRunEnd", group = "straps.steering" })
  local unloads = #api.nvim_get_autocmds({ event = "BufUnload", group = "straps.steering" })
  package.loaded["straps.steering"] = steering
  check("reload-autocmds", { ends, unloads }, { 1, 1 })
end)
