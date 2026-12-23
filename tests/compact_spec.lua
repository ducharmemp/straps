-- tests/compact_spec.lua — fn.compact, state.list_blocks and auto-compaction.
--   busted tests/compact_spec.lua
-- No network: fn.provider is a scripted stub driving five fat tool turns;
-- the REAL fn.compact (registered by provider.register()) does the editing.

local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path


local straps = require("straps")
-- Hermetic: durable sessions write under a throwaway dir, never the real data dir.
straps.config.session_dir = vim.fn.tempname()
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
require("straps.provider").register() -- registers fn.compact (and friends)

local function define(name, kind, doc, source)
  registry.define({ name = name, kind = kind, capability = kind == "tool" and "agent_tool" or nil, doc = doc, source = source })
end

define("hook.confirm", "hook", "test: allow all", "return function() return true end")

-- Fat tool: ~8KB single-line result with a distinctive per-turn tag, so
-- compaction savings are unambiguous and stubs are identifiable.
define("tool.fat", "tool", "test: fat output", [==[
return function(input)
  return "FAT-RESULT-" .. tostring(input.n) .. " " .. string.rep("x", 8000)
end
]==])

-- Five tool turns; the fifth carries stop_reason end_turn so the run ends on
-- a tool turn (the last 2 assistant turns are turns 4 and 5). Inputs are
-- >200 bytes pretty-printed, so old tool_use blocks are compaction-eligible.
define("fn.provider", "fn", "test: five fat tool turns", [==[
return function(req, ctx)
  _G.compact_test_calls = _G.compact_test_calls + 1
  local n = _G.compact_test_calls
  ctx.await(function(resolve) vim.defer_fn(resolve, 2) end)
  return {
    stop_reason = n < 5 and "tool_use" or "end_turn",
    content = { { type = "tool_use", id = "t" .. n, name = "fat",
      input = { n = n, pad = string.rep("p", 300) } } },
  }
end
]==])

local function buf_bytes(bufnr)
  return vim.api.nvim_buf_get_offset(bufnr, vim.api.nvim_buf_line_count(bufnr))
end

local function buf_text(bufnr)
  return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
end

local function run_fat_session()
  _G.compact_test_calls = 0
  local bufnr = state.new_session()
  state.append(bufnr, "user", nil, "eat context")
  loop.start(bufnr)
  assert(vim.wait(10000, function() return not loop.running(bufnr) end, 10),
    "run did not finish within 10s")
  return bufnr
end

local FAT = string.rep("x", 8000)

local bufnr = run_fat_session()
local size_before = buf_bytes(bufnr)

it("state.list_blocks indexes the transcript", function()
  local blocks = state.list_blocks(bufnr)
  assert(blocks[1].kind == "system" and blocks[1].marker_lnum == 1, "first block should be system at line 1")
  local kinds = {}
  for _, b in ipairs(blocks) do
    kinds[b.kind] = (kinds[b.kind] or 0) + 1
    assert(b.marker_lnum < b.first_lnum, "first_lnum must exclude the marker line")
  end
  assert(kinds.tool_use == 5 and kinds.tool_result == 5,
    "want 5 tool_use + 5 tool_result blocks, got " .. vim.inspect(kinds))
  assert(kinds.assistant == 5, "want 5 assistant blocks, got " .. tostring(kinds.assistant))
  -- last block is the trailing empty user marker: empty content range
  local last = blocks[#blocks]
  assert(last.kind == "user" and last.first_lnum > last.last_lnum,
    "trailing user block should have an empty content range")
end)

local summary
it("fn.compact shrinks old tool blocks and reports it", function()
  -- Measure against the compactable portion only: the system block is
  -- fixed overhead compaction never touches, and its size tracks the core
  -- prompt — including it would make this a test of prompt length.
  local sys = state.list_blocks(bufnr)[1]
  assert(sys.kind == "system", "first block should be system")
  local sys_bytes = #table.concat(
    vim.api.nvim_buf_get_lines(bufnr, sys.first_lnum - 1, sys.last_lnum, false), "\n")
  summary = registry.call("fn.compact", bufnr)
  assert(type(summary) == "string" and summary:find("compacted", 1, true) == 1,
    "unexpected summary: " .. tostring(summary))
  assert(summary:find("compacted 6 blocks", 1, true),
    "want 6 blocks (3 tool_use + 3 tool_result): " .. summary)
  local size_after = buf_bytes(bufnr)
  assert(size_after - sys_bytes < (size_before - sys_bytes) / 2,
    ("buffer only shrank %d -> %d bytes (system block: %d)")
      :format(size_before, size_after, sys_bytes))
end)

