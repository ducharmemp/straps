local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
vim.env.ANTHROPIC_API_KEY = "test-key-not-real"
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
vim.fn.mkdir(vim.env.XDG_CONFIG_HOME, "p")
local straps = require("straps").setup({})
straps.config.session_dir = vim.fn.tempname()
straps.config.provider = "anthropic"
straps.config.gzip = false
straps.config.base_url = "http://straps-fake.invalid"
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
registry.define({ name = "hook.confirm", kind = "hook", source = [[return function() return true end]] })
registry.define({ name = "tool.cnoop", kind = "tool", capability = "agent_tool", doc = "noop", source = [[return function() return "ok" end]] })
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp .. "/bin", "p")
local f = assert(io.open(tmp .. "/bin/curl", "w"))
f:write(("#!%s\nD=%q\nN=$(cat \"$D/n\" 2>/dev/null || echo 0); N=$((N+1)); echo $N > \"$D/n\"\ncat > \"$D/body.$N\"\necho STRAPS_HTTP_STATUS:200 >&2\ncat \"$D/resp.$N\"\n"):format(vim.fn.exepath("bash"), tmp))
f:close()
vim.fn.setfperm(tmp .. "/bin/curl", "rwxr-xr-x")
vim.env.PATH = tmp .. "/bin:" .. vim.env.PATH

