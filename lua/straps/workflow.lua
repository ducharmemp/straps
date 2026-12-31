local registry = require("straps.registry")
local schema = require("straps.schema")
local M = {}

local names = { type = "array", items = { type = "string", minLength = 1 }, uniqueItems = true }
local parameters = {
  type = "object", required = { "models", "allow", "max_tokens" }, additionalProperties = false,
  properties = {
    path = { type = "string", minLength = 1 }, source = { type = "string", minLength = 1 }, args = { type = "object" },
    models = names, allow = names, max_tokens = { type = "integer", minimum = 1 }, resume = { type = "string", minLength = 1 },
  },
}

function M.register()
  registry.define_default({
    kind = "tool", name = "tool.workflow", capability = "lua", input_schema = parameters,
    doc = "Run a resumable Lua script from path or source with args, declared models, grants (allow) and max_tokens. "
      .. "Use step.spawn(name,input), step.fanout(name,input), step.each(name,items,fn) and step.check(name,{tool=...,args=...}). "
      .. "The first model is the default. Spawn grants default to none. Supply resume with a prior workflow id.",
    source = [[return function(input, ctx) return require('straps.workflow').run(input, ctx) end]],
  })
end

local function question(ctx, text, choices)
  local function current() assert(not ctx.cancelled(), "workflow cancelled") end
  local function present()
    return require("straps.attention").prompt(ctx, "permission", function()
      current()
      return vim.fn.confirm(text, table.concat(choices, "\n"), 0)
    end)
  end
  current()
  local answer
  if #choices == 2 then
    answer = require("straps.relay").confirm(ctx, present, "workflow", text, choices[1], choices[2], current)
  else
    answer = present()
  end
  current()
  return answer
end

local function review(input, ctx)
  assert(not registry.granted(ctx.bufnr)["spawn:gated"], "workflow refuses gated callers")
  assert(schema.validate(parameters, input, "workflow"))
  assert((input.path ~= nil) ~= (input.source ~= nil), "workflow needs either path or source")
  local source = input.source
  if input.path then
    local path = require("straps.state").file_path(input.path, "workflow")
    local buf = vim.fn.bufnr(path)
    local lines = vim.api.nvim_buf_is_loaded(buf) and vim.api.nvim_buf_get_lines(buf, 0, -1, false) or vim.fn.readfile(path, "b")
    source = table.concat(lines, "\n")
  end
  assert(not source:find("%z") and source:byte() ~= 27, "workflow requires Lua text")
  local declarations = vim.deepcopy(input)
  declarations.source = nil
  local preview = "Run workflow?\n" .. vim.json.encode(declarations) .. "\n\n" .. source
  assert(question(ctx, preview, { "Cancel", "Run" }) == 2, "workflow denied")
  return source
end