it("last 2 assistant turns untouched, older ones stubbed", function()
  local text = buf_text(bufnr)
  assert(text:find("FAT-RESULT-4 " .. FAT, 1, true), "turn 4 tool_result was touched")
  assert(text:find("FAT-RESULT-5 " .. FAT, 1, true), "turn 5 tool_result was touched")
  for i = 1, 3 do
    assert(not text:find("FAT-RESULT-" .. i .. " " .. FAT, 1, true),
      "turn " .. i .. " tool_result not compacted")
  end
  local stubs = 0
  for _ in text:gmatch("%[compacted: was ") do stubs = stubs + 1 end
  assert(stubs == 3, "want 3 stubs, found " .. stubs)
  assert(text:find("bytes] FAT-RESULT-1", 1, true), "stub missing the first-line snippet")
end)

it("parse stays valid: alternating roles, ids intact, old inputs {}", function()
  local parsed = state.parse(bufnr)
  assert(parsed.system and parsed.system ~= "", "system block lost")
  local prev
  for _, msg in ipairs(parsed.messages) do
    assert(msg.role ~= prev, "adjacent messages share role " .. tostring(msg.role))
    prev = msg.role
  end
  local uses, results = {}, {}
  for _, msg in ipairs(parsed.messages) do
    for _, part in ipairs(msg.content) do
      if part.type == "tool_use" then uses[part.id] = part end
      if part.type == "tool_result" then results[part.tool_use_id] = part end
    end
  end
  for i = 1, 5 do
    assert(uses["t" .. i], "missing tool_use t" .. i)
    assert(results["t" .. i], "missing tool_result t" .. i)
  end
  for i = 1, 3 do
    assert(next(uses["t" .. i].input) == nil, "old tool_use t" .. i .. " input should be {}")
  end
  assert(uses.t4.input.pad and uses.t5.input.pad, "recent tool_use inputs were touched")
end)