local function sse(events)
  local out = {}
  for _, e in ipairs(events) do out[#out + 1] = "event: " .. e.type .. "\ndata: " .. vim.json.encode(e) .. "\n" end
  return table.concat(out, "\n") .. "\n"
end
local function thinking(i)
  return {
    { type = "content_block_start", index = i, content_block = { type = "thinking", thinking = "" } },
    { type = "content_block_delta", index = i, delta = { type = "thinking_delta", thinking = "pondering" } },
    { type = "content_block_delta", index = i, delta = { type = "signature_delta", signature = "SIG-" .. i } },
    { type = "content_block_stop", index = i },
  }
end
local function text(i, t)
  local e = { { type = "content_block_start", index = i, content_block = { type = "text", text = "" } } }
  if t ~= "" then e[#e + 1] = { type = "content_block_delta", index = i, delta = { type = "text_delta", text = t } } end
  e[#e + 1] = { type = "content_block_stop", index = i }
  return e
end
local function tool(i)
  return {
    { type = "content_block_start", index = i, content_block = { type = "tool_use", id = "tu1", name = "cnoop" } },
    { type = "content_block_delta", index = i, delta = { type = "input_json_delta", partial_json = "{}" } },
    { type = "content_block_stop", index = i },
  }
end
local function response(blocks, stop)
  local events = { { type = "message_start", message = { usage = { input_tokens = 1 } } } }
  for _, b in ipairs(blocks) do vim.list_extend(events, b) end
  events[#events + 1] = { type = "message_delta", delta = { stop_reason = stop } }
  events[#events + 1] = { type = "message_stop" }
  return sse(events)
end
local function write(name, s)
  local h = assert(io.open(tmp .. "/" .. name, "w")); h:write(s); h:close()
end

for _, case in ipairs({
  { "thinking + text + tool_use", { thinking(0), text(1, "Alpha-c1"), tool(2) }, { "Alpha-c1" } },
  { "thinking + empty text + tool_use", { thinking(0), text(1, ""), tool(2) }, {} },
  { "thinking + blank text + tool_use", { thinking(0), text(1, "\n\n"), tool(2) }, {} },
  { "thinking + text + tool_use + text", { thinking(0), text(1, "Alpha-c4"), tool(2), text(3, "Omega-c4") }, { "Alpha-c4", "Omega-c4" } },
  { "thinking + text with a declaration + tool_use", { thinking(0), text(1, 'Alpha-c5\n[[straps-evidence]] {"claim":"x","quote":"y"}\n'),
    tool(2) }, { "Alpha-c5" } },
}) do
  it("replays native content and renders each text once: " .. case[1], function()
    vim.fn.delete(tmp .. "/n")
    write("resp.1", response(case[2], "tool_use"))
    write("resp.2", response({ text(0, "Final-done") }, "end_turn"))
    local bufnr = state.new_session()
    finally(function() vim.api.nvim_buf_delete(bufnr, { force = true }) end)
    state.append(bufnr, "user", nil, "question-c")
    loop.start(bufnr)
    assert.is_true(vim.wait(15000, function() return not loop.running(bufnr) end, 20))
    assert.are.equal("ok", vim.b[bufnr].straps_run_reason, table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n"))
    local body1 = vim.json.decode(table.concat(vim.fn.readfile(tmp .. "/body.1"), "\n"))
    local body2 = vim.json.decode(table.concat(vim.fn.readfile(tmp .. "/body.2"), "\n"))
    local assistant = body2.messages[#body2.messages - 1]
    assert.are.equal("assistant", assistant.role)
    assert.are.equal("thinking", assistant.content[1].type)
    assert.are.equal("SIG-0", assistant.content[1].signature)
    local replayed_tool = vim.tbl_filter(function(b) return b.type == "tool_use" end, assistant.content)
    assert.are.equal(1, #replayed_tool)
    assert.are.equal("tu1", replayed_tool[1].id)
    assert.is_not_nil(body1.system)
    assert.is_true(vim.deep_equal(body1.system, body2.system), vim.inspect({ body1.system, body2.system }))
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local all = table.concat(lines, "\n")
    local at = assert(all:find("question-c", 1, true))
    local tail = all:sub(at)
    local pos = 1
    for _, t in ipairs(case[3]) do
      local s, e = tail:find(t, pos, true)
      assert.is_truthy(s, t .. " missing in\n" .. tail)
      assert.is_nil(tail:find(t, e + 1, true))
      pos = e + 1
    end
    for _, block in ipairs(case[2]) do
      local delta = block[2] and block[2].delta
      if delta and delta.type == "text_delta" and delta.text:find("[[straps-evidence]]", 1, true) then
        assert.is_truthy(tail:find(vim.trim(delta.text), 1, true), tail)
      end
    end
  end)
end

it("keeps the text of a block still open at message_stop", function()
  vim.fn.delete(tmp .. "/n")
  local events = { { type = "message_start", message = { usage = { input_tokens = 1 } } },
    { type = "content_block_start", index = 0, content_block = { type = "text", text = "" } },
    { type = "content_block_delta", index = 0, delta = { type = "text_delta", text = "Zq-open-text" } },
    { type = "message_delta", delta = { stop_reason = "end_turn" } },
    { type = "message_stop" } }
  write("resp.1", sse(events))
  local bufnr = state.new_session()
  finally(function() vim.api.nvim_buf_delete(bufnr, { force = true }) end)
  state.append(bufnr, "user", nil, "question-open")
  loop.start(bufnr)
  assert.is_true(vim.wait(15000, function() return not loop.running(bufnr) end, 20))
  local all = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
  local tail = all:sub((assert(all:find("question-open", 1, true))))
  assert.is_truthy(tail:find("Zq-open-text", 1, true), tail)
end)

it("leaves out a tool_use block still open at message_stop", function()
  vim.fn.delete(tmp .. "/n")
  local events = { { type = "message_start", message = { usage = { input_tokens = 1 } } } }
  vim.list_extend(events, text(0, "Zq-before-open-tool"))
  vim.list_extend(events, {
    { type = "content_block_start", index = 1, content_block = { type = "tool_use", id = "tu-open", name = "cnoop" } },
    { type = "content_block_delta", index = 1, delta = { type = "input_json_delta", partial_json = "{" } },
    { type = "message_delta", delta = { stop_reason = "tool_use" } },
    { type = "message_stop" } })
  write("resp.1", sse(events))
  write("resp.2", response({ text(0, "Final-open-tool") }, "end_turn"))
  local bufnr = state.new_session()
  finally(function() vim.api.nvim_buf_delete(bufnr, { force = true }) end)
  state.append(bufnr, "user", nil, "question-open-tool")
  loop.start(bufnr)
  assert.is_true(vim.wait(15000, function() return not loop.running(bufnr) end, 20))
  local all = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
  local tail = all:sub((assert(all:find("question-open-tool", 1, true))))
  assert.is_truthy(tail:find("Zq-before-open-tool", 1, true), tail)
  assert.is_nil(tail:find("tu-open", 1, true), tail)
end)

it("leaves out an open tool_use block that follows a block of an unknown type", function()
  vim.fn.delete(tmp .. "/n")
  local events = { { type = "message_start", message = { usage = { input_tokens = 1 } } },
    { type = "content_block_start", index = 0, content_block = { type = "server_tool_use", id = "srv", name = "x" } },
    { type = "content_block_stop", index = 0 } }
  vim.list_extend(events, text(1, "Zq-before-unknown"))
  vim.list_extend(events, {
    { type = "content_block_start", index = 2, content_block = { type = "tool_use", id = "tu-open-2", name = "cnoop" } },
    { type = "content_block_delta", index = 2, delta = { type = "input_json_delta", partial_json = "{" } },
    { type = "message_delta", delta = { stop_reason = "tool_use" } },
    { type = "message_stop" } })
  write("resp.1", sse(events))
  write("resp.2", response({ text(0, "Final-unknown") }, "end_turn"))
  local bufnr = state.new_session()
  finally(function() vim.api.nvim_buf_delete(bufnr, { force = true }) end)
  state.append(bufnr, "user", nil, "question-unknown")
  loop.start(bufnr)
  assert.is_true(vim.wait(15000, function() return not loop.running(bufnr) end, 20))
  local all = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
  local tail = all:sub((assert(all:find("question-unknown", 1, true))))
  assert.is_truthy(tail:find("Zq-before-unknown", 1, true), tail)
  assert.is_nil(tail:find("tu-open-2", 1, true), tail)
end)

it("marks a refusal as refused", function()
  vim.fn.delete(tmp .. "/n")
  write("resp.1", response({ text(0, "Zq-refusal") }, "refusal"))
  local entry = registry.get("fn.provider_anthropic")
  local original = { source = entry.source, doc = entry.doc }
  _G.zq_anthropic = assert(load(original.source))()
  registry.define({ name = "fn.provider_anthropic", kind = "fn",
    source = [[return function(...) local r = _G.zq_anthropic(...); _G.zq_anthropic_result = r; return r end]] })
  local bufnr = state.new_session()
  finally(function()
    registry.define({ name = "fn.provider_anthropic", kind = "fn", source = original.source, doc = original.doc })
    _G.zq_anthropic, _G.zq_anthropic_result = nil, nil
    vim.api.nvim_buf_delete(bufnr, { force = true })
  end)
  state.append(bufnr, "user", nil, "question-refusal")
  loop.start(bufnr)
  assert.is_true(vim.wait(15000, function() return not loop.running(bufnr) end, 20))
  assert.is_true(_G.zq_anthropic_result.refused)
end)

it("emits each text delta with its content block index", function()
  vim.fn.delete(tmp .. "/n")
  write("resp.1", response({ thinking(0), text(1, "Zq-first"), text(2, "Zq-second") }, "end_turn"))
  local entry = registry.get("fn.provider_anthropic")
  local original = { source = entry.source, doc = entry.doc }
  _G.zq_anthropic, _G.zq_emitted = assert(load(original.source))(), {}
  registry.define({ name = "fn.provider_anthropic", kind = "fn", source = [[return function(req, ctx)
    local emit = ctx.emit
    ctx.emit = function(ev) table.insert(_G.zq_emitted, ev); return emit(ev) end
    return _G.zq_anthropic(req, ctx)
  end]] })
  local bufnr = state.new_session()
  finally(function()
    registry.define({ name = "fn.provider_anthropic", kind = "fn", source = original.source, doc = original.doc })
    _G.zq_anthropic, _G.zq_emitted = nil, nil
    vim.api.nvim_buf_delete(bufnr, { force = true })
  end)
  state.append(bufnr, "user", nil, "question-indexes")
  loop.start(bufnr)
  assert.is_true(vim.wait(15000, function() return not loop.running(bufnr) end, 20))
  assert.are.same({ { 1, 0, "Zq-first" }, { 2, 0, "Zq-second" } }, vim.tbl_map(function(ev)
    return { ev.output_index, ev.content_index, ev.text }
  end, _G.zq_emitted))
end)
