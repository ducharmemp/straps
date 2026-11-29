local M = {}
local records = {}

function M.prepare(parent, names)
  if names == nil then return end
  if type(names) ~= "table" or not vim.islist(names) or #names < 1 or #names > 32 then
    error("spawn: report_calls must list 1 to 32 distinct tool names", 0)
  end
  local registry = require("straps.registry")
  local rows = {}
  for _, name in ipairs(names) do
    local entry = type(name) == "string" and registry.get("tool." .. name)
    if not entry or rows[name] then error("spawn: unknown or duplicate report_calls tool: " .. vim.inspect(name), 0) end
    rows[name] = { identity = entry.identity, count = 0 }
  end
  return { parent = parent, names = vim.list_slice(names), rows = rows, status = "unavailable" }
end

function M.bind(child, record)
  if not record then return end
  records[child] = record
  local function discard()
    record.status, record.run, record.blocks, record.answer = "unavailable", nil, nil, nil
    record.rows, record.names = {}, {}
  end
  vim.api.nvim_create_autocmd("BufUnload", { buffer = child, once = true, callback = discard })
  for _, buf in ipairs({ child, record.parent }) do
    vim.api.nvim_create_autocmd("BufWipeout", { buffer = buf, once = true, callback = function()
      discard()
      records[child] = nil
    end })
  end
end

function M.lookup(parent, child)
  local record = records[child]
  if record and record.parent == parent then return record end
  return nil, record ~= nil
end

function M.matches(record, ctx)
  return record and ctx and ((record.run and record.run.ctx == ctx) or (record.finished_ctx and record.finished_ctx[1] == ctx))
end

function M.start(child, run, record)
  if not record or records[child] ~= record or record.status ~= "unavailable" then return end
  record.run, record.status = run, "unfinished"
  record.blocks = setmetatable({}, { __mode = "k" })
end

function M.active(record)
  return record ~= nil and record.status == "unfinished"
end

function M.can_stop(parent, child, run)
  local record = records[child]
  return not record or (record.parent == parent and M.active(record) and record.run == run)
end

function M.attempt(child, run, block)
  local record = records[child]
  if not record or record.run ~= run or not M.active(record) then return end
  local row = record.rows[block.name]
  if not row then return end
  if record.blocks[block] then return record.blocks[block] end
  local id = block.id
  local attempt = { record = record, row = row, status = "pending", id = type(id) == "string" and #id <= 128 and id:match("^[%w_.:%-]+$") or nil }
  record.blocks[block], row.latest = attempt, attempt
  return attempt
end

function M.body(attempt, identity)
  if not attempt or not M.active(attempt.record) then return false end
  if attempt.row.identity ~= identity then attempt.status = "definition changed"; return false end
  attempt.status = "running"
  attempt.row.count = attempt.row.count + 1
  return true
end

function M.refuse(attempt, identity)
  if attempt and M.active(attempt.record) and attempt.status == "pending" then
    attempt.status = identity and identity ~= attempt.row.identity and "definition changed" or "denied"
  end
end

function M.outcome(attempt, status)
  if attempt and M.active(attempt.record) and attempt.status == "running" then attempt.status = status end
end

function M.withheld(attempt)
  if attempt and M.active(attempt.record) then attempt.withheld = true end
end

function M.appended(attempt)
  if attempt and M.active(attempt.record) then attempt.appended = true end
end

function M.finish(child, run)
  local record = records[child]
  if not record or not M.active(record) or record.run ~= run then return end
  record.finished_ctx = setmetatable({ run.ctx }, { __mode = "v" })
  record.status, record.blocks, record.run = "finished", nil, nil
  for _, row in pairs(record.rows) do
    local a = row.latest
    if a and (a.status == "pending" or a.status == "running") then a.status = "interrupted" end
  end
  local ok, parsed = pcall(require("straps.state").parse, child)
  if ok then
    for i = #parsed.messages, 1, -1 do
      local msg = parsed.messages[i]
      if msg.role == "assistant" then
        local parts = {}
        for _, part in ipairs(msg.content) do if part.type == "text" then parts[#parts + 1] = part.text end end
        if #parts > 0 then record.answer = table.concat(parts, "\n"); break end
      end
    end
  end
end

function M.render(record)
  local lines = { ("Dispatcher call report (%s)"):format(record.status) }
  if record.status ~= "unavailable" then
    for _, name in ipairs(record.names) do
      local row = record.rows[name]
      local line = name .. ": " .. (row.count == 0 and "not called" or ("called %d"):format(row.count))
      local a = row.latest
      if a then
        line = line .. "; latest " .. a.status
        if a.withheld then line = line .. "; result withheld" end
        if a.appended and a.id then line = line .. " (call ID " .. a.id .. ")" end
      end
      lines[#lines + 1] = line
    end
  end
  return table.concat(lines, "\n")
end

return M