local function prepare(leaf, options)
  local kind, input = leaf.kind, leaf.input
  assert(schema.is_object(input), "workflow step needs an input object")
  if kind == "check" then
    assert(#leaf.scope == 0, "step.check inside step.each")
    assert(type(input.tool) == "string", "step.check needs tool")
    local entry = assert(registry.get("tool." .. input.tool), "unknown check tool")
    local cap = registry.try_call("fn.capability", input.tool, input.args)
    assert(cap ~= "spawn" and input.tool ~= "fork", "step.check cannot delegate")
    return cap ~= "read", entry.source
  end
  assert(kind == "spawn" or kind == "fanout", "unknown workflow step")
  assert(input.check == nil and input.check_input == nil, "use step.check after the step")
  local request = kind == "fanout" and input.worker == "request"
  if input.model == nil then input.model = options.models[1] end
  local model = input.model
  assert(type(model) == "string" and model:find("%S") and vim.tbl_contains(options.models, model), "undeclared model: " .. tostring(model))
  if input.returns ~= nil then
    assert(kind == "spawn" and type(input.returns) == "table" and input.returns.type == "object", "step.spawn needs an object schema")
    assert(schema.check(input.returns))
  end
  if not request and input.allow == nil and not (kind == "spawn" and input.readonly == true) then
    input.allow = kind == "spawn" and {} or { "edit" }
  end
  if input.allow ~= nil then assert(schema.validate(names, input.allow, "allow")) end
  for _, grant in ipairs(input.allow or {}) do
    assert(vim.tbl_contains(options.allow, grant), "undeclared grant: " .. tostring(grant))
  end
  return not request and #(input.allow or {}) > 0
end

local function wait_for_child(ctx, state)
  local child = assert(state.child_id, "workflow spawn did not start a child")
  local res = require("straps.delegation").wait(ctx, { child }, { check = true, on_timeout = state.timeout, workflow = true })
  assert(not res.stop_pending and not res.early, "workflow child failed to stop")
  local row = assert(res.children[1], "workflow child unavailable")
  local reason = state.reason or row.reason or vim.b[child].straps_run_reason
  if state.timed_out or reason == "timeout" then return { status = "timeout" }, true end
  if reason ~= "ok" or row.status ~= "finished" then return { status = "error", reason = reason }, true end
  if state.returns then
    local value = require("straps.workflow_finish").result(child)
    if value == nil then return { status = "error", reason = "missing finish" }, true end
    return value, false
  end
  return row.answer, false
end

local function execute(leaf, ctx, state)
  if leaf.kind == "check" then
    local result = require("straps.checks").workflow(leaf.input, ctx)
    return result, result.status ~= "passed"
  end
  local call = vim.deepcopy(leaf.input)
  state.returns, call.returns = call.returns, nil
  ctx.workflow = state
  require("straps.loop").workflow_call(leaf.kind, call, ctx)
  if leaf.kind == "spawn" then return wait_for_child(ctx, state) end
  assert(not state.unsettled, "workflow worker failed to stop")
  return assert(state.rows, "workflow fanout returned no rows"), false
end

local function drive(ctx, options, source, journal)
  local observe = require("straps.workflow_observe")
  local loop = require("straps.loop")
  local children = {}
  journal.before_start = function()
    assert(journal.tokens < options.max_tokens, "workflow reached max_tokens")
  end
  local closing
  local function release(child)
    local unregister = children[child]
    if unregister then unregister() end
    children[child] = nil
    observe.detach(child)
    require("straps.workflow_finish").clear(child)
  end
  local function close()
    if closing then return end
    closing = true
    local function settle()
      for child in pairs(children) do
        if not loop.running(child) then release(child) end
      end
      if next(children) then vim.defer_fn(settle, 50) else journal:close() end
    end
    for child in pairs(children) do pcall(loop.stop, child) end
    vim.schedule(settle)
  end
  local unregister = ctx.on_cancel(close, true)
  local function run(leaf, cctx)
    assert(not closing and not ctx.cancelled(), "workflow cancelled")
    if leaf.kind == "begin" or leaf.kind == "end" then
      journal:barrier(leaf)
      return true
    end
    local writes, extra = prepare(leaf, options)
    local ticket = journal:begin(leaf, writes, extra)
    if ticket.reused then return ticket.value end
    local state, owned = {}, {}
    function state.child(child)
      assert(not closing, "workflow cancelled")
      owned[child], state.child_id = true, child
      children[child] = ctx.on_cancel(function() loop.stop(child) end, true)
      observe.attach(child, state)
    end
    function state.file(path, write) ticket:file(path, write) end
    function state.usage(n) ticket:record("usage", { tokens = n }) end
    function state.stopped(child, reason) if child == state.child_id then state.reason = reason end end
    function state.timeout()
      state.timed_out = true
      local ok, err = pcall(ticket.timeout, ticket)
      if not ok then state.error = err end
    end
    local ok, value, failed = pcall(execute, leaf, cctx, state)
    if closing then error("workflow cancelled", 0) end
    for _, descendant in ipairs(loop.running_sessions()) do
      if observe.find(descendant) == state and not owned[descendant] then
        owned[descendant], children[descendant] = true, false
      end
    end
    for child in pairs(owned) do
      if loop.running(child) then error("workflow child failed to stop", 0) end
    end
    for child in pairs(owned) do
      release(child)
    end
    if state.error then error(state.error, 0) end
    ticket:finish(value, not ok or failed, 0)
    if not ok then error(value, 0) end
    return value
  end
  local function dispatch(batch)
    local jobs, values = {}, {}
    for i, leaf in ipairs(batch) do jobs[i] = function(cctx) return run(leaf, cctx) end end
    local results = ctx.run_parallel(jobs, { nested = true })
    for i, result in ipairs(results) do
      if not result.ok then error(result.value, 0) end
      values[i] = result.value
    end
    return values
  end
  local ok, result = pcall(require("straps.workflow_script").run, ctx, source, options.args or vim.empty_dict(), dispatch)
  if unregister then unregister() end
  if next(children) then close() elseif not closing then journal:close() end
  if not ok then error("workflow " .. journal.id .. ": " .. tostring(result), 0) end
  return vim.json.encode({ id = journal.id, result = result == nil and vim.NIL or result })
end

function M.run(input, ctx)
  local options = vim.deepcopy(input)
  local source = review(options, ctx)
  return require("straps.checks").waiting(ctx, function()
    local unregister
    local journal = require("straps.workflow_journal").open(options.resume, function(text, choices)
      return question(ctx, text, choices)
    end, function(opened)
      unregister = ctx.on_cancel(function() opened:close() end, true)
    end)
    if unregister then unregister() end
    return drive(ctx, options, source, journal)
  end)
end

return M