it("keeps the user's answers to ask_user and ask_app with their questions, and compacts other results", function()
  local words = ("Do not push anything. "):rep(20)
  local cases = {
    { "ask_user", "user answered: " .. words, true },
    { "ask_user", "user chose option 2: " .. words, true },
    { "ask_user", "user dismissed the question without choosing " .. words, false },
    { "ask_app", vim.json.encode({ text = words, note = "not quoted" }), true },
    { "ask_app", vim.json.encode({ text = words, reply_to = "q" }), true },
    { "ask_app", "note " .. words, false },
    { "ask_app", vim.json.encode({ text = words, note = "not quoted" }), false, true },
    { "fat", "user answered: " .. words, false },
  }
  for i, case in ipairs(cases) do
    local b = state.new_session()
    state.append(b, "user", nil, "go")
    state.append(b, "assistant", nil, "asking")
    state.append(b, "tool_use", { id = "q", name = case[1] }, vim.json.encode({ question = ("Push now? "):rep(60) }))
    state.append(b, "tool_use", { id = "other", name = "fat" }, vim.json.encode({ pad = ("other input "):rep(60) }))
    state.append(b, "tool_result", { id = "q", is_error = case[4] == true }, case[2])
    state.append(b, "tool_result", { id = "other" }, "other result\n" .. ("fat "):rep(60))
    local before = buf_text(b)
    local out = registry.call("fn.compact", b, { keep_turns = 0 })
    local text = buf_text(b)
    assert.equals(case[3], text:find(case[2], 1, true) ~= nil, "answer of case " .. i)
    assert.equals(case[3], text:find("Push now? Push now?", 1, true) ~= nil, "question of case " .. i)
    assert.is_nil(text:find("other input other input", 1, true))
    assert.matches("] other result", text, 1, true)
    assert.matches(case[3] and "^compacted 2 blocks" or "^compacted 4 blocks", out)
    assert.is_true(#text < #before)
  end
end)

it("replaces only the large content of an answered question, and keeps the block valid JSON", function()
  local question, options = ("Push now? "):rep(60), { "yes", { label = "no", preview = ("diff "):rep(60) } }
  for _, tool in ipairs({ "ask_user", "ask_app" }) do
    local answer = tool == "ask_user" and "user chose option 1: yes" or vim.json.encode({ text = "yes", reply_to = "q" })
    for _, case in ipairs({
      { "\n  first \"line\" é " .. ("z"):rep(200000), "[compacted: was 200019 bytes]   first \"line\" é " .. ("z"):rep(62) },
      { ("z"):rep(200), ("z"):rep(200) },
      { ("z"):rep(201), "[compacted: was 201 bytes] " .. ("z"):rep(80) },
      { nil, nil },
    }) do
      local b = state.new_session()
      state.append(b, "user", nil, "go")
      state.append(b, "tool_use", { id = "q", name = tool },
        vim.json.encode({ question = question, options = options, content = case[1], filetype = "diff",
          empty = {}, object = vim.empty_dict() }))
      state.append(b, "tool_result", { id = "q", is_error = false }, answer)
      state.append(b, "assistant", nil, "later")
      local size = buf_bytes(b)
      local out = registry.call("fn.compact", b, { keep_turns = 0 })
      assert.matches(case[1] ~= case[2] and "^compacted 1 blocks" or "^nothing to compact", out)
      local input = state.parse(b).messages[2].content[1].input
      assert.same({ question = question, options = options, content = case[2], filetype = "diff", empty = {}, object = {} }, input)
      assert.matches('"empty":[]', buf_text(b), 1, true)
      assert.matches('"object":{}', buf_text(b), 1, true)
      assert.matches(answer, buf_text(b), 1, true)
      assert.is_true(buf_bytes(b) <= size)
      assert.equals("nothing to compact", registry.call("fn.compact", b, { keep_turns = 0 }))
    end
  end
end)

it("second fn.compact is a stable no-op", function()
  local size = buf_bytes(bufnr)
  local s2 = registry.call("fn.compact", bufnr)
  assert(s2 == "nothing to compact", "second compact returned: " .. tostring(s2))
  assert(buf_bytes(bufnr) == size, "second compact changed the buffer")
end)

for _, setting in ipairs({ "auto_compact_bytes", "auto_compact_tokens" }) do
  it("ignores retired threshold " .. setting .. " during a live run", function()
    straps.config[setting] = 1
    local ok, b = pcall(run_fat_session)
    straps.config[setting] = nil
    assert(ok, tostring(b))
    assert.equals(5, _G.compact_test_calls)
    assert.truthy(buf_text(b):find("FAT-RESULT-1 " .. FAT, 1, true))
  end)
end

it("state.list_blocks is cached on changedtick and invalidated by any edit", function()
  local b = state.new_session()
  state.append(b, "user", nil, "cache me")
  local a1 = state.list_blocks(b)
  local a2 = state.list_blocks(b)
  assert(a1 ~= a2, "each call must return a fresh outer array")
  assert(#a1 == #a2 and a1[1] == a2[1] and a1[#a1] == a2[#a2],
    "same changedtick must reuse the cached block tables")
  table.insert(a1, { kind = "bogus" })
  assert(#state.list_blocks(b) == #a2, "mutating a returned array must not leak into the cache")
  local n = #a2
  state.append(b, "user", nil, "edited")
  local a3 = state.list_blocks(b)
  assert(a3[1] ~= a2[1], "an edit must invalidate the cached block tables")
  assert(#a3 == n + 1 and a3[#a3].kind == "user", "the new block must be indexed after the edit")
  vim.api.nvim_buf_set_lines(b, 0, -1, false, { "%%[straps:system]%%", "only" })
  assert(#state.list_blocks(b) == 1, "a direct nvim_buf_set_lines must invalidate too")
  vim.api.nvim_buf_set_lines(b, 1, 2, false, { "%%[straps:user]%% x" })
  assert(#state.list_blocks(b) == 2, "an in-place edit that keeps the line count must invalidate too")
  local other = state.new_session()
  assert(#state.list_blocks(other) >= 2, "a second live buffer is indexed on its own")
  local before = state._blocks_cache_size()
  vim.api.nvim_buf_delete(b, { force = true })
  state.append(other, "user", nil, "miss")
  state.list_blocks(other)
  assert(state._blocks_cache_size() == before - 1,
    "a miss must sweep the wiped buffer's entry: " .. before .. " -> " .. state._blocks_cache_size())
end)

it("compacting a BATCHED turn keeps pairing and API-valid alternation", function()
  -- The two-phase loop writes batches as use,use,result,result. Compaction
  -- rewrites old tool blocks in place; the batch shape must survive.
  local b = state.new_session()
  state.append(b, "user", nil, "do three batched rounds")
  -- Inputs above the 200-byte threshold so old ones get stubbed to {}.
  local fat_input = '{\n  "x": "' .. string.rep("z", 300) .. '"\n}'
  for turn = 1, 3 do
    state.append(b, "assistant", nil, "turn " .. turn)
    state.append(b, "tool_use", { id = "a" .. turn, name = "ping" }, fat_input)
    state.append(b, "tool_use", { id = "b" .. turn, name = "ping" }, fat_input)
    state.append(b, "tool_result", { id = "a" .. turn, is_error = false },
      "BATCH-RESULT-a" .. turn .. " " .. FAT)
    state.append(b, "tool_result", { id = "b" .. turn, is_error = false },
      "BATCH-RESULT-b" .. turn .. " " .. FAT)
  end

  local s = registry.call("fn.compact", b, { keep_turns = 2 })
  assert(s:find("compacted", 1, true) == 1, "unexpected summary: " .. tostring(s))

  local text = buf_text(b)
  assert(not text:find("BATCH-RESULT-a1 " .. FAT, 1, true), "old batch result a1 not compacted")
  assert(not text:find("BATCH-RESULT-b1 " .. FAT, 1, true), "old batch result b1 not compacted")
  assert(text:find("BATCH-RESULT-a3 " .. FAT, 1, true), "recent batch result was touched")

  local parsed = state.parse(b)
  for i = 2, #parsed.messages do
    assert(parsed.messages[i].role ~= parsed.messages[i - 1].role,
      "roles stopped alternating at message " .. i)
  end
  -- Every batch must survive as ONE assistant message with both tool_use
  -- blocks, immediately followed by ONE user message with both results.
  local batches = 0
  for i, m in ipairs(parsed.messages) do
    if m.role == "assistant" then
      local uses = {}
      for _, p in ipairs(m.content) do
        if p.type == "tool_use" then uses[#uses + 1] = p.id end
      end
      if #uses > 0 then
        batches = batches + 1
        assert(#uses == 2, "batch lost a tool_use: " .. table.concat(uses, ","))
        local nxt = parsed.messages[i + 1]
        assert(nxt and nxt.role == "user", "no user message after a batch")
        local results = {}
        for _, p in ipairs(nxt.content) do
          if p.type == "tool_result" then results[#results + 1] = p.tool_use_id end
        end
        assert(#results == 2 and results[1] == uses[1] and results[2] == uses[2],
          "pairing broken after compaction: " .. table.concat(results, ","))
      end
    end
  end
  assert(batches == 3, "expected 3 batched turns, found " .. batches)
  -- Compacted tool_use inputs collapse to {} but stay valid JSON objects.
  local p1 = parsed.messages
  local found_stub = false
  for _, m in ipairs(p1) do
    for _, part in ipairs(m.content) do
      if part.type == "tool_use" and part.id == "a1" then
        assert(type(part.input) == "table" and next(part.input) == nil,
          "compacted tool_use input should be an empty object")
        found_stub = true
      end
    end
  end
  assert(found_stub, "tool_use a1 disappeared from the parse")
end)

it(":StrapsCompact command smoke", function()
  vim.g.loaded_straps = nil
  vim.cmd("source " .. vim.fn.fnameescape(root .. "/plugin/straps.lua"))
  vim.api.nvim_set_current_buf(bufnr)
  vim.cmd.StrapsCompact() -- errors (including resolve failures) fail the case
end)

it("compaction stubs never split a multi-byte character", function()
  local b = state.new_session()
  state.append(b, "user", nil, "go")
  for turn = 1, 3 do
    state.append(b, "assistant", nil, "turn " .. turn)
    state.append(b, "tool_use", { id = "u" .. turn, name = "x" }, "{}")
    state.append(b, "tool_result", { id = "u" .. turn, is_error = false },
      "a" .. string.rep("\195\169", 60))
  end
  registry.call("fn.compact", b, { keep_turns = 1 })
  local function utf8_valid(s)
    local rest = s:gsub("[\194-\223][\128-\191]", ""):gsub("[\224-\239][\128-\191][\128-\191]", "")
      :gsub("[\240-\244][\128-\191][\128-\191][\128-\191]", "")
    return not rest:find("[\128-\255]")
  end
  local stubs = 0
  for _, l in ipairs(vim.api.nvim_buf_get_lines(b, 0, -1, false)) do
    if l:find("^%[compacted: was ") then
      stubs = stubs + 1
      assert(utf8_valid(l), "compaction stub is not valid UTF-8")
    end
  end
  assert(stubs == 2, "expected 2 stubs, got " .. stubs)
end)
