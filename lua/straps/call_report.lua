local M = {}
local records = {}
local answer_ns = vim.api.nvim_create_namespace("straps.child_answer")
local unloaded_answer_rows = {}

local endings = {
  ok = "finished",
  error = "crashed",
  max_turns = "hit its turn limit",
  stalled = "stopped without producing an answer",
  blank = "stopped without producing an answer",
  truncated = "was cut off at its output token limit, so its answer is incomplete",
  refused = "stopped because the model refused the request",
  cancelled = "was cancelled",
}

function M.ending(reason, stopped)
  if stopped and reason ~= "ok" then return "was stopped before it finished" end
  if stopped == false and reason == "cancelled" then return "was cancelled by its provider" end
  return endings[tostring(reason)] or ("ended (" .. tostring(reason) .. ")")
end

local function mark_answer(child, row)
  unloaded_answer_rows[child] = nil
  row = math.min(row, vim.api.nvim_buf_line_count(child) - 1)
  vim.api.nvim_buf_set_extmark(child, answer_ns, row, 0, { id = 1, right_gravity = false })
end

local function answer_row(child)
  return unloaded_answer_rows[child] or vim.api.nvim_buf_get_extmark_by_id(child, answer_ns, 1, {})[1]
end

vim.api.nvim_create_autocmd({ "BufUnload", "BufReadPost", "BufNewFile", "BufWipeout" }, {
  group = vim.api.nvim_create_augroup("straps_child_answer", { clear = true }),
  callback = function(ev)
    local child = ev.buf
    if ev.event == "BufWipeout" then
      unloaded_answer_rows[child] = nil
    elseif ev.event == "BufUnload" then
      unloaded_answer_rows[child] = answer_row(child)
    elseif unloaded_answer_rows[child] then
      vim.schedule(function()
        local row = unloaded_answer_rows[child]
        if row and vim.api.nvim_buf_is_loaded(child) then mark_answer(child, row) end
      end)
    end
  end,
})

local function without_declarations(text)
  local evidence, kept, removed = require("straps.evidence"), {}, false
  for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
    local blank = not line:find("%S")
    if evidence.is_declaration(line) then
      removed = true
    elseif removed and blank and #kept > 0 and not kept[#kept]:find("%S") then
      removed = false
    else
      kept[#kept + 1], removed = line, false
    end
  end
  while #kept > 0 and not kept[#kept]:find("%S") do kept[#kept] = nil end
  while #kept > 0 and not kept[1]:find("%S") do table.remove(kept, 1) end
  return table.concat(kept, "\n")
end

function M.answer(child)
  if not vim.api.nvim_buf_is_loaded(child) then return "" end
  local row = answer_row(child)
  if not row then return "" end
  local state = require("straps.state")
  local first
  for i, block in ipairs(state.list_blocks(child)) do
    if block.marker_lnum > row + 1 then first = i; break end
  end
  if not first then return "" end
  local messages = state.messages(child, first)
  local last = #messages
  while last > 0 and messages[last].role ~= "assistant" do last = last - 1 end
  for i = last, 1, -1 do
    if messages[i].role == "assistant" then
      local finals, legacy, after, prose = {}, {}, {}, false
      for _, part in ipairs(messages[i].content) do
        local text = part.type == "text" and without_declarations(part.text) or ""
        if state.has_visible_text(text) then
          prose = true
          if part.phase == "final_answer" then
            finals[#finals + 1], after = text, {}
          elseif part.phase ~= "commentary" then
            legacy[#legacy + 1], after[#after + 1] = text, text
          end
        end
      end
      if prose then return table.concat(#finals > 0 and vim.list_extend(finals, after) or legacy, "\n") end
    elseif vim.iter(messages[i].content):any(function(part) return part.type ~= "tool_result" end) then
      return ""
    end
  end
  return ""
end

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
  record.child = child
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

local function answer_after_transcript(child)
  mark_answer(child, math.max(0, require("straps.state").transcript_end(child) - 1))
end

function M.start(child, run, record)
  if vim.b[child].straps_parent or record then answer_after_transcript(child) end
  local bound = records[child]
  if bound and run.source == "user" then
    vim.b[child].straps_spawn_claimed = nil
  elseif bound and bound.finished_ctx then
    bound.later = { run = run }
  end
  if not record or records[child] ~= record or record.status ~= "unavailable" then return end
  record.run, record.status = run, "unfinished"
  record.blocks = setmetatable({}, { __mode = "k" })
end

function M.active(record)
  return record ~= nil and record.status == "unfinished"
end

function M.later(record)
  return record and record.later or nil
end

function M.outcome_of(record)
  local from = M.later(record) or record
  return from.reason, from.stopped
end

function M.end_run(record, run, reason, stopped)
  local ended = record.later
  if ended and ended.run == run then
    ended.reason, ended.stopped, ended.ended, ended.answer = reason, stopped, true, M.answer(record.child)
  elseif M.matches(record, run.ctx) then
    record.reason, record.stopped = reason, stopped
  end
end

function M.can_stop(parent, child, run)
  local record = records[child]
  if not record then return true end
  if record.parent ~= parent then return false end
  local later = M.later(record)
  return (M.active(record) and record.run == run) or (later ~= nil and later.run == run)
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
  record.answer = M.answer(child)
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
