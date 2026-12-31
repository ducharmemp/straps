local M = {}
local schema = require("straps.schema")
local owners = {}

function M.owns(buf)
  return owners[buf] ~= nil
end

function M.result(buf)
  local owner = owners[buf]
  if owner then return vim.deepcopy(owner.value) end
end

function M.clear(buf)
  if not owners[buf] then return end
  pcall(require("straps.registry").remove, "tool.finish", { scope = buf })
  owners[buf] = nil
end

function M.install(child, returns)
  local valid, why = schema.check(returns)
  if not valid then error("finish: " .. why, 0) end
  local b = vim.b[child]
  local owner = { schema = vim.deepcopy(returns), deadline = b.straps_spawn_started_ms + b.straps_spawn_timeout_ms }
  owners[child] = owner
  local ok, entry = pcall(require("straps.registry").define, {
    name = "tool.finish", kind = "tool", capability = "read", segment_break = true,
    doc = "Call finish with your answer to end the run. Straps skips any calls after finish.",
    input_schema = returns,
    source = [[return function(input, ctx) return require("straps.workflow_finish").validate(ctx.bufnr, input) end]],
  }, { scope = child })
  if not ok then owners[child] = nil; error(entry, 0) end
  owner.identity = entry.identity
  local tools = b.straps_tool_filter
  if tools and #tools > 0 and not vim.tbl_contains(tools, "finish") then
    tools[#tools + 1] = "finish"
    b.straps_tool_filter = tools
  end
end

function M.validate(buf, input)
  local owner = owners[buf]
  if not owner then error("finish: no workflow expects an answer from this session", 0) end
  local valid, why = schema.validate(owner.schema, input, "$")
  if not valid then error("finish: " .. why, 0) end
  return input
end

function M.accept(buf, value)
  local owner = owners[buf]
  local entry = require("straps.registry").get("tool.finish")
  if not owner or not entry or entry.identity ~= owner.identity then return false end
  owner.value = vim.deepcopy(value)
  return true
end

function M.remind(buf)
  local owner = owners[buf]
  vim.uv.update_time()
  if vim.uv.now() >= owner.deadline then return "timeout" end
  if owner.reminded then return "error" end
  owner.reminded = true
  require("straps.state").append(buf, "user", nil, "[straps] Call finish with your answer.")
end

return M
