local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.runtimepath:prepend(root)
vim.cmd("filetype plugin on")
local api = vim.api
local straps = require("straps")
local state = require("straps.state")
local loop = require("straps.loop")
local evidence = require("straps.evidence")
local registry = require("straps.registry")
straps.setup({ session_dir = vim.fn.tempname(), blank_nudge_limit = 0 })

local claim = "The empty-input test passes after the reuse test."
local quote = "ok 2 - empty input"
local body = "ok 1 - reuse\n  " .. quote
local prose = "A recap. " .. claim .. " No other claim."
local prefix = "[[straps-evidence]] "
local function declaration(c, q)
  return prefix .. vim.json.encode({ claim = c or claim, quote = q or quote })
end

registry.define({ name = "fn.provider", kind = "fn", source = [[return function(req, ctx)
  return _G.evidence_test_provider(req, ctx)
end]] })

local function session(response, opts)
  opts = opts or {}
  local bufnr = state.new_session()
  api.nvim_set_current_buf(bufnr)
  if not opts.no_source then
    state.append(bufnr, "tool_use", { id = "call_one", name = "bash" }, "{}")
    state.append(bufnr, "tool_result", { id = "call_one", name = "bash" }, opts.body or body)
  end
  if opts.other then
    state.append(bufnr, "tool_use", { id = "call_two", name = "bash" }, "{}")
    state.append(bufnr, "tool_result", { id = "call_two", name = "bash" }, opts.other)
  end
  state.append(bufnr, "user", nil, "What passed?")
  local invoked
  _G.evidence_test_provider = function(req, ctx)
    invoked = req
    for i = 1, #response do ctx.emit({ type = "text_delta", text = response:sub(i, i) }) end
    return { complete = not opts.incomplete, stop_reason = "end_turn", content = { { type = "text", text = response } } }
  end
  loop.start(bufnr)
  assert.is_true(vim.wait(5000, function() return not loop.running(bufnr) end))
  assert.is_table(invoked)
  assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
  local blocks = state.list_blocks(bufnr)
  local assistant, result
  for _, block in ipairs(blocks) do
    if block.kind == "assistant" then assistant = block end
    if block.kind == "tool_result" and not result then result = block end
  end
  local row = assistant.first_lnum
  local col = #"A recap. "
  api.nvim_win_set_cursor(0, { row, col })
  return bufnr, row, col, result, invoked
end

after_each(function()
  vim.cmd("silent! only!")
  for _, bufnr in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_valid(bufnr) and vim.b[bufnr].straps_session then api.nvim_buf_delete(bufnr, { force = true }) end
  end
end)

local render_ns = api.nvim_create_namespace("straps_render")
local function concealed_rows(bufnr)
  local rows = {}
  for _, mark in ipairs(api.nvim_buf_get_extmarks(bufnr, render_ns, 0, -1, { details = true })) do
    if mark[4].conceal_lines and evidence.is_declaration(api.nvim_buf_get_lines(bufnr, mark[2], mark[2] + 1,
      false)[1]) then rows[#rows + 1] = mark[2] end
  end
  return rows
end

it("shows the lines around a deleted declaration, and hides the declaration again after an undo", function()
  local bufnr, row = session(prose .. "\n" .. declaration())
  local win = vim.fn.win_findbuf(bufnr)[1]
  local ui = require("straps.ui")
  ui.apply_render(bufnr)
  local function settle() vim.wait(150, function() return false end, 5) end
  local function shown(lnum) return api.nvim_win_text_height(win, { start_row = lnum, end_row = lnum }).all > 0 end
  settle()
  vim.bo[bufnr].undolevels = 1000
  api.nvim_buf_set_lines(bufnr, row + 1, row + 1, false, { "after the declaration" })
  settle()
  assert.is_true(shown(row - 1))
  assert.is_false(shown(row))
  assert.is_true(shown(row + 1))
  api.nvim_buf_call(bufnr, function() vim.cmd("let &l:undolevels = &l:undolevels") end)
  api.nvim_buf_set_lines(bufnr, row, row + 1, false, {})
  assert.are.equal("after the declaration", api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1])
  assert.is_true(shown(row))
  settle()
  assert.is_true(shown(row))
  api.nvim_buf_call(bufnr, function() vim.cmd("silent undo") end)
  assert.are.equal(declaration(), api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1])
  settle()
  assert.is_false(shown(row))
  assert.is_true(shown(row + 1))
end)

