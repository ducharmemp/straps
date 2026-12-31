local handles = require('straps.handles')
local infer = require('straps.infer')
local M = {}

function M.workflow_rows(input, items, rows)
  local journal = require('straps.workflow_journal')
  local result, occurrences = {}, {}
  for i, row in ipairs(rows) do
    local source = input.from and input.from.tasks and 'task' or row.source or row.location
    local key = journal.hash({ source, items[i].text or '' })
    occurrences[key] = (occurrences[key] or 0) + 1
    result[i] = { id = key .. ':' .. occurrences[key], index = row.index, source = source, status = row.status,
      value = row.value, answer = row.answer }
  end
  return result
end
local function schedule(ctx, plan, token)
  local rows, waiting, sleeping = {}, {}, {}
  local cursor, unstarted, available = 1, #plan.items, plan.max_requests
  local total, pending, stopped = 0, 0, false
  local issued, next_ticket = 0, 1
  local function wake()
    local callbacks = waiting
    waiting = {}
    for _, resolve in ipairs(callbacks) do resolve() end
  end
  local function run(c, item)
    local row = { index = item.index, source = item.source, status = 'not_sent', tokens = 0 }
    local held, started
    local control = {}
    function control.changed()
      stopped = true
      wake()
      for resume in pairs(sleeping) do resume() end
    end
    function control.reserve(cost, extra)
      issued = issued + 1
      local ticket = issued
      while not stopped and not ctx.cancelled() do
        if ticket == next_ticket then
          if available <= (extra and unstarted or 0) then
            next_ticket = next_ticket + 1
            wake()
            return false
          end
          if total + cost <= plan.max_tokens then
            total, pending, held = total + cost, pending + 1, cost
            available, next_ticket = available - 1, next_ticket + 1
            if not started then started, unstarted = true, unstarted - 1 end
            wake()
            return true
          end
          if pending == 0 then control.changed(); return false end
        end
        c.await(function(resolve) waiting[#waiting + 1] = resolve end)
      end
      return false
    end
    function control.settle(status, usage)
      if not held then return end
      local cost = held
      if status == 429 or status == 529 then cost = 0
      elseif usage then cost = usage.input + usage.output end
      row.tokens = row.tokens + cost
      total, pending, held = total - held + cost, pending - 1, nil
      if ctx.workflow and usage then ctx.workflow.usage(usage.input + usage.output) end
      wake()
    end
    function control.retry(seconds)
      if stopped or available <= unstarted or ctx.cancelled() then return false end
      c.await(function(resolve)
        local timer
        local function resume()
          if not sleeping[resume] then return end
          sleeping[resume] = nil
          if timer and not timer:is_closing() then timer:close() end
          resolve()
        end
        sleeping[resume] = true
        timer = vim.defer_fn(resume, seconds * 1000)
        c.on_cancel(resume)
      end)
      return not stopped and not ctx.cancelled()
    end
    local ok, result = pcall(infer.send, token, item, c, control)
    control.settle()
    if not started then unstarted = unstarted - 1 end
    if ok and result and result.ok then
      local quote = plan.quote_field and type(result.value) == 'table' and result.value[plan.quote_field]
      if plan.quote_field and quote ~= vim.NIL and (type(quote) ~= 'string' or quote == '' or not item.input:find(quote, 1, true)) then
        row.status = 'invalid'
      else
        row.status, row.value = 'ok', result.value
      end
    elseif started then
      row.status = ok and result and result.kind == 'invalid' and 'invalid' or 'failed'
    end
    return row
  end
  local function worker(c)
    while cursor <= #plan.items and not stopped and not ctx.cancelled() do
      local i = cursor
      cursor = i + 1
      rows[i] = run(c, plan.items[i])
    end
  end
  local limit = tonumber(require('straps.registry').try_call('fn.fanout_limit')) or 10
  local bodies = {}
  for i = 1, math.min(#plan.items, math.max(1, limit)) do bodies[i] = worker end
  local results = ctx.run_parallel(bodies)
  if ctx.cancelled() then return end
  for _, result in ipairs(results or {}) do assert(result.ok, result.value) end
  for i, item in ipairs(plan.items) do
    rows[i] = rows[i] or { index = item.index, source = item.source, status = 'not_sent', tokens = 0 }
  end
  return rows, total
end

local function publish(store, rows, total)
  local counts = { ok = 0, failed = 0, invalid = 0, not_sent = 0 }
  local lines, unfinished = {}, {}
  for i, row in ipairs(rows) do
    counts[row.status] = counts[row.status] + 1
    if row.status ~= 'ok' then unfinished[#unfinished + 1] = row.index end
    lines[i] = vim.json.encode(row)
  end
  local id, reason = handles.publish(store, 'fanout', { content = table.concat(lines, '\n') .. '\n' }, { source = 'fanout' })
  local summary = { handle = id, error = reason, tokens = total, counts = counts, unfinished = unfinished }
  local out = { vim.json.encode(summary) }
  local bytes = #out[1]
  for i = 1, id and math.min(5, #lines) or #lines do
    bytes = bytes + #lines[i] + 1
    if bytes > 60000 then break end
    out[#out + 1] = lines[i]
  end
  return table.concat(out, '\n')
end

function M.run(input, ctx, items)
  assert(#items <= input.max_requests, ('fanout: %d items exceed max_requests'):format(#items))
  local plan = { items = {}, max_requests = input.max_requests, max_tokens = input.max_tokens, quote_field = input.quote_field }
  local provider = input.provider or require('straps.provider').resolve_provider(ctx.bufnr, require('straps').config)
  for i, item in ipairs(items) do
    plan.items[i] = { input = item.text, source = item.source, index = item.index, instruction = input.instruction,
      schema = input.schema, provider = provider, model = input.model, effort = input.effort,
      max_output_tokens = input.max_output_tokens or 1024 }
  end
  local store, capacity, release
  if not ctx.workflow then
    store = handles.store(ctx.bufnr)
    capacity, release = handles.reserve(store, ctx, true)
    assert(capacity, release or 'fanout: session capture quota exceeded')
  end
  local token, forget
  local ok, rows, total = pcall(function()
    token = infer.approve_batch(ctx, plan)
    if ctx.on_cancel then forget = ctx.on_cancel(function() infer.revoke(token) end, true) end
    return schedule(ctx, plan, token)
  end)
  if forget then forget() end
  if token then infer.revoke(token) end
  if release then release() end
  if not ok then error(rows, 0) end
  if ctx.cancelled() then return 'fanout: cancelled' end
  if ctx.workflow then
    ctx.workflow.rows = M.workflow_rows(input, items, rows)
    return 'fanout: ' .. #rows .. ' entries'
  end
  return publish(store, rows, total)
end

return M
