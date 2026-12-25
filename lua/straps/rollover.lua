local M = { THRESHOLD = 0.9 }
local state = require("straps.state")
local registry = require("straps.registry")
local provenance = require("straps.provenance")
local providers = require("straps.provider")

local instruction = [[Write a historical handoff for the next session from the conversation above. Preserve the user's goal and corrections, decisions and constraints, exact paths and identifiers, completed work, evidence, failures, and outstanding tasks. Distinguish submitted requests from agent claims, tool results and harness notices. Report uncertainty. Do not continue the task or use tools. Return only the handoff text.]]
local cue = "[straps] Continue the current work using the historical handoff above."

local function positive(n)
  return type(n) == "number" and n > 0 and n < math.huge and n or nil
end

local function native(bufnr, config)
  if not registry.is_default("fn.provider") then return end
  local provider = providers.resolve_provider(bufnr, config)
  if not provider or not registry.is_default("fn.provider_" .. provider) then return end
  local builder = provider == "openai" and "fn.openai_codex_request" or "fn.anthropic_messages"
  if not registry.is_default(builder) then return end
  local model = providers.resolve_model(provider, bufnr, config)
  local entry = providers.model_entry(provider, model, config) or {}
  return positive(entry.context) or positive(entry.input_limit) or positive(entry.context_limit)
end

function M.eligible(bufnr)
  return vim.bo[bufnr].buftype == "" and vim.api.nvim_buf_get_name(bufnr) ~= "" and native(bufnr, require("straps").config)
end

local observations = {}

function M.clear(bufnr)
  observations[bufnr] = nil
end

local function input_tokens(usage)
  if type(usage) ~= "table" or usage.input_tokens == nil then return end
  local total = 0
  for _, field in ipairs({ "input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens" }) do
    local n = usage[field]
    if n ~= nil then
      if type(n) ~= "number" or n < 0 or n % 1 ~= 0 then return end
      total = total + n
    end
  end
  return positive(total)
end

local function fingerprint(p, replay)
  local body = p.body
  local key = p.provider == "openai" and "input" or "messages"
  local history, fields = {}, {}
  local encode = require("straps.buffer_reasoning").encode
  for i, item in ipairs(body[key]) do
    if key == "messages" and type(item.content) == "table" then
      item = vim.deepcopy(item)
      for _, block in ipairs(item.content) do block.cache_control = nil end
    end
    history[i] = vim.fn.sha256(encode(item))
  end
  for name, value in pairs(body) do
    if name ~= key then fields[name] = vim.fn.sha256(encode(value)) end
  end
  return { provider = p.provider, model = p.model, route = p.route, identity = p.route_identity,
    history = history, fields = fields, key = key, replay = replay }
end

function M.observe(prepared, usage, wire_bytes)
  local tokens = input_tokens(usage)
  if not tokens or not prepared.route_identity then return end
  local observed = fingerprint(prepared, wire_bytes - #vim.json.encode(prepared.body))
  observed.tokens = tokens
  return observed
end

function M.record(bufnr, observation)
  observations[bufnr] = observation
end

local function incremental(previous, p, replay)
  if not previous or previous.provider ~= p.provider or previous.model ~= p.model
    or previous.route ~= p.route or previous.identity ~= p.route_identity then return end
  local current = fingerprint(p, replay)
  for i, digest in ipairs(previous.history) do
    if current.history[i] ~= digest then return end
  end
  local bytes = math.max(0, current.replay - previous.replay)
  for i = #previous.history + 1, #current.history do bytes = bytes + #vim.json.encode(p.body[current.key][i]) + 1 end
  for name, digest in pairs(current.fields) do
    if previous.fields[name] ~= digest then bytes = bytes + #vim.json.encode({ [name] = p.body[name] }) end
  end
  return previous.tokens + math.ceil(bytes * 1.3 / 3)
end

local function account(prepared, config, replay_bytes, previous)
  local entry = prepared.model_entry or {}
  local anthropic = prepared.provider == "anthropic"
  local input = positive(entry.input_limit) or (anthropic and positive(entry.context))
  local combined = positive(entry.context_limit) or (not anthropic and positive(entry.context))
  if combined then
    local output = positive(prepared.output_reserve)
    if not output and prepared.route == "codex" then output = positive(config.max_tokens) or positive(config.default_max_tokens) end
    assert(output, "rollover: no output reservation for combined context")
    input = math.min(input or math.huge, combined - output)
  end
  assert(input and input > 0, "rollover: no input allowance for this route")
  local replay = replay_bytes or 0
  local matched = incremental(previous, prepared, replay)
  return matched or math.ceil((#vim.json.encode(prepared.body) + replay) * 1.3 / 3) + 64, input
end

local function route(p)
  return { provider = p.provider, model = p.model, route = p.route, identity = p.route_identity,
    output = p.output_reserve, entry = p.model_entry, thinking = p.body.thinking,
    reasoning = p.body.reasoning, effort = p.body.output_config }
end

local function handoff(response)
  assert(type(response) == "table" and response.complete == true and not response.truncated and not response.progress_only and not response.refused
    and (response.stop_reason == "end_turn" or response.stop_reason == "stop") and type(response.content) == "table"
    and vim.islist(response.content) and (not response.tool_calls or not next(response.tool_calls)), "rollover: incomplete summary")
  local parts = {}
  for _, part in ipairs(response.content) do
    assert(type(part) == "table" and part.type == "text" and type(part.text) == "string", "rollover: non-text summary")
    if part.phase ~= "commentary" then parts[#parts + 1] = part.text end
  end
  local text = table.concat(parts, "")
  assert(text:find("%S") and not text:find("%z") and text == state.utf8_scrub(text), "rollover: empty or invalid summary")
  return text
end

local ANSWER_BYTES = { 32000, 8000, 0 }

local function copied_answers(snap, blocks, budget)
  local answers = state.user_answers(snap.bufnr, blocks)
  local calls, copies, newest = {}, {}, {}
  for i, block in ipairs(blocks) do
    if block.kind == "tool_use" and block.attrs and block.attrs.id then calls[block.attrs.id] = block end
    if answers[i] then
      local lines = {}
      for _, part in ipairs({ calls[block.attrs.id], block }) do
        vim.list_extend(lines, vim.list_slice(snap.lines, part.marker_lnum, part.last_lnum))
        if lines[#lines] ~= "" then lines[#lines + 1] = "" end
      end
      newest[block.attrs.id] = i
      copies[#copies + 1] = { at = i, id = block.attrs.id, lines = lines }
    end
  end
  copies = vim.tbl_filter(function(copy) return newest[copy.id] == copy.at end, copies)
  for i = #copies, 1, -1 do
    budget = budget - #table.concat(copies[i].lines, "\n")
    if budget < 0 then return vim.list_slice(copies, i + 1) end
  end
  return copies
end

local function successor(bufnr, snap, humans, text, goal, answer_bytes)
  local blocks = state.list_blocks(bufnr)
  local answers = copied_answers({ bufnr = bufnr, lines = snap.lines }, blocks, answer_bytes)
  local latest = 0
  for i, block in ipairs(blocks) do
    if block.kind == "user" and block.attrs and block.attrs.submitted_human then latest = i end
  end
  local lines = {}
  if blocks[1] and blocks[1].kind == "system" then lines = vim.list_slice(snap.lines, blocks[1].marker_lnum, blocks[1].last_lnum) end
  local function append(role, value)
    lines[#lines + 1] = "%%[straps:" .. role .. "]%%"
    for _, line in ipairs(vim.split(value, "\n", { plain = true })) do lines[#lines + 1] = state.escape_line(line) end
  end
  append("user", "[straps] Predecessor session path: " .. vim.json.encode(snap.path))
  if humans.original then
    vim.list_extend(lines, provenance.user_lines(humans.original, true))
    lines[#lines + 1] = ""
  end
  local function append_answers(after, before)
    for _, answer in ipairs(answers) do
      if answer.at > after and answer.at < before then vim.list_extend(lines, answer.lines) end
    end
  end
  append_answers(0, latest)
  if humans.latest and (not humans.original or humans.distinct) then
    vim.list_extend(lines, provenance.user_lines(humans.latest, false))
    lines[#lines + 1] = ""
  end
  append_answers(latest, math.huge)
  append("assistant", "Historical handoff:\n" .. text)
  if goal then
    append("user", "[straps] Continue the active goal using the historical handoff above.\n" .. goal.text)
    if goal.feedback then append("user", goal.feedback) end
  else
    append("user", cue)
  end
  return lines
end

local function parse_candidate(lines, humans)
  local scratch = vim.api.nvim_create_buf(false, true)
  local ok, parsed = pcall(function()
    vim.api.nvim_buf_set_lines(scratch, 0, -1, false, lines)
    local actual, reason = provenance.get(scratch)
    assert(not reason, reason)
    assert(actual.original == humans.original and actual.latest == humans.latest, "rollover: successor human messages changed")
    return state.parse(scratch)
  end)
  vim.api.nvim_buf_delete(scratch, { force = true })
  if not ok then error(parsed, 0) end
  return parsed
end

local omitted = '[straps] Tool output omitted for rollover.'

local function reducible_results(messages)
  local answers, results = {}, {}
  for _, message in ipairs(messages) do
    for _, part in ipairs(type(message.content) == 'table' and message.content or {}) do
      if part.type == 'tool_use' and (part.name == 'ask_user' or part.name == 'ask_app') then
        answers[part.id] = true
      elseif part.type == 'tool_result' and not answers[part.tool_use_id] and type(part.content) == 'string' then
        local savings = #vim.json.encode(part.content) - #vim.json.encode(omitted)
        if savings > 0 then results[#results + 1] = { part = part, savings = savings } end
      end
    end
  end
  return results
end
function M.prepare(bufnr, ctx, req, validate, replay_bytes, goal, snapshot)
  if not M.eligible(bufnr) then return end
  local cfg = require("straps").config
  local isolated = setmetatable({ context_isolated = true, context_summary = true, emit = function() end }, { __index = ctx })
  local dry = setmetatable({ context_prepare = true }, { __index = isolated })
  local function prepare(request)
    validate()
    assert(native(bufnr, cfg), "rollover: provider route changed")
    local prepared = registry.call("fn.provider", vim.deepcopy(request), dry)
    validate()
    return prepared
  end
  local ordinary = prepare(req)
  local replay = replay_bytes and ordinary.replay_route and replay_bytes(ordinary) or 0
  local tokens, limit = account(ordinary, cfg, replay, observations[bufnr])
  if tokens < limit * M.THRESHOLD then return end
  if (state.draft_text(bufnr) or "") ~= "" then
    assert(tokens <= limit, "rollover: submit or clear the draft before continuing")
    return
  end
  local store = require("straps.rollover_store")
  local snap = assert(store.capture(bufnr))
  local humans, reason = provenance.get(bufnr)
  if reason then error("rollover: " .. reason, 0) end
  local expected = vim.deepcopy(route(ordinary))
  local function checked(request, bytes, previous)
    local prepared = prepare(request)
    assert(vim.deep_equal(route(prepared), expected), "rollover: provider route changed")
    local n, max = account(prepared, cfg, bytes, previous)
    return n, max, vim.deepcopy(prepared.body)
  end
  local summary = vim.deepcopy(req)
  summary.messages[#summary.messages + 1] = { role = 'user', content = { { type = 'text', text = instruction } } }
  local size, allowance, summary_body = checked(summary, replay, observations[bufnr])
  local reduced = size > allowance
  if reduced then
    local results = reducible_results(summary.messages)
    local remaining = 0
    for i = #results, 1, -1 do
      local result = results[i]
      result.part.content = omitted
      remaining = remaining - result.savings
      if remaining <= 0 or i == 1 then
        size, allowance, summary_body = checked(summary, 0)
        if size <= allowance then break end
        remaining = math.floor((size - allowance - 1) * 3 / 1.3) + 1
      end
    end
    assert(size <= allowance, 'rollover: request exceeds summary input allowance')
  end
  local original_replay = snapshot and ordinary.replay_route and snapshot(ordinary.replay_route)
  if original_replay then
    isolated.rollover_replay = reduced and { route = original_replay.route, native = {}, retained = {} } or original_replay
  end
  isolated.rollover_guard = function(p)
    validate()
    assert(vim.deep_equal(route(p), expected), "rollover: provider route changed before summary dispatch")
    local _, max = account(p, cfg)
    assert(size <= max and vim.deep_equal(summary_body, p.body), 'rollover: unsafe summary dispatch')
    if original_replay then
      assert(vim.deep_equal(original_replay, snapshot(ordinary.replay_route)), 'rollover: reasoning changed')
    end
  end
  local response = registry.call("fn.provider", summary, isolated)
  isolated.rollover_replay = nil
  local retry = validate(true) == false
  local text = handoff(response)
  if retry then
    assert((state.draft_text(bufnr) or "") == "", "rollover: draft changed")
    local current = assert(store.capture(bufnr))
    current.tick, current.modified, current.ctime = snap.tick, snap.modified, snap.ctime
    assert(vim.deep_equal(current, snap), "rollover: source changed during summary")
    return nil, nil, true
  end
  local lines, next_size, next_limit, body
  for _, answer_bytes in ipairs(ANSWER_BYTES) do
    lines = successor(bufnr, snap, humans, text, goal, answer_bytes)
    local parsed = parse_candidate(lines, humans)
    assert(parsed.system == state.parse(bufnr).system, "rollover: successor system changed")
    next_size, next_limit, body = checked(vim.tbl_extend("force", {}, req, { messages = parsed.messages }))
    if next_size < next_limit * M.THRESHOLD then break end
  end
  assert(next_size < next_limit * M.THRESHOLD, "rollover: successor remains under context pressure")
  assert(store.commit(bufnr, snap, lines, validate))
  if expected.route == "codex" then body.prompt_cache_key = vim.b[bufnr].straps_codex_session_id end
  return true, function(prepared)
    assert(native(bufnr, cfg) and providers.resolve_provider(bufnr, cfg) == expected.provider
      and providers.resolve_model(expected.provider, bufnr, cfg) == expected.model, "rollover: successor provider changed")
    if not prepared then return end
    assert(vim.deep_equal(route(prepared), expected) and vim.deep_equal(prepared.body, body), "rollover: successor request changed")
    local n, max = account(prepared, cfg)
    assert(n < max * M.THRESHOLD, "rollover: successor remains under context pressure")
  end
end

return M