it("keeps the declaration in the transcript, conceals it, jumps to the exact folded output, and returns with Ctrl-O", function()
  local bufnr, row, col, result, req = session(prose .. "\n" .. declaration())
  assert.is_truthy(req.system:find(prefix, 1, true))
  local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
  assert.are.equal(prose, lines[row])
  assert.are.equal(declaration(), lines[row + 1])
  require("straps.ui")._render(bufnr)
  assert.are.same({ row }, concealed_rows(bufnr))
  assert.are.equal("↳ gE evidence", evidence.winbar_hint())
  local win = api.nvim_get_current_win()
  vim.wo.foldmethod = "manual"
  vim.cmd("normal! zE")
  vim.cmd(("%d,%dfold"):format(result.marker_lnum, result.first_lnum + 1))
  assert.are.equal(result.marker_lnum, vim.fn.foldclosed(result.first_lnum + 1))
  vim.cmd("normal gE")
  assert.are.same({ result.first_lnum + 1, 2 }, api.nvim_win_get_cursor(win))
  assert.are.equal(-1, vim.fn.foldclosed(result.first_lnum + 1))
  assert.are.equal("", evidence.winbar_hint())
  vim.cmd("normal! \15")
  assert.are.same({ row, col }, api.nvim_win_get_cursor(win))
end)

