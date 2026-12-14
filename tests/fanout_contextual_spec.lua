local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
dofile(root .. "/tests/helpers/route_stub.lua").install()
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
vim.env.XDG_DATA_HOME = vim.fn.tempname()
local straps = require("straps").setup({})
straps.config.session_dir = vim.fn.tempname()
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
local findings = require("straps.findings")
local contextual = require("straps.contextual")
local bridge = require("straps.contextual_children")

registry.define({ name = "hook.confirm", kind = "hook", doc = "fixture", source = "return function() return true end" }, { scope = "global" })
registry.define({ name = "fn.provider", kind = "fn", doc = "fixture",
  source = "return function(req, ctx) return _G.fc_provider(req, ctx) end" }, { scope = "global" })

local human, schedule, replay_call, accept
local consent_displays, constructed = 0, {}
local fields = { "outcome", "mode", "targets", "effects", "constraints", "reserved_decisions", "latitude", "unresolved_scope" }
loop.install_human_operations(function(a, b) schedule, replay_call = a, b end)
contextual.setup({ enabled = true, limits = { max_bytes = 1048576, max_depth = 40, max_items = 10000 },
  run_human = schedule, replay = replay_call, disclosure = { approved = true },
  consent_display = function(_, answer) consent_displays = consent_displays + 1; answer("once") end,
  receipts = {
    identity = function() return "fixture" end,
    validate = function() return true end,
    prepare_adoption = function() return { transcript = "local task" }, {} end,
    adopt = function(_, validate_current) return validate_current() end,
    commit = function(_, scope) return type(scope) == "number" end,
  },
  discover = function() return { id = "standing", config_hash = "fixture", sources = {} } end,
  adopt = function(_, answer) accept = answer end,
  resolve_targets = function() return { known = {}, unresolved = {}, checks = {} } end,
  validate_targets = function() return true end,
  assessor_factory = function()
    return {
      synthesize = function(snapshot)
        local spec = { schema_version = 1, task_id = snapshot.task_id, instruction_revision = snapshot.epoch }
        for _, field in ipairs(fields) do spec[field] = { value = {}, sources = { snapshot.adopted[1] } } end
        spec.outcome.value, spec.mode.value = "local task", "implementation"
        return spec, { unsupported_authority = false, untrusted_authority = false, omitted_constraint = false,
          expanded_scope = false, lost_authorization = false, hidden_ambiguity = false }
      end,
      assess = function(binding)
        if _G.fc_ask_fanout and binding.definition.name == "tool.fanout" then
          return { decision = "ask", decision_identity = { boundary = "fanout", targets = { "local" }, effects = { "edit" } } }
        end
        return { decision = "allow", reasons = {}, effects = {}, source_ids = {} }
      end,
    }
  end,
  install = {
    loop = loop.install_contextual,
    human = function(adapter) human = adapter end,
    children = function(adapter)
      bridge.install(adapter, { receipts = { construct = function(options)
        local child = state.new_session(options)
        constructed[#constructed + 1] = child
        return child, {}
      end } })
    end,
  },
})

local parent_turns, worker_turns = {}, {}
local function text_of(buf) return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end
_G.fc_provider = function(_, ctx)
  if vim.b[ctx.bufnr].straps_parent then
    worker_turns[#worker_turns + 1] = ctx.bufnr
    if text_of(ctx.bufnr):find("HANG_FOREVER", 1, true) then
      ctx.await(function(resolve) ctx.on_cancel(resolve) end)
    end
    ctx.emit({ type = "text_delta", text = "worker done" })
    return { content = { { type = "text", text = "worker done" } }, stop_reason = "end_turn" }
  end
  local turn = table.remove(parent_turns, 1)
  if turn then return { content = turn, stop_reason = "tool_use" } end
  ctx.emit({ type = "text_delta", text = "parent done" })
  return { content = { { type = "text", text = "parent done" } }, stop_reason = "end_turn" }
end

local operation_errors = {}
local original_notify = vim.notify
vim.notify = function(msg, ...)
  if tostring(msg):find("human operation failed", 1, true) then operation_errors[#operation_errors + 1] = tostring(msg) end
  return original_notify(msg, ...)
end

local fanout_events = {}
vim.api.nvim_create_autocmd("User", { pattern = "StrapsFanout", callback = function(ev)
  fanout_events[#fanout_events + 1] = vim.deepcopy(ev.data)
end })

local function wait_for(fn, what) assert(vim.wait(10000, fn, 10), what or "condition timed out") end

local function active_session()
  local buf = state.new_session()
  state.append_text(buf, "local task")
  human.create(buf, { ceiling = { allow = { "spawn", "edit" } } })
  local enqueued = 0
  accept = nil
  human.submit(buf, "local task", function() enqueued = enqueued + 1 end)
  wait_for(function() return accept ~= nil end, "no adoption prompt")
  accept(true)
  wait_for(function() return enqueued == 1 end, "adoption did not enqueue")
  assert.equals("active", require("straps.authorization").snapshot(buf).status)
  return buf
end

local function jobs(buf)
  local a, b = vim.fn.tempname() .. ".txt", vim.fn.tempname() .. ".txt"
  vim.fn.writefile({ "one" }, a)
  vim.fn.writefile({ "two" }, b)
  findings.set_locations(buf, { title = "jobs", items = {
    { filename = a, lnum = 1, text = "replace one with ONE" }, { filename = b, lnum = 1, text = "replace two with TWO" } } })
end

it("prepares and starts every worker under the contextual coordinator", function()
  local buf = active_session()
  jobs(buf)
  constructed, worker_turns, consent_displays = {}, {}, 0
  _G.fc_ask_fanout = true
  parent_turns = { { { type = "tool_use", id = "fan", name = "fanout", input = { model = "cheap-model" } } } }
  state.append_text(buf, "fan out")
  loop.start(buf)
  wait_for(function() return not loop.running(buf) end, "parent run did not end")
  _G.fc_ask_fanout = nil
  local out = text_of(buf)
  assert.equals(2, #constructed, out)
  assert.equals(2, #worker_turns, out)
  assert.truthy(out:find("fanout: 2 entries on cheap-model: 2 finished", 1, true), out)
  assert.equals(1, consent_displays)
end)

it("runs its workers and appends its result when replayed through a human-override replay", function()
  local buf = active_session()
  jobs(buf)
  constructed, worker_turns = {}, {}
  local result
  local desc = { terminal = true, execution_started = false,
    binding = { session = buf, definition = { name = "tool.fanout" }, input = { model = "cheap-model" } } }
  assert.is_true(schedule(buf, function(ctx)
    result = replay_call(desc, ctx, function(confirm, replayctx)
      return registry.gate_tool("fanout", { model = "cheap-model" }, replayctx, { confirm = confirm })
    end)
  end))
  wait_for(function() return text_of(buf):find("fanout: 2 entries on cheap-model", 1, true) ~= nil end,
    "replayed fanout did not append its result")
  assert.is_true(result)
  assert.equals(2, #worker_turns)
  assert.truthy(text_of(buf):find("fanout: 2 entries on cheap-model: 2 finished", 1, true), text_of(buf):sub(-800))
  assert.is_nil(operation_errors[1], operation_errors[1])
end)

it("stops its workers when a replayed fanout is cancelled", function()
  local buf = active_session()
  local a = vim.fn.tempname() .. ".txt"
  vim.fn.writefile({ "one" }, a)
  findings.set_locations(buf, { title = "jobs", items = { { filename = a, lnum = 1, text = "HANG_FOREVER" } } })
  constructed, worker_turns = {}, {}
  local result
  local desc = { terminal = true, execution_started = false,
    binding = { session = buf, definition = { name = "tool.fanout" }, input = { model = "cheap-model" } } }
  assert.is_true(schedule(buf, function(ctx)
    result = replay_call(desc, ctx, function(confirm, replayctx)
      return registry.gate_tool("fanout", { model = "cheap-model" }, replayctx, { confirm = confirm })
    end)
  end))
  wait_for(function() return #worker_turns == 1 end, "worker did not start")
  local worker = worker_turns[1]
  assert.is_true(loop.running(worker))
  fanout_events = {}
  loop.stop(buf)
  wait_for(function() return not loop.running(worker) end, "worker still running after the stop")
  wait_for(function() return #fanout_events > 0 end, "no final StrapsFanout event after the stop")
  assert.equals("cancelled", fanout_events[1].status)
  assert.is_true(result)
  assert.is_nil(operation_errors[1], operation_errors[1])
end)
