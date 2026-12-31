local registry = require("straps.registry")
local pipeline = require("straps.pipeline")
local schema = require("straps.schema")
local excerpt = require("straps.excerpt")
local M = {}

local forbidden = {
  spawn = true, spawn_wait = true, fanout = true, send_message = true, ask_user = true,
  context_retrieve = true, finish = true, registry_define = true, workflow = true,
}

function M.prepare(operation, input, ctx)
  local name, args = input.check, input.check_input
  local function reject(reason) error(operation .. ": " .. reason, 0) end
  if args ~= nil and operation == "spawn" then reject("check_input belongs on spawn_wait or fanout") end
  if name == nil then
    if args ~= nil then reject("check_input requires check") end
    return
  end
  if operation == "spawn" and input.readonly then reject("use allow = {} with check instead of readonly = true") end
  if forbidden[name] then reject("check cannot be " .. name) end
  local ok, reason = pipeline.check_tool_name(name, "check", ctx.bufnr)
  if not ok then reject(reason) end
  local entry = registry.get("tool." .. name)
  if entry.capability == "define" or registry.try_call("fn.capability", name, args) == "define" then
    reject("check cannot name a tool in the define category: " .. name)
  end
  if operation ~= "spawn" then
    if args == nil then args = vim.empty_dict() end
    if not schema.is_object(args) then reject("check_input must be an object") end
    local valid, why = schema.validate(entry.input_schema or { type = "object" }, args, "check_input")
    if not valid then reject(name .. ": " .. why) end
  end
  local check = { name = name, args = args, identity = entry.identity }
  local record = require("straps.loop").run_record(ctx.bufnr)
  if record and operation ~= "spawn" then
    check.record = { name = name, source_hash = vim.fn.sha256(entry.source), state = "not run" }
    record.checks[#record.checks + 1] = check.record
  end
  return check
end

local waits = {}

function M.waiting(ctx, fn)
  local buffer, token = ctx.bufnr, {}
  local pending = waits[buffer] or {}
  waits[buffer] = pending
  pending[token] = true
  local function clear()
    pending[token] = nil
    if waits[buffer] == pending and not next(pending) then waits[buffer] = nil end
  end
  local unregister = ctx.on_cancel and ctx.on_cancel(clear, true)
  local ok, result = pcall(fn)
  clear()
  if unregister then unregister() end
  if not ok then error(result, 0) end
  return result
end

local communication = { send_message = true, watch_agent = true, unwatch_agent = true }

local function grants_write(grants)
  for key in pairs(grants) do
    if key ~= "spawn:gated" and key ~= "cap:net" then
      local name = key:match("^([%w_%-]+)@v")
      if not name or registry.tool_grant_key(name) ~= key then return true end
      local full = "tool." .. name
      if not (communication[name] and registry.is_default(full)) then
        local entry = registry.get(full)
        if not entry or entry.capability_resolver or (entry.capability ~= "read" and entry.capability ~= "net") then return true end
      end
    end
  end
  return false
end

local function writer(buffer, caller)
  if buffer == caller then return false end
  if waits[buffer] then
    local parent = registry.scope_parent(caller)
    while parent do
      if parent == buffer then return false end
      parent = registry.scope_parent(parent)
    end
  end
  local grants = registry.granted(buffer)
  if not grants["spawn:gated"] or registry.has_check(buffer) then return true end
  local previous = registry.set_active_scope(buffer)
  local ok, writable = pcall(grants_write, grants)
  registry.set_active_scope(previous)
  return not ok or writable
end

local function blocked(check, ctx)
  if ctx.cancelled and ctx.cancelled() then return "parent cancelled" end
  local current = registry.get("tool." .. check.name)
  if not current or current.identity ~= check.identity then return "check definition changed" end
  for _, buffer in ipairs(require("straps.loop").running_sessions()) do
    if writer(buffer, ctx.bufnr) then return "another writer is running (buffer " .. buffer .. ")" end
  end
end

local function run(check, ctx)
  local reason = blocked(check, ctx)
  if reason then return "not run", reason end
  local changed, unregister
  local autocmds = {}
  local function clear()
    for _, id in ipairs(autocmds) do pcall(vim.api.nvim_del_autocmd, id) end
    autocmds = {}
  end
  local function before_run()
    local why = blocked(check, ctx)
    if why then return nil, why end
    local owner = coroutine.running()
    autocmds[1] = vim.api.nvim_create_autocmd({ "BufWritePost", "FileWritePost", "FileAppendPost" }, {
      callback = function(ev)
        if changed or require("straps.loop").in_body(owner) or (owner and coroutine.status(owner) == "normal") then return end
        if vim.bo[ev.buf].buftype == "" then changed = "file written: " .. ev.file end
      end,
    })
    autocmds[2] = vim.api.nvim_create_autocmd("User", {
      pattern = "StrapsRunStart",
      callback = function(ev)
        local buffer = ev.data and ev.data.bufnr
        if not changed and buffer and writer(buffer, ctx.bufnr) then changed = "writer started (buffer " .. buffer .. ")" end
      end,
    })
    if ctx.on_cancel then unregister = ctx.on_cancel(clear, true) end
    return true
  end
  local ok, status, text = pcall(pipeline.run_check, check.name, check.args, ctx, before_run)
  clear()
  if unregister then unregister() end
  if not ok then status, text = "failed", tostring(status) end
  if changed and status ~= "not run" then return "inconclusive", status .. "; " .. changed .. "\n" .. text end
  return status, text
end

function M.workflow(input, ctx)
  if not input.tool then error("step.check: tool is required", 0) end
  local check = M.prepare("step.check", { check = input.tool, check_input = input.args }, ctx)
  local status, text = run(check, ctx)
  if check.record then check.record.state = status end
  return { status = status, text = text }
end
function M.finish(check, operation, input, ctx, answers, skip_reason)
  if not check then return answers end
  local status, text = "not run", skip_reason
  if not skip_reason then status, text = run(check, ctx) end
  if check.record then check.record.state = status end
  if (status == "not run" or status == "inconclusive") and ctx.forget_call then ctx.forget_call(operation, input) end
  local header = "## check " .. check.name .. ": " .. status .. (status == "not run" and ": " or "\n")
  local config = require("straps").config or {}
  local limit = math.floor(excerpt.budget(config.max_tool_result_bytes or 100000) / 2) - #header - 2
  local evidence = excerpt.clip(text, math.max(0, limit), excerpt.kept())
  if #evidence > limit then evidence = "" end
  return header .. evidence .. "\n\n" .. answers
end

return M