it("renders the hint only for the winbar whose cursor is on the claim", function()
  local _, row, col = session(prose .. "\n" .. declaration())
  local ui = require("straps.ui")
  local claimed = api.nvim_get_current_win()
  vim.cmd("split")
  local other = api.nvim_get_current_win()
  api.nvim_win_set_cursor(other, { row, col + #claim + 1 })
  local function render(win)
    local previous = vim.g.statusline_winid
    vim.g.statusline_winid = win
    local rendered = ui.winbar()
    vim.g.statusline_winid = previous
    return rendered
  end
  assert.is_nil(render(other):find("↳ gE evidence", 1, true))
  assert.is_truthy(render(claimed):find("↳ gE evidence", 1, true))
end)

for _, case in ipairs({
  { "without a declaration", prose },
  { "malformed declarations", prose .. "\n" .. prefix .. "{broken" },
  { "claims absent from the answer", prose .. "\n" .. declaration("Made up.") },
  { "quotes absent from results", prose .. "\n" .. declaration(nil, "not in output") },
  { "duplicate quotes in the same result", prose .. "\n" .. declaration(), { body = body .. "\n" .. quote } },
  { "duplicate quotes in another result", prose .. "\n" .. declaration(), { other = quote } },
  { "duplicate claims in the answer", prose .. "\n" .. claim .. "\n" .. declaration() },
  { "duplicate declarations", prose .. "\n" .. declaration() .. "\n" .. declaration() },
  { "incomplete responses", prose .. "\n" .. declaration(), { incomplete = true } },
  { "legacy compaction stubs", prose .. "\n" .. declaration(), { body = "[compacted: was 100 bytes] " .. quote, other = "unrelated" } },
}) do
  it("does not offer a jump for " .. case[1], function()
    local bufnr = session(case[2], case[3])
    assert.are.equal("", evidence.winbar_hint())
    assert.is_false(evidence.jump())
    assert.is_truthy(table.concat(api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n"):find(case[2], 1, true))
  end)
end

it("tracks insertions above the source and invalidates on source replacement without relocating", function()
  local bufnr, row, col, result = session(prose .. "\n" .. declaration())
  api.nvim_buf_set_lines(bufnr, 0, 0, false, { "" })
  api.nvim_win_set_cursor(0, { row + 1, col })
  assert.are.equal("↳ gE evidence", evidence.winbar_hint())
  assert.is_true(evidence.jump())
  assert.are.same({ result.first_lnum + 2, 2 }, api.nvim_win_get_cursor(0))
  api.nvim_buf_set_lines(bufnr, result.first_lnum, result.first_lnum + 1, false, { "not the original" })
  api.nvim_win_set_cursor(0, { row + 1, col })
  assert.are.equal("", evidence.winbar_hint())
  assert.is_false(evidence.jump())
end)

it("invalidates after the claim line is edited", function()
  local bufnr, row, col = session(prose .. "\n" .. declaration())
  api.nvim_buf_set_text(bufnr, row - 1, #prose, row - 1, #prose, { " changed" })
  api.nvim_win_set_cursor(0, { row, col })
  assert.are.equal("", evidence.winbar_hint())
end)

it("recognizes declaration lines and blocks made only of them", function()
  assert.is_true(evidence.is_declaration(prefix .. "{}"))
  assert.is_false(evidence.is_declaration("[[straps-evidence]]{}"))
  assert.is_false(evidence.is_declaration(" " .. prefix .. "{}"))
  assert.is_true(evidence.declaration_only({ "", prefix .. "{}", " " }))
  assert.is_false(evidence.declaration_only({ "", " " }))
  assert.is_false(evidence.declaration_only({ prefix .. "{}", "prose" }))
end)

it("binds a ninth declaration only when an earlier one is over 4096 bytes", function()
  local malformed = string.rep(prefix .. "{broken\n", 7)
  local _, row, col = session(prose .. "\n" .. malformed .. prefix .. "{broken\n" .. declaration())
  api.nvim_win_set_cursor(0, { row, col })
  assert.are.equal("", evidence.winbar_hint())
  _, row, col = session(prose .. "\n" .. malformed .. prefix .. string.rep("a", 4097) .. "\n" .. declaration())
  api.nvim_win_set_cursor(0, { row, col })
  assert.are.equal("↳ gE evidence", evidence.winbar_hint())
end)

it("binds a claim that follows a declaration line at its own row and column", function()
  local bufnr, row = session("Intro.\n" .. declaration() .. "\n" .. prose)
  assert.are.equal(prose, api.nvim_buf_get_lines(bufnr, row + 1, row + 2, false)[1])
  api.nvim_win_set_cursor(0, { row + 2, #"A recap. " })
  assert.are.equal("↳ gE evidence", evidence.winbar_hint())
  api.nvim_win_set_cursor(0, { row + 2, #"A recap. " - 1 })
  assert.are.equal("", evidence.winbar_hint())
end)

it("conceals declaration-prefixed lines only inside assistant blocks", function()
  local bufnr = state.new_session()
  api.nvim_set_current_buf(bufnr)
  state.append(bufnr, "user", nil, "Zq-ask\n" .. declaration())
  state.append(bufnr, "assistant", nil, "Zq-reply\n" .. declaration())
  require("straps.ui")._render(bufnr)
  local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local assistant_row
  for i, line in ipairs(lines) do if line == "Zq-reply" then assistant_row = i end end
  assert.are.same({ assistant_row }, concealed_rows(bufnr))
end)

it("conceals only exact-case declaration lines when ignorecase is set", function()
  local ignorecase = vim.o.ignorecase
  vim.o.ignorecase = true
  finally(function() vim.o.ignorecase = ignorecase end)
  local bufnr = state.new_session()
  api.nvim_set_current_buf(bufnr)
  state.append(bufnr, "user", nil, "go")
  state.append(bufnr, "assistant", nil, "Zq-reply\n[[STRAPS-EVIDENCE]] {}\n" .. declaration())
  require("straps.ui")._render(bufnr)
  local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local row, upper
  for i, line in ipairs(lines) do
    if line == declaration() then row = i - 1 end
    if line == "[[STRAPS-EVIDENCE]] {}" then upper = i - 1 end
  end
  assert.are.same({ row }, concealed_rows(bufnr))
  assert.are.same({}, vim.tbl_filter(function(mark) return mark[4].conceal_lines end,
    api.nvim_buf_get_extmarks(bufnr, render_ns, { upper, 0 }, { upper, -1 }, { details = true })))
end)

it("sets no conceal when rendering is off", function()
  local bufnr = session(prose .. "\n" .. declaration())
  local render = straps.config.render
  straps.config.render = false
  finally(function() straps.config.render = render end)
  require("straps.ui")._render(bufnr)
  assert.are.same({}, concealed_rows(bufnr))
end)

it("returns a child answer without declaration lines", function()
  local bufnr = state.new_session()
  state.append(bufnr, "user", nil, "Go.")
  api.nvim_buf_set_extmark(bufnr, api.nvim_create_namespace("straps.child_answer"), 0, 0, { id = 1, right_gravity = false })
  state.append(bufnr, "assistant", nil, prose .. "\n" .. declaration())
  assert.are.equal(prose, require("straps.call_report").answer(bufnr))
end)

for _, phase in ipairs({ "final_answer", "none" }) do
  it(("answers a child with prose when a block of phase %s holds only declarations"):format(phase), function()
    local bufnr = state.new_session()
    state.append(bufnr, "user", nil, "Go.")
    api.nvim_buf_set_extmark(bufnr, api.nvim_create_namespace("straps.child_answer"), 0, 0, { id = 1, right_gravity = false })
    state.append(bufnr, "assistant", phase ~= "none" and { phase = phase } or nil, "Zq-prose")
    state.append(bufnr, "assistant", phase ~= "none" and { phase = phase } or nil, declaration() .. "\n\n\n" .. declaration())
    assert.are.equal("Zq-prose", require("straps.call_report").answer(bufnr))
  end)
end

it("answers a child from the last prose message when the final message after a tool call holds only declarations", function()
  local bufnr = state.new_session()
  state.append(bufnr, "user", nil, "Go.")
  api.nvim_buf_set_extmark(bufnr, api.nvim_create_namespace("straps.child_answer"), 0, 0, { id = 1, right_gravity = false })
  state.append(bufnr, "assistant", nil, "Zq-before-tool")
  state.append(bufnr, "tool_use", { id = "call_x", name = "bash" }, "{}")
  state.append(bufnr, "tool_result", { id = "call_x", name = "bash" }, "out")
  state.append(bufnr, "assistant", nil, declaration())
  assert.are.equal("Zq-before-tool", require("straps.call_report").answer(bufnr))
end)

it("answers a child with nothing when a user message follows its last prose", function()
  local bufnr = state.new_session()
  state.append(bufnr, "user", nil, "Go.")
  api.nvim_buf_set_extmark(bufnr, api.nvim_create_namespace("straps.child_answer"), 0, 0, { id = 1, right_gravity = false })
  state.append(bufnr, "assistant", nil, "Zq-old")
  state.append(bufnr, "user", nil, "Zq-steer")
  state.append(bufnr, "assistant", nil, declaration())
  assert.are.equal("", require("straps.call_report").answer(bufnr))
end)

it("answers a child without the blank lines around its declarations", function()
  local bufnr = state.new_session()
  state.append(bufnr, "user", nil, "Go.")
  api.nvim_buf_set_extmark(bufnr, api.nvim_create_namespace("straps.child_answer"), 0, 0, { id = 1, right_gravity = false })
  state.append(bufnr, "assistant", nil, declaration() .. "\n\n  Zq-prose\n\n" .. declaration() .. "\n\nZq-more\n\n" .. declaration())
  assert.are.equal("  Zq-prose\n\nZq-more", require("straps.call_report").answer(bufnr))
end)

it("answers a child with the blank lines it wrote between paragraphs", function()
  local bufnr = state.new_session()
  state.append(bufnr, "user", nil, "Go.")
  api.nvim_buf_set_extmark(bufnr, api.nvim_create_namespace("straps.child_answer"), 0, 0, { id = 1, right_gravity = false })
  state.append(bufnr, "assistant", nil,
    "def a():\n    pass\n\n\ndef b():\n    pass\n\n\n" .. declaration() .. "\nZq-end\n" .. declaration() .. "\n\nZq-last")
  assert.are.equal("def a():\n    pass\n\n\ndef b():\n    pass\n\n\nZq-end\n\nZq-last", require("straps.call_report").answer(bufnr))
end)

for _, case in ipairs({
  { "a declaration and a newline", "Zq-prose\n%s\n", "Zq-prose" },
  { "a declaration then blank lines the model wrote", "Zq-a\n%s\nZq-b\n\n\nZq-c", "Zq-a\nZq-b\n\n\nZq-c" },
  { "a blank line and a declaration", "\n%s\nZq-prose", "Zq-prose" },
  { "blank lines the model wrote", "\n\nZq-prose\n\n\nZq-more\n\n", "Zq-prose\n\n\nZq-more" },
  { "a declaration between blank lines", "Zq-prose\n\n%s\n\n\n\nZq-more", "Zq-prose\n\n\n\nZq-more" },
}) do
  it("answers a child whose text holds " .. case[1], function()
    local bufnr = state.new_session()
    state.append(bufnr, "user", nil, "Go.")
    api.nvim_buf_set_extmark(bufnr, api.nvim_create_namespace("straps.child_answer"), 0, 0, { id = 1, right_gravity = false })
    state.append(bufnr, "assistant", {}, case[2]:format(declaration()))
    state.append(bufnr, "user", nil, "[straps] Zq-note")
    assert.are.equal(case[3], require("straps.call_report").answer(bufnr))
  end)
end

it("answers a child with its final prose when a harness note follows it", function()
  local bufnr = state.new_session()
  state.append(bufnr, "user", nil, "Go.")
  api.nvim_buf_set_extmark(bufnr, api.nvim_create_namespace("straps.child_answer"), 0, 0, { id = 1, right_gravity = false })
  state.append(bufnr, "assistant", nil, "Zq-final-prose")
  state.append(bufnr, "user", nil, "[straps] Zq-note")
  assert.are.equal("Zq-final-prose", require("straps.call_report").answer(bufnr))
end)

it("answers a child with nothing when its final message holds only commentary", function()
  local bufnr = state.new_session()
  state.append(bufnr, "user", nil, "Go.")
  api.nvim_buf_set_extmark(bufnr, api.nvim_create_namespace("straps.child_answer"), 0, 0, { id = 1, right_gravity = false })
  state.append(bufnr, "assistant", { phase = "final_answer" }, "Zq-old-answer")
  state.append(bufnr, "tool_use", { id = "call_y", name = "bash" }, "{}")
  state.append(bufnr, "tool_result", { id = "call_y", name = "bash" }, "out")
  state.append(bufnr, "assistant", { phase = "commentary" }, "Zq-working")
  assert.are.equal("", require("straps.call_report").answer(bufnr))
end)

it("answers a child with its final answer and the no-phase text after it, without the no-phase text before it", function()
  local bufnr = state.new_session()
  state.append(bufnr, "user", nil, "Go.")
  api.nvim_buf_set_extmark(bufnr, api.nvim_create_namespace("straps.child_answer"), 0, 0, { id = 1, right_gravity = false })
  state.append(bufnr, "assistant", {}, "Zq-before")
  state.append(bufnr, "assistant", { phase = "final_answer" }, "Zq-final")
  state.append(bufnr, "assistant", { phase = "commentary" }, "Zq-comment")
  state.append(bufnr, "assistant", nil, "Zq-note")
  assert.are.equal("Zq-final\nZq-note", require("straps.call_report").answer(bufnr))
end)

it("skips declaration lines when moving to the end of a turn", function()
  local bufnr = session(prose .. "\n" .. declaration())
  local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local prose_row
  for i, line in ipairs(lines) do if line == prose then prose_row = i end end
  api.nvim_win_set_cursor(0, { 1, 0 })
  for _ = 1, 10 do
    require("straps.ui").goto_turn_end(1, 1)
    if api.nvim_win_get_cursor(0)[1] >= prose_row then break end
  end
  assert.are.equal(prose_row, api.nvim_win_get_cursor(0)[1])
end)

it("moves to the marker of a turn that holds only declarations", function()
  local bufnr = state.new_session()
  api.nvim_set_current_buf(bufnr)
  state.append(bufnr, "user", nil, "go")
  state.append(bufnr, "assistant", nil, declaration())
  state.append(bufnr, "user", nil, "next")
  local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local marker_row
  for i, line in ipairs(lines) do if line:find("%[straps:assistant") then marker_row = i end end
  api.nvim_win_set_cursor(0, { 1, 0 })
  for _ = 1, 10 do
    require("straps.ui").goto_turn_end(1, 1)
    if api.nvim_win_get_cursor(0)[1] >= marker_row then break end
  end
  assert.are.equal(marker_row, api.nvim_win_get_cursor(0)[1])
end)

it("outlines an assistant marker line whose declaration follows two spaces as prose", function()
  local bufnr = state.new_session()
  api.nvim_set_current_buf(bufnr)
  state.append(bufnr, "user", nil, "go")
  state.append(bufnr, "assistant", nil, "")
  local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
  for i = #lines, 1, -1 do
    if lines[i] == "%%[straps:assistant]%%" then
      api.nvim_buf_set_lines(bufnr, i - 1, i, false, { "%%[straps:assistant]%%  " .. prefix .. "Zq-spaced" })
      break
    end
  end
  require("straps.ui").outline(bufnr)
  local text = {}
  for _, item in ipairs(vim.fn.getloclist(0)) do text[#text + 1] = item.text end
  if #text == 0 then for _, item in ipairs(vim.fn.getqflist()) do text[#text + 1] = item.text end end
  text = table.concat(text, "\n")
  assert.is_truthy(text:find("Zq-spaced", 1, true), text)
end)

it("outlines a user turn by a declaration typed on its marker line", function()
  local bufnr = state.new_session()
  api.nvim_set_current_buf(bufnr)
  state.append(bufnr, "user", nil, "")
  local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
  for i = #lines, 1, -1 do
    if lines[i] == "%%[straps:user]%%" then
      api.nvim_buf_set_lines(bufnr, i - 1, i, false, { "%%[straps:user]%% " .. prefix .. "Zq-user-inline" })
      break
    end
  end
  require("straps.ui").outline(bufnr)
  local text = {}
  for _, item in ipairs(vim.fn.getloclist(0)) do text[#text + 1] = item.text end
  if #text == 0 then for _, item in ipairs(vim.fn.getqflist()) do text[#text + 1] = item.text end end
  text = table.concat(text, "\n")
  assert.is_truthy(text:find("Zq-user-inline", 1, true), text)
end)

local function after_question(bufnr)
  local all = table.concat(api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
  local at = assert(all:find("What passed?", 1, true))
  return all:sub(at + #"What passed?")
end

it("keeps a declaration from a response to a request with no tool results", function()
  local bufnr = session("Zq-prose-a.\n" .. declaration(), { no_source = true })
  local tail = after_question(bufnr)
  assert.is_truthy(tail:find("Zq-prose-a.\n" .. declaration(), 1, true))
end)

it("keeps the streamed text of a failed stream as it arrived", function()
  local bufnr = state.new_session()
  api.nvim_set_current_buf(bufnr)
  state.append(bufnr, "user", nil, "What passed?")
  _G.evidence_test_provider = function(_, ctx)
    ctx.emit({ type = "text_delta", text = "Zq-prose-c.\n[[" })
    error("transport failed", 0)
  end
  loop.start(bufnr)
  assert.is_true(vim.wait(5000, function() return not loop.running(bufnr) end))
  assert.are.equal("error", vim.b[bufnr].straps_run_reason)
  local tail = after_question(bufnr)
  assert.is_truthy(tail:find("Zq-prose-c.\n[[", 1, true), tail)
end)

it("leaves an empty model note out of the system text", function()
  local note = registry.get("fn.model_note")
  registry.define({ name = "fn.model_note", kind = "fn", source = [[return function() return "" end]] })
  finally(function() registry.define({ name = "fn.model_note", kind = "fn", doc = note.doc, source = note.source }) end)
  local bufnr = state.new_session()
  api.nvim_set_current_buf(bufnr)
  state.append(bufnr, "user", nil, "What passed?")
  local system
  _G.evidence_test_provider = function(req)
    system = req.system
    return { complete = true, stop_reason = "end_turn", content = { { type = "text", text = "Zq-done" } } }
  end
  loop.start(bufnr)
  assert.is_true(vim.wait(5000, function() return not loop.running(bufnr) end))
  assert.is_truthy(vim.endswith(system, evidence.prompt))
  assert.is_nil(system:find("\n\n\n\n", 1, true))
end)

it("orders the system text as transcript system, model note, evidence prompt", function()
  assert.are.equal("Zq-base\n\nZq-note\n\n" .. evidence.prompt, evidence.system("Zq-base", "Zq-note"))
end)

it("leaves a model note that is not a string out of the system text", function()
  assert.are.equal("Zq-base\n\n" .. evidence.prompt, evidence.system("Zq-base", { "Zq-table" }))
end)

it("renders a session whose transcript is empty", function()
  local bufnr = state.new_session()
  state.open_draft(bufnr)
  api.nvim_buf_set_lines(bufnr, 0, state.draft_row(bufnr), false, {})
  assert.are.equal(0, state.transcript_end(bufnr))
  require("straps.ui")._render(bufnr)
end)

it("leaves a raising model note out of the system text", function()
  local note = registry.get("fn.model_note")
  registry.define({ name = "fn.model_note", kind = "fn", source = [[return function() error("Zq-note-failure") end]] })
  finally(function() if note then registry.define({ name = "fn.model_note", kind = "fn", doc = note.doc, source = note.source }) end end)
  local bufnr = state.new_session()
  api.nvim_set_current_buf(bufnr)
  state.append(bufnr, "user", nil, "What passed?")
  local systems = {}
  _G.evidence_test_provider = function(req)
    systems[#systems + 1] = req.system
    return { complete = true, stop_reason = "end_turn", content = { { type = "text", text = "Zq-done" } } }
  end
  loop.start(bufnr)
  assert.is_true(vim.wait(5000, function() return not loop.running(bufnr) end))
  assert.are.equal(evidence.system(state.parse(bufnr).system, nil), systems[1])
end)

it("sends the evidence prompt on every request of a run", function()
  registry.define({ name = "tool.noop", kind = "tool", capability = "agent_tool", doc = "noop",
    source = [[return function() return 'ok' end]] })
  local confirm = registry.get("hook.confirm")
  registry.define({ name = "hook.confirm", kind = "hook", source = [[return function() return true end]] })
  finally(function()
    registry.remove("tool.noop")
    if confirm then registry.define({ name = "hook.confirm", kind = "hook", doc = confirm.doc,
      source = confirm.source }) else registry.remove("hook.confirm") end
  end)
  local bufnr = state.new_session()
  api.nvim_set_current_buf(bufnr)
  state.append(bufnr, "user", nil, "What passed?")
  local systems = {}
  _G.evidence_test_provider = function(req)
    systems[#systems + 1] = req.system
    if #systems == 1 then
      return { complete = true, stop_reason = "tool_use", content = { { type = "tool_use", id = "n1", name = "noop",
        input = vim.empty_dict() } } }
    end
    return { complete = true, stop_reason = "end_turn", content = { { type = "text", text = "Zq-done" } } }
  end
  loop.start(bufnr)
  assert.is_true(vim.wait(5000, function() return not loop.running(bufnr) end))
  assert.are.equal("ok", vim.b[bufnr].straps_run_reason)
  assert.are.equal(2, #systems)
  assert.is_truthy(systems[1]:find(evidence.prompt, 1, true))
  assert.are.equal(systems[1], systems[2])
end)

it("anchors a question after the last assistant prose, past a declaration-only block", function()
  local bufnr = state.new_session()
  api.nvim_set_current_buf(bufnr)
  state.append(bufnr, "user", nil, "go")
  state.append(bufnr, "assistant", nil, "Zq-earlier")
  state.append(bufnr, "assistant", nil, "Zq-prose\n" .. declaration())
  state.append(bufnr, "assistant", nil, declaration())
  local ctx = { bufnr = bufnr, cancelled = function() return false end }
  ctx.await = function(start) start(function() end) return coroutine.yield() end
  local ns = api.nvim_create_namespace("straps_ask_user")
  finally(function() if api.nvim_buf_is_valid(bufnr) then api.nvim_buf_clear_namespace(bufnr, ns, 0, -1) end end)
  assert.is_true(coroutine.resume(coroutine.create(function()
    return require("straps.questions").ask({ question = "Q?", options = { "a", "b" } }, ctx)
  end)))
  local marks = api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })
  assert.are.equal(1, #marks)
  assert.are.equal("Zq-prose", api.nvim_buf_get_lines(bufnr, marks[1][2], marks[1][2] + 1, false)[1])
end)

it("outlines a turn by its first prose line", function()
  local bufnr = state.new_session()
  api.nvim_set_current_buf(bufnr)
  state.append(bufnr, "user", nil, "go")
  state.append(bufnr, "assistant", nil, declaration() .. "\nZq-head")
  require("straps.ui").outline(bufnr)
  local text = {}
  for _, item in ipairs(vim.fn.getloclist(0)) do text[#text + 1] = item.text end
  if #text == 0 then for _, item in ipairs(vim.fn.getqflist()) do text[#text + 1] = item.text end end
  text = table.concat(text, "\n")
  assert.is_truthy(text:find("Zq-head", 1, true), text)
  assert.is_nil(text:find("straps-evidence", 1, true), text)
end)

it("binds at most eight declarations across the text blocks of one response", function()
  local bufnr = state.new_session()
  api.nvim_set_current_buf(bufnr)
  state.append(bufnr, "tool_use", { id = "call_one", name = "bash" }, "{}")
  state.append(bufnr, "tool_result", { id = "call_one", name = "bash" }, "alpha-source\nbeta-source")
  state.append(bufnr, "user", nil, "What passed?")
  local filler = string.rep(prefix .. "{broken\n", 6)
  _G.evidence_test_provider = function()
    return { complete = true, stop_reason = "end_turn", content = {
      { type = "text", text = "Zq-alpha claim.\n" .. filler .. declaration("Zq-alpha claim.", "alpha-source") },
      { type = "text", text = "Zq-middle prose." },
      { type = "text", text = "Zq-broken prose.\n" .. prefix .. "{broken" },
      { type = "text", text = "Zq-beta claim.\n" .. prefix .. "{broken\n" .. declaration("Zq-beta claim.", "beta-source") },
    } }
  end
  loop.start(bufnr)
  assert.is_true(vim.wait(5000, function() return not loop.running(bufnr) end))
  local row = vim.fn.search("^Zq-alpha claim\\.$", "w")
  api.nvim_win_set_cursor(0, { row, 1 })
  assert.are.equal("↳ gE evidence", evidence.winbar_hint())
  row = vim.fn.search("^Zq-beta claim\\.$", "w")
  api.nvim_win_set_cursor(0, { row, 1 })
  assert.are.equal("", evidence.winbar_hint())
end)

it("binds each text block's declarations against that block", function()
  local bufnr = state.new_session()
  api.nvim_set_current_buf(bufnr)
  state.append(bufnr, "tool_use", { id = "call_one", name = "bash" }, "{}")
  state.append(bufnr, "tool_result", { id = "call_one", name = "bash" }, "alpha-source\nbeta-source")
  state.append(bufnr, "user", nil, "What passed?")
  _G.evidence_test_provider = function()
    return { complete = true, stop_reason = "end_turn", content = {
      { type = "text", text = "Zq-alpha claim.\n" .. declaration("Zq-alpha claim.", "alpha-source") },
      { type = "text", text = "Zq-beta claim.\n" .. declaration("Zq-beta claim.", "beta-source") },
    } }
  end
  loop.start(bufnr)
  assert.is_true(vim.wait(5000, function() return not loop.running(bufnr) end))
  for _, claim_text in ipairs({ "Zq-alpha claim.", "Zq-beta claim." }) do
    local row = vim.fn.search("^" .. claim_text .. "$", "w")
    assert.is_true(row > 0, claim_text)
    api.nvim_win_set_cursor(0, { row, 1 })
    assert.are.equal("↳ gE evidence", evidence.winbar_hint(), claim_text)
  end
end)

for _, case in ipairs({ { "streamed", true }, { "appended from content", false }, { "streamed before a line is inserted above the turn",
  true, true } }) do
  it("binds the declarations of a streamed commentary item and of a final answer that is " .. case[1], function()
    local bufnr = state.new_session()
    api.nvim_set_current_buf(bufnr)
    state.append(bufnr, "tool_use", { id = "call_one", name = "bash" }, "{}")
    state.append(bufnr, "tool_result", { id = "call_one", name = "bash" }, "alpha-source\nbeta-source")
    state.append(bufnr, "user", nil, "What passed?")
    local first = "Zq-alpha claim.\n" .. declaration("Zq-alpha claim.", "alpha-source")
    local second = "Zq-beta claim.\n" .. declaration("Zq-beta claim.", "beta-source")
    local streamed
    _G.evidence_test_provider = function(_, ctx)
      ctx.emit({ type = "text_delta", output_index = 0, text = first, phase = "commentary" })
      if case[2] then ctx.emit({ type = "text_delta", output_index = 1, text = second, phase = "final_answer" }) end
      local deadline = vim.uv.hrtime() + 2e9
      repeat
        ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
        streamed = table.concat(state.transcript_lines(bufnr), "\n")
      until streamed:find(case[2] and second or first, 1, true) or vim.uv.hrtime() >= deadline
      if case[3] then api.nvim_buf_set_lines(bufnr, 1, 1, false, { "Zq-inserted" }) end
      return { complete = true, stop_reason = "end_turn", content = {
        { type = "text", phase = "commentary", text = first }, { type = "text", phase = "final_answer", text = second } } }
    end
    loop.start(bufnr)
    assert.is_true(vim.wait(5000, function() return not loop.running(bufnr) end))
    assert.is_truthy(streamed:find("%%[straps:assistant_commentary]%%\n" .. first, 1, true), streamed)
    assert.are.equal(case[2], streamed:find("Zq-beta claim.", 1, true) ~= nil)
    local _, markers = table.concat(state.transcript_lines(bufnr), "\n"):gsub("%%%%%[straps:assistant_", "")
    assert.are.equal(2, markers)
    for _, claim_text in ipairs({ "Zq-alpha claim.", "Zq-beta claim." }) do
      local row = vim.fn.search("^" .. claim_text .. "$", "w")
      assert.is_true(row > 0, claim_text)
      api.nvim_win_set_cursor(0, { row, 1 })
      assert.are.equal("↳ gE evidence", evidence.winbar_hint(), claim_text)
    end
  end)
end

it("outlines an assistant turn past a declaration typed on its marker line", function()
  local bufnr = state.new_session()
  api.nvim_set_current_buf(bufnr)
  state.append(bufnr, "user", nil, "go")
  state.append(bufnr, "assistant", nil, "Zq-body-head")
  local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
  for i = #lines, 1, -1 do
    if lines[i] == "%%[straps:assistant]%%" then
      api.nvim_buf_set_lines(bufnr, i - 1, i, false, { "%%[straps:assistant]%% " .. declaration() })
      break
    end
  end
  require("straps.ui").outline(bufnr)
  local text = {}
  for _, item in ipairs(vim.fn.getloclist(0)) do text[#text + 1] = item.text end
  if #text == 0 then for _, item in ipairs(vim.fn.getqflist()) do text[#text + 1] = item.text end end
  text = table.concat(text, "\n")
  assert.is_truthy(text:find("Zq-body-head", 1, true), text)
  assert.is_nil(text:find("straps-evidence", 1, true), text)
end)

it("outlines a user turn by a first line that starts with the declaration prefix", function()
  local bufnr = state.new_session()
  api.nvim_set_current_buf(bufnr)
  state.append(bufnr, "user", nil, declaration() .. "\nZq-second")
  require("straps.ui").outline(bufnr)
  local text = {}
  for _, item in ipairs(vim.fn.getloclist(0)) do text[#text + 1] = item.text end
  text = table.concat(text, "\n")
  assert.is_truthy(text:find("straps-evidence", 1, true), text)
  assert.is_nil(text:find("Zq-second", 1, true), text)
end)

it("keeps a user line that starts with the declaration prefix as the turn end", function()
  local bufnr = state.new_session()
  api.nvim_set_current_buf(bufnr)
  state.append(bufnr, "user", nil, "Zq-ask\n" .. declaration())
  local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local target
  for i, line in ipairs(lines) do if line == declaration() then target = i end end
  api.nvim_win_set_cursor(0, { 1, 0 })
  for _ = 1, 10 do
    require("straps.ui").goto_turn_end(1, 1)
    if api.nvim_win_get_cursor(0)[1] >= target then break end
  end
  assert.are.equal(target, api.nvim_win_get_cursor(0)[1])
end)

it("moves the progress line as soon as a render conceals or shows a declaration line", function()
  local render = straps.config.render
  straps.config.render = true
  local ui = require("straps.ui")
  local bufnr = state.new_session()
  finally(function()
    ui.progress(bufnr, { type = "done" })
    straps.config.render = render
    api.nvim_buf_delete(bufnr, { force = true })
  end)
  api.nvim_set_current_buf(bufnr)
  state.append(bufnr, "user", nil, "go")
  state.append(bufnr, "assistant", nil, "Zq-prose\n[[straps-ev")
  ui._render(bufnr)
  ui.progress(bufnr, { type = "thinking", turn = 1, max = 8 })
  local progress_ns = api.nvim_create_namespace("straps_progress")
  local function row_text()
    local mark = api.nvim_buf_get_extmarks(bufnr, progress_ns, 0, -1, {})[1]
    return mark and api.nvim_buf_get_lines(bufnr, mark[2], mark[2] + 1, false)[1]
  end
  assert.are.equal("[[straps-ev", row_text())
  state.append_text(bufnr, "idence]] {}", true)
  ui._render(bufnr)
  assert.are.equal("Zq-prose", row_text())
  straps.config.render = false
  ui._render(bufnr)
  assert.are.equal("[[straps-evidence]] {}", row_text())
  straps.config.render = true
  ui._render(bufnr)
  assert.are.equal("Zq-prose", row_text())
  ui.detach_render(bufnr)
  assert.are.equal("[[straps-evidence]] {}", row_text())
end)
