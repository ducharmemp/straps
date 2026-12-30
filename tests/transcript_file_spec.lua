local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local straps = require("straps").setup({ session_dir = vim.fn.tempname(), render = false, stop_backstop_ms = 1000 })
local state, loop, registry = require("straps.state"), require("straps.loop"), require("straps.registry")

local function define(name, kind, source)
  registry.define({ name = name, kind = kind, doc = "test", source = source, capability = kind == "tool" and "agent_tool" or nil })
end
define("hook.confirm", "hook", "return function() return true end")
define("fn.build_tools", "fn", "return function() return {} end")
define("tool.hold", "tool", [[return function(_, ctx)
  local result = ctx.await(function(resolve) _G.release = function() resolve("tool finished") end end)
  _G.filter_in_tool = vim.b[ctx.bufnr].straps_tool_filter
  return result
end]])
define("fn.provider", "fn", "return function(req, ctx) return _G.answer(req, ctx) end")

local function text_reply(text)
  return { stop_reason = "end_turn", content = { { type = "text", text = text } } }
end

local notices, notify
before_each(function()
  straps.config.session_dir = vim.fn.tempname()
  notices, notify, _G.release = {}, vim.notify, nil
  vim.notify = function(message) notices[#notices + 1] = message end
end)
after_each(function()
  vim.wait(10)
  vim.notify = notify
end)

local function noticed(fragment)
  vim.wait(10)
  local n = 0
  for _, message in ipairs(notices) do if message:find(fragment, 1, true) then n = n + 1 end end
  return n
end

local function read(path)
  local file = assert(io.open(path, "rb"))
  local text = file:read("*a")
  file:close()
  return text
end

local function write(path, text)
  local file = assert(io.open(path, "wb"))
  file:write(text)
  file:close()
end

local function session()
  local buf = state.new_session()
  return buf, vim.api.nvim_buf_get_name(buf)
end

local function type_text(buf, text)
  state.append_text(buf, text)
  state.persist(buf)
end

local function start(buf, text)
  state.append_text(buf, text)
  assert(loop.start(buf))
end

local function finish(buf)
  assert(vim.wait(5000, function() return not loop.running(buf) end, 5), "the run did not end")
end

local function assert_whole(path)
  local copy = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(copy, 0, -1, false, vim.split(read(path), "\n", { plain = true }))
  local blocks, open = state.list_blocks(copy), {}
  assert.equals("system", blocks[1].kind)
  local systems = 0
  for _, block in ipairs(blocks) do
    if block.kind == "system" then systems = systems + 1 end
    if block.kind == "tool_use" then open[block.attrs.id] = true end
    if block.kind == "tool_result" then
      assert.is_true(open[block.attrs.id], "a tool_result has no tool_use before it")
      open[block.attrs.id] = nil
    end
  end
  assert.equals(1, systems)
  assert.same({}, open)
end

local function tool_then_text(text)
  local calls = 0
  _G.answer = function()
    calls = calls + 1
    if calls == 1 then return { stop_reason = "tool_use", content = { { type = "tool_use", id = "t1", name = "hold", input = {} } } } end
    return text_reply(text)
  end
end

for _, command in ipairs({ "bdelete!", "bunload!" }) do
  it("keeps the transcript after :" .. command .. " during a tool call", function()
    tool_then_text("answer after unload")
    local buf, path = session()
    vim.b[buf].straps_effort, vim.b[buf].straps_task = "low", "kept task"
    start(buf, "question")
    assert(vim.wait(5000, function() return _G.release ~= nil end, 5))
    vim.cmd(command .. " " .. buf)
    assert.is_false(vim.api.nvim_buf_is_loaded(buf))
    _G.release()
    finish(buf)
    local text = read(path)
    assert.matches("question", text, 1, true)
    assert.matches("tool finished", text, 1, true)
    assert.matches("answer after unload", text, 1, true)
    assert_whole(path)
    assert.equals("low", vim.b[buf].straps_effort)
    assert.equals("kept task", vim.b[buf].straps_task)
    assert.is_true(vim.b[buf].straps_session)
    assert.equals("straps", vim.bo[buf].filetype)
    assert.equals("hide", vim.bo[buf].bufhidden)
    assert.is_nil(vim.b[buf].straps_save_error)
  end)
end

it("keeps text streamed before and after :bdelete!", function()
  _G.answer = function(_, ctx)
    ctx.emit({ type = "text_delta", text = "first half, " })
    ctx.await(function(resolve) _G.release = resolve end)
    ctx.emit({ type = "text_delta", text = "second half" })
    return text_reply("first half, second half")
  end
  local buf, path = session()
  start(buf, "question")
  assert(vim.wait(5000, function() return _G.release ~= nil end, 5))
  vim.wait(150)
  vim.cmd("bdelete! " .. buf)
  vim.wait(20)
  _G.release()
  finish(buf)
  local parts = {}
  for _, message in ipairs(state.parse(buf).messages) do
    if message.role == "assistant" then for _, part in ipairs(message.content) do parts[#parts + 1] = vim.trim(part.text) end end
  end
  assert.equals("first half, second half", table.concat(parts, " "))
  assert_whole(path)
end)

it("keeps unsaved streamed text when the user reopens the file with :edit", function()
  _G.answer = function(_, ctx)
    ctx.emit({ type = "text_delta", text = "streamed before" })
    ctx.await(function(resolve) _G.release = resolve end)
    return text_reply("streamed before")
  end
  local buf, path = session()
  start(buf, "question")
  assert(vim.wait(5000, function() return _G.release ~= nil end, 5))
  vim.wait(150)
  assert.is_true(vim.bo[buf].modified)
  vim.cmd("bdelete! " .. buf)
  vim.wait(20)
  vim.cmd.edit(vim.fn.fnameescape(path))
  assert.equals(buf, vim.api.nvim_get_current_buf())
  assert.matches("streamed before", table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"), 1, true)
  _G.release()
  finish(buf)
  assert.matches("streamed before", read(path), 1, true)
  assert_whole(path)
  vim.cmd.enew()
end)

it("keeps the transcript after :bdelete! between turns", function()
  tool_then_text("second turn")
  local buf, path = session()
  define("hook.on_turn_start", "hook", [[return function(ctx)
    _G.turns = _G.turns + 1
    if _G.turns == 2 then _G.unload(ctx.bufnr) end
  end]])
  local was_loaded
  _G.turns, _G.unload = 0, function(b)
    vim.cmd("bdelete! " .. b)
    was_loaded = vim.api.nvim_buf_is_loaded(b)
  end
  start(buf, "question")
  assert(vim.wait(5000, function() return _G.release ~= nil end, 5))
  _G.release()
  finish(buf)
  registry.remove("hook.on_turn_start")
  assert.equals(2, _G.turns)
  assert.is_false(was_loaded)
  assert.matches("second turn", read(path), 1, true)
  assert_whole(path)
end)

for order, unload in pairs({ before = function(buf) vim.cmd("bdelete! " .. buf); _G.release() end,
  after = function(buf) _G.release(); vim.cmd("bdelete! " .. buf) end }) do
  it("sends the tool filter and the whole transcript after a :bdelete! " .. order .. " the tool resolves", function()
    local seen
    local calls = 0
    _G.answer = function(req, ctx)
      calls = calls + 1
      if calls == 1 then return { stop_reason = "tool_use", content = { { type = "tool_use", id = "t1", name = "hold", input = {} } } } end
      seen = { system = req.system, messages = #req.messages, filter = vim.b[ctx.bufnr].straps_tool_filter }
      return text_reply("done")
    end
    local buf = session()
    vim.b[buf].straps_tool_filter = { "hold" }
    start(buf, "question")
    assert(vim.wait(5000, function() return _G.release ~= nil end, 5))
    _G.filter_in_tool = nil
    unload(buf)
    finish(buf)
    assert.same({ "hold" }, _G.filter_in_tool)
    assert.same({ "hold" }, seen.filter)
    assert.equals(3, seen.messages)
    assert.is_truthy(seen.system)
  end)
end

it("fires StrapsSessionClosed once for a :bdelete! that a running session reopens", function()
  tool_then_text("done")
  local buf = session()
  local closed = 0
  local id = vim.api.nvim_create_autocmd("User", { pattern = "StrapsSessionClosed",
    callback = function(ev) if ev.data.bufnr == buf then closed = closed + 1 end end })
  start(buf, "question")
  assert(vim.wait(5000, function() return _G.release ~= nil end, 5))
  vim.cmd("bdelete! " .. buf)
  state.append(buf, "user", nil, "written in the same tick")
  assert.equals(0, closed)
  _G.release()
  finish(buf)
  vim.wait(30)
  vim.api.nvim_del_autocmd(id)
  assert.equals(1, closed)
end)

it("takes the next free name and leaves another process's file alone", function()
  local first = vim.fs.basename(select(2, session()))
  local number = tonumber(first:match("%-(%d+)%.straps$"))
  local dir, date = state.session_dir(), os.date
  os.date = function() return "20300101-000000" end
  local taken = ("%s/20300101-000000-%d.straps"):format(dir, number + 1)
  write(taken, "%%[straps:system]%%\nother process\n")
  local ok, buf = pcall(state.new_session)
  os.date = date
  assert(ok, buf)
  assert.equals(("20300101-000000-%d.straps"):format(number + 2), vim.fs.basename(vim.api.nvim_buf_get_name(buf)))
  assert.equals("%%[straps:system]%%\nother process\n", read(taken))
  assert.matches("^%%%%%[straps:system%]", read(vim.api.nvim_buf_get_name(buf)))
end)

it("saves invalid tool bytes as UTF-8 and keeps later text after a reopen", function()
  local buf, path = session()
  type_text(buf, "question")
  state.append(buf, "tool_use", { id = "t1", name = "hold" }, "{}")
  state.append(buf, "tool_result", { id = "t1" }, "caf\233")
  state.ensure_trailing_user(buf)
  assert.equals(state.utf8_scrub(read(path)), read(path))
  assert.matches("caf\239\191\189", read(path), 1, true)
  vim.cmd("bwipeout! " .. buf)
  buf = state.open_session_file(path)
  assert.equals("utf-8", vim.bo[buf].fileencoding)
  type_text(buf, "résumé — please")
  _G.answer = function() return text_reply("a → b") end
  assert(loop.start(buf))
  finish(buf)
  assert.matches("résumé — please", read(path), 1, true)
  assert.matches("a → b", read(path), 1, true)
end)

it("reads invalid bytes already in the file as Latin-1 and notifies once", function()
  local buf, path = session()
  type_text(buf, "question")
  vim.cmd("bwipeout! " .. buf)
  write(path, (read(path):gsub("question", "caf\233 question")))
  buf = state.open_session_file(path)
  state.open_session_file(path)
  assert.equals("utf-8", vim.bo[buf].fileencoding)
  assert.is_false(vim.bo[buf].readonly)
  assert.matches("café question", table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"), 1, true)
  assert.equals(1, noticed("Latin-1"))
  type_text(buf, " résumé →")
  assert.is_nil(vim.b[buf].straps_save_error)
  assert.matches("café question résumé →", read(path), 1, true)
end)

it("keeps the digest of a submission that was saved in Latin-1", function()
  local provenance = require("straps.provenance")
  local buf, path = session()
  type_text(buf, "Mon résumé\ndonnées")
  provenance.mark(buf, "Mon résumé")
  assert.matches("%%%%%[straps:user_original%]%%%% 1 %x+\nMon", read(path))
  assert.equals("Mon résumé", provenance.get(buf).latest)
  vim.cmd("bwipeout! " .. buf)
  local text = read(path)
  write(path, (text:gsub("\195(.)", function(byte) return string.char(byte:byte() + 64) end)))
  assert.is_nil(read(path):find("résumé", 1, true))
  for _ = 1, 2 do
    buf = state.open_session_file(path)
    assert.equals("Mon résumé", provenance.get(buf).latest)
    state.append(buf, "assistant", nil, "ok")
    vim.cmd("bwipeout! " .. buf)
  end
  assert.matches("Mon résumé\ndonnées", read(path), 1, true)
end)

it("decodes only the bytes that are not part of a UTF-8 character", function()
  assert.equals("é é → \194\128ÿ", state.utf8_decode("\233 é → \128\255"))
  assert.equals("plain", state.utf8_decode("plain"))
  local long = ("é →"):rep(1000)
  assert.equals(long .. "Ã" .. long, state.utf8_decode(long .. "\195" .. long))
end)

for name, open in pairs({ [":edit"] = function(path) vim.cmd("edit " .. vim.fn.fnameescape(path)) end,
  open_session_file = function(path) vim.api.nvim_set_current_buf(state.open_session_file(path)) end }) do
  it("loads and saves a byte order mark and CRLF line ends through " .. name, function()
    for _, case in ipairs({ { "\239\187\191", "\n" }, { "", "\r\n" }, { "\239\187\191", "\r\n" } }) do
      local path = vim.fn.tempname() .. ".straps"
      write(path, case[1] .. table.concat({ "%%[straps:system]%%", "s", "", "%%[straps:user]%%", "caf\233", "" }, case[2]))
      open(path)
      local buf = vim.api.nvim_get_current_buf()
      assert.same({ "%%[straps:system]%%", "s", "", "%%[straps:user]%%", "café" }, vim.api.nvim_buf_get_lines(buf, 0, 5, false))
      for i = 1, 2 do
        type_text(buf, " typed" .. i)
        vim.uv.fs_utime(path, i, i)
      end
      type_text(buf, " last")
      assert.is_nil(vim.b[buf].straps_save_error)
      assert.matches("%%[straps:system]%%" .. case[2] .. "s" .. case[2], read(path), 1, true)
      assert.matches("typed1 typed2 last" .. case[2], read(path), 1, true)
      vim.cmd.enew()
    end
  end)
end

it("does not write a buffer whose name is a URI", function()
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, "example://transcript")
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "text" })
  assert.equals("", vim.bo[buf].buftype)
  state.persist(buf)
  assert.is_true(vim.bo[buf].modified)
  assert.is_nil(vim.b[buf].straps_save_error)
  assert.equals(0, #notices)
  vim.cmd("bwipeout! " .. buf)
end)

it("records exactly what it wrote after any edit", function()
  local buf, path = session()
  math.randomseed(7)
  local lines = {}
  for i = 1, 1500 do lines[i] = "line " .. i end
  state.append(buf, "assistant", nil, table.concat(lines, "\n"))
  type_text(buf, "nul \0 byte")
  local function saved(step)
    if step % 4 == 0 then vim.uv.fs_utime(path, step, step) end
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "tail " .. step })
    state.persist(buf)
    assert.is_nil(vim.b[buf].straps_save_error, "false conflict after step " .. step)
    local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    assert.is_true(text .. "\n" == read(path), "the file differs after step " .. step)
  end
  for step = 1, 80 do
    local count = vim.api.nvim_buf_line_count(buf)
    local first = math.random(0, count - 1)
    local last = math.min(count, first + math.random(0, step % 9 == 0 and 700 or 3))
    local new = {}
    for i = 1, math.random(0, step % 7 == 0 and 600 or 3) do new[i] = "step " .. step .. " " .. i end
    vim.api.nvim_buf_set_lines(buf, first, last, false, new)
    vim.api.nvim_buf_call(buf, function()
      vim.cmd("let &l:undolevels = &l:undolevels")
      if step % 5 == 0 then vim.cmd("silent undo") end
    end)
    saved(step)
  end
  local text = read(path)
  local middle = math.floor(#text / 2)
  local replaced = text:sub(middle, middle) == "x" and "y" or "x"
  write(path, text:sub(1, middle - 1) .. replaced .. text:sub(middle + 1))
  type_text(buf, "after")
  assert.matches("changed in another process", vim.b[buf].straps_save_error, 1, true)
  vim.cmd("bwipeout! " .. buf)
end)

it("saves a mac transcript with carriage returns in its text after another program touched the file", function()
  local buf, path = session()
  vim.bo[buf].fileformat = "mac"
  state.append(buf, "assistant", nil, "one\rtwo")
  vim.uv.fs_utime(path, 1000, 1000)
  state.append(buf, "assistant", nil, "later")
  assert.is_nil(vim.b[buf].straps_save_error)
  assert.matches("one\ntwo\r", read(path), 1, true)
  assert.matches("later", read(path), 1, true)
end)

it("saves again after an undo emptied the transcript", function()
  local buf, path = session()
  vim.api.nvim_buf_call(buf, function() vim.cmd("silent undo") end)
  assert.same({ "" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  state.persist(buf)
  assert.equals("", read(path))
  vim.uv.fs_utime(path, 1000, 1000)
  type_text(buf, "text")
  assert.is_nil(vim.b[buf].straps_save_error)
  assert.matches("text", read(path), 1, true)
end)

for name, options in pairs({ ["LF"] = "bomb", ["CRLF"] = "bomb fileformat=dos" }) do
  it("saves again after the user emptied and wrote a transcript with a byte order mark and " .. name .. " line ends", function()
    local buf, path = session()
    vim.api.nvim_buf_call(buf, function() vim.cmd("setlocal " .. options .. " | silent %delete _ | silent write!") end)
    assert.equals("\239\187\191", read(path))
    vim.uv.fs_utime(path, 1000, 1000)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "text" })
    state.persist(buf)
    assert.is_nil(vim.b[buf].straps_save_error)
    assert.matches("^\239\187\191text\r?\n$", read(path))
  end)
end

for name, case in pairs({ ["with a draft"] = { "%%[straps:draft]%%\ntyped", "typed" }, ["without a draft"] = { "" } }) do
  it("saves after an undo of :e! made a transcript " .. name .. " shorter than the draft's row", function()
    local buf, path = session()
    local text = "%%[straps:system]%%\ns\n\n%%[straps:user]%%\nhi\n"
    vim.api.nvim_buf_call(buf, function()
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text .. case[1], "\n"))
      vim.cmd("silent noautocmd write!")
      write(path, text .. ("more\n"):rep(9) .. "%%[straps:draft]%%\nother\n")
      vim.cmd("silent edit!")
      assert.equals("other", state.draft_text(buf))
      vim.cmd("silent undo")
    end)
    assert.is_true(state.transcript_end(buf) <= vim.api.nvim_buf_line_count(buf))
    assert.is_nil(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):find("other", 1, true))
    state.persist(buf)
    assert.is_nil(vim.b[buf].straps_save_error)
    assert.is_false(vim.bo[buf].modified)
    assert.equals(case[2], (state.draft_text(buf)))
    local saved = read(path)
    assert.is_nil(saved:find("other", 1, true))
    assert.equals(case[2] and 1 or 0, select(2, saved:gsub("%[straps:draft%]", "")))
    state.persist(buf)
    assert.equals(saved, read(path))
  end)
end

local HISTORY = { "%%[straps:system]%%", "s", "", "%%[straps:user]%%", "hi" }
local DRAFT = "%%[straps:draft]%%"

local function conversation(rows)
  local lines = vim.deepcopy(HISTORY)
  for i = 1, rows do lines[#lines + 1] = "turn " .. i end
  return lines
end

local function joined(history, draft) return vim.list_extend(vim.list_extend(vim.deepcopy(history), { DRAFT }), draft) end

local function assert_boundary(buf, history, draft, label)
  assert.same(history, state.transcript_lines(buf), label)
  assert.equals(table.concat(draft, "\n"), state.draft_text(buf), label)
end

for name, case in pairs({
  ["a longer transcript with a short draft"] = { 0, { "typed" }, 9 },
  ["a longer transcript with a draft past its marker"] = { 0, { "a", "b", "c", "d", "e", "f", "g" }, 3 },
  ["a shorter transcript"] = { 9, { "a", "b", "c" }, 0 },
  ["a transcript of the same length"] = { 3, { "a", "b" }, 3 },
  ["a longer transcript and a draft that is the marker text"] = { 0, { DRAFT }, 1 },
  ["a longer transcript and a draft that holds the marker text"] = { 0, { "a", DRAFT, "b", "c", "d", DRAFT, "e" }, 4 },
  ["a shorter transcript and a draft that holds the marker text"] = { 9, { DRAFT, "a", DRAFT, "b" }, 0 },
}) do
  for _, reload in ipairs({ "edit!", "checktime" }) do
    it("keeps the draft and the conversation apart after an undo and a redo of :" .. reload .. " to " .. name, function()
      local buf, path = session()
      local history, draft, loaded = conversation(case[1]), case[2], conversation(case[3])
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, joined(history, draft))
      state.reset_draft(buf)
      state.persist(buf)
      write(path, table.concat(joined(loaded, { "other" }), "\n") .. "\n")
      vim.uv.fs_utime(path, 1000, 1000)
      vim.o.autoread = true
      vim.cmd("silent " .. reload)
      assert_boundary(buf, loaded, { "other" }, "loaded")
      vim.cmd("silent undo")
      assert_boundary(buf, history, draft, "in the tick of the undo")
      state.persist(buf)
      assert_boundary(buf, history, draft, "after the undo")
      assert.same(joined(history, draft), vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      vim.cmd("silent redo")
      state.persist(buf)
      assert_boundary(buf, loaded, { "other" }, "after the redo")
      assert.same(joined(loaded, { "other" }), vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      assert.is_nil(vim.b[buf].straps_save_error)
    end)
  end
end

it("keeps the draft and the conversation apart after a filter over the whole buffer", function()
  local buf = session()
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, joined(conversation(2), { "typed" }))
  state.reset_draft(buf)
  state.persist(buf)
  vim.cmd("silent %!cat")
  state.persist(buf)
  assert_boundary(buf, conversation(2), { "typed" })
  assert.same(joined(conversation(2), { "typed" }), vim.api.nvim_buf_get_lines(buf, 0, -1, false))
end)

local function buffer_lines(buf) return vim.api.nvim_buf_get_lines(buf, 0, -1, false) end

local function undo_break() vim.cmd("let &l:undolevels = &l:undolevels") end

local function transcript(history, draft)
  local buf, path = session()
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, joined(history, draft))
  state.reset_draft(buf)
  state.persist(buf)
  undo_break()
  return buf, path
end

it("reads no draft after an undo of :edit! to a text without a marker, and keeps every line", function()
  for _, case in ipairs({ { 2, { "a", "b" }, 5 }, { 9, { "a", DRAFT, "b" }, 0 }, { 0, { "a", DRAFT, "b" }, 9 }, { 3, { "a" }, 2 } }) do
    local history, draft = conversation(case[1]), case[2]
    local marker_in_draft = vim.tbl_contains(draft, DRAFT)
    local buf, path = transcript(history, draft)
    vim.api.nvim_buf_set_lines(buf, #history, #history + 1, false, {})
    write(path, table.concat(joined(conversation(case[3]), { "other" }), "\n") .. "\n")
    vim.cmd("silent edit!")
    vim.cmd("silent undo")
    local all = vim.list_extend(vim.deepcopy(history), draft)
    assert.same(all, buffer_lines(buf))
    if marker_in_draft then
      assert_boundary(buf, vim.list_extend(vim.deepcopy(history), { "a" }), { "b" })
    else
      assert.is_nil((state.draft_text(buf)))
      assert.same(all, state.transcript_lines(buf))
    end
    state.persist(buf)
    assert.same(all, buffer_lines(buf))
    assert.is_nil(vim.b[buf].straps_save_error)
    vim.cmd("silent undo")
    assert_boundary(buf, history, draft)
  end
end)

it("reads the draft below a marker that the user types into a text without one", function()
  local buf, path = session()
  vim.api.nvim_set_current_buf(buf)
  write(path, table.concat(vim.list_extend(conversation(3), { "typed", "more" }), "\n") .. "\n")
  vim.cmd("silent edit!")
  assert.is_nil((state.draft_text(buf)))
  vim.cmd("silent 8normal! o" .. DRAFT)
  assert_boundary(buf, conversation(3), { "typed", "more" })
  vim.cmd("silent undo")
  assert.is_true(state.transcript_end(buf) >= 8)
end)

it("sends only the draft after a deleted marker, a save, :edit! and three undos", function()
  local buf = transcript(conversation(3), { "typed", "more" })
  vim.cmd("silent 9delete")
  state.persist(buf)
  vim.cmd("silent edit!")
  for _, row in ipairs({ 8, false, 8 }) do
    vim.cmd("silent undo")
    assert.equals(row or nil, state.draft_row(buf))
    assert_boundary(buf, conversation(3), { "typed", "more" })
  end
  local request
  _G.answer = function(req)
    request = vim.deepcopy(req.messages)
    return text_reply("ok")
  end
  require("straps.steering").send(buf)
  assert(vim.wait(2000, function() return request and not loop.running(buf) end, 5))
  assert.same({ "hi\nturn 1\nturn 2\nturn 3", "typed\nmore" },
    vim.tbl_map(function(part) return part.text end, request[1].content))
end)

for name, reload in pairs({ [":checktime"] = "checktime", [":edit!"] = "edit!" }) do
  it("takes no conversation line as draft after an undo and a redo of " .. name .. " to a file without a marker", function()
    for _, case in ipairs({ { 9, 0 }, { 0, 9 }, { 3, 3 } }) do
      local buf, path = transcript(conversation(case[1]), { "typed", "more" })
      write(path, table.concat(conversation(case[2]), "\n") .. "\n")
      vim.uv.fs_utime(path, 1000, 1000)
      vim.o.autoread = true
      vim.cmd("silent " .. reload)
      local lines, draft = buffer_lines(buf), (state.draft_text(buf))
      assert.is_true(draft == nil or draft == "")
      vim.cmd("silent undo")
      assert_boundary(buf, conversation(case[1]), { "typed", "more" })
      vim.cmd("silent redo")
      assert.same(lines, buffer_lines(buf))
      assert.same(conversation(case[2]), state.transcript_lines(buf))
      assert.equals(draft, (state.draft_text(buf)))
      vim.cmd("silent write")
      assert.same(conversation(case[2]), state.transcript_lines(buf))
      assert.equals(draft, (state.draft_text(buf)))
    end
  end)
end

it("takes no conversation line as draft after the undo of a reload that followed open_draft", function()
  local buf, path = session()
  vim.api.nvim_set_current_buf(buf)
  write(path, table.concat(conversation(0), "\n") .. "\n")
  vim.cmd("silent edit!")
  state.open_draft(buf, { keep_unmodified = true })
  write(path, table.concat(conversation(6), "\n") .. "\n")
  vim.cmd("silent edit!")
  vim.cmd("silent undo")
  assert_boundary(buf, conversation(0), { "" })
  vim.cmd("silent redo")
  vim.cmd("silent write")
  assert.same(conversation(6), state.transcript_lines(buf))
  assert.is_nil(state.draft_text(buf))
end)

it("finds the draft after :noautocmd edit! loads another file into the buffer", function()
  local buf, path = transcript(conversation(6), { "typed" })
  write(path, table.concat(joined(conversation(1), { "other" }), "\n") .. "\n")
  vim.cmd("silent edit!")
  vim.cmd("silent undo")
  state.persist(buf)
  vim.cmd("silent write!")
  local successor = vim.fn.tempname() .. ".straps"
  write(successor, table.concat(joined(conversation(20), { "successor" }), "\n") .. "\n")
  vim.cmd("silent noautocmd keepalt file " .. vim.fn.fnameescape(successor))
  vim.cmd("silent noautocmd keepalt edit!")
  assert_boundary(buf, conversation(20), { "successor" })
  vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "above" })
  assert.equals(#conversation(20) + 1, state.draft_row(buf))
end)

local HISTORY_4 = conversation(4)
local function changed_history(from, to, ...)
  return vim.list_extend(vim.list_extend(vim.list_slice(HISTORY_4, 1, from), { ... }), vim.list_slice(HISTORY_4, to))
end
for name, case in pairs({
  [":move of the marker up"] = { "10move 7", vim.list_slice(HISTORY_4, 1, 7), { "turn 3", "turn 4", "x", "y", "z" } },
  [":move of the marker to the first line"] = { "10move 0", {}, vim.list_extend(vim.deepcopy(HISTORY_4), { "x", "y", "z" }) },
  [":move of the marker down"] = { "10move 12", vim.list_extend(vim.deepcopy(HISTORY_4), { "x", "y" }), { "z" } },
  [":move of the marker to the last line"] = { "10move $", vim.list_extend(vim.deepcopy(HISTORY_4), { "x", "y", "z" }), {} },
  [":move of the marker with a line above it"] = { "9,10move 11", changed_history(8, 10, "x", "turn 4"), { "y", "z" } },
  [":move of a draft line into the conversation"] = { "11move 2", changed_history(2, 3, "x"), { "y", "z" } },
  [":move of a conversation line into the draft"] = { "9move 11", vim.list_slice(HISTORY_4, 1, 8), { "x", "turn 4", "y", "z" } },
  [":%!cat"] = { "%!cat", HISTORY_4, { "x", "y", "z" } },
  [":%! that drops lines"] = { "%!grep -v '^turn 2\\|^y'", changed_history(6, 8), { "x", "z" } },
  [":%! that adds lines"] = { "%!sed 's/^turn 2/new\\n&/'", changed_history(6, 7, "new"), { "x", "y", "z" } },
  [":%! that drops the marker"] = { "%!grep -v draft", HISTORY_4, { "x", "y", "z" }, true },
  ["a filter over the end of the conversation"] = { "7,9!sort -r", changed_history(6, 10, "turn 4", "turn 3", "turn 2"),
    { "x", "y", "z" } },
  ["a filter over the marker's neighbours"] = { "9,11!cat", HISTORY_4, { "x", "y", "z" } },
  ["a filter that drops the marker and its neighbours"] = { "9,11!grep -v draft", HISTORY_4, { "x", "y", "z" }, true },
  [":g that deletes conversation lines"] = { "g/^turn/d", HISTORY, { "x", "y", "z" } },
  [":g that deletes the marker"] = { "g/draft/d", HISTORY_4, { "x", "y", "z" }, true },
  [":g that moves lines"] = { "g/^turn/move 5", changed_history(5, 10, "turn 4", "turn 3", "turn 2", "turn 1"), { "x", "y", "z" } },
  ["J on the line above the marker"] = { "9normal! J", changed_history(8, 10, "turn 4 " .. DRAFT), { "x", "y", "z" }, true },
  ["J on the marker"] = { "10normal! J", HISTORY_4, { DRAFT .. " x", "y", "z" }, true },
  ["typing after the marker"] = { "10normal! A!", HISTORY_4, { DRAFT .. "!", "x", "y", "z" }, true, changed_history(9, 10, DRAFT .. "!") },
  ["typing in the marker"] = { "10normal! 5l5s#", HISTORY_4, { "%%[st#draft]%%", "x", "y", "z" }, true, changed_history(9, 10, "%%[st#draft]%%") },
  ["a new line above the marker"] = { "10normal! Onew", changed_history(9, 10, "new"), { "x", "y", "z" } },
  ["a new line below the marker"] = { "10normal! onew", HISTORY_4, { "new", "x", "y", "z" } },
  ["a deletion from the conversation to the draft"] = { "8,11delete", vim.list_slice(HISTORY_4, 1, 7), { "y", "z" }, true },
  ["a deletion of every line"] = { "%delete", {}, { "" }, true },
  [":s on every line"] = { "%s/$/./", vim.tbl_map(function(line) return line .. "." end, changed_history(9, 10, DRAFT)),
    { "x.", "y.", "z." }, true },
}) do
  it("keeps the draft through " .. name .. ", an undo and a redo", function()
    local draft = { "x", "y", "z" }
    local buf = transcript(HISTORY_4, draft)
    vim.cmd("silent " .. case[1])
    local lines = buffer_lines(buf)
    local function verify(label)
      assert.same(lines, buffer_lines(buf), label)
      assert_boundary(buf, case[2], case[3], label)
      assert.equals(not case[4] and #case[2] or nil, state.draft_row(buf), label)
    end
    verify("after the command")
    for round = 1, 2 do
      vim.cmd("silent undo")
      assert.same(joined(HISTORY_4, draft), buffer_lines(buf))
      assert_boundary(buf, HISTORY_4, draft, "after undo " .. round)
      assert.equals(#HISTORY_4, state.draft_row(buf))
      vim.cmd("silent redo")
      if name == ":%! that drops the marker" or name == "a deletion of every line" then
        assert.same(lines, buffer_lines(buf))
        assert.is_nil((state.draft_text(buf)))
      elseif case[5] then
        assert_boundary(buf, case[5], draft, "after redo " .. round)
      else
        verify("after redo " .. round)
      end
    end
    vim.cmd("silent undo")
    state.persist(buf)
    assert.same(joined(HISTORY_4, draft), buffer_lines(buf))
  end)
end

it("returns to the first marker when an undo or a deletion removes one that was pasted above it", function()
  local buf = transcript(conversation(4), { "x", DRAFT, "y" })
  vim.api.nvim_buf_set_lines(buf, 7, 7, false, { DRAFT })
  assert.equals(7, state.draft_row(buf))
  vim.cmd("silent undo")
  assert_boundary(buf, conversation(4), { "x", DRAFT, "y" })
  vim.cmd("silent redo")
  assert.equals(7, state.draft_row(buf))
  vim.api.nvim_buf_set_lines(buf, 0, 1, false, {})
  vim.api.nvim_buf_set_lines(buf, 6, 7, false, {})
  assert_boundary(buf, vim.list_slice(conversation(4), 2), { "x", DRAFT, "y" })
end)

it("keeps a marker below the draft's boundary as draft text", function()
  local buf = transcript(conversation(1), { "x", "y" })
  vim.api.nvim_buf_set_lines(buf, 8, 8, false, { DRAFT })
  assert_boundary(buf, conversation(1), { "x", DRAFT, "y" })
  state.persist(buf)
  vim.cmd("silent 7delete")
  vim.api.nvim_buf_set_lines(buf, 6, 6, false, { "new", DRAFT })
  assert_boundary(buf, conversation(1), { "new", DRAFT, "x", DRAFT, "y" })
end)

it("keeps the separator when :move moves a marker that the user typed in the draft", function()
  local buf = transcript(conversation(1), { "x", DRAFT, "y", "z" })
  vim.cmd("silent 9move $")
  assert_boundary(buf, conversation(1), { "x", "y", "z", DRAFT })
  vim.cmd("silent undo")
  assert_boundary(buf, conversation(1), { "x", DRAFT, "y", "z" })
end)

it("takes a marker in the replaced lines of the old separator as the separator", function()
  local buf = transcript(conversation(1), { "x", "y", "z" })
  vim.api.nvim_buf_set_lines(buf, 6, 9, false, { "one", "two", DRAFT })
  assert_boundary(buf, vim.list_extend(conversation(1), { "one", "two" }), { "z" })
end)

it("takes the first marker of a new text for the whole buffer as the separator", function()
  local buf = transcript(conversation(1), { "x", "y", "z", "v", "w" })
  vim.cmd("silent 7delete")
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, joined(conversation(9), { "a" }))
  assert_boundary(buf, conversation(9), { "a" })
end)

it("takes no conversation line as draft when an undo removes a pasted marker after an undo of :edit!", function()
  local buf, path = transcript(conversation(4), { "x", "y" })
  vim.api.nvim_buf_set_lines(buf, 7, 7, false, { DRAFT })
  state.persist(buf)
  write(path, table.concat(joined(conversation(2), { "other" }), "\n") .. "\n")
  vim.cmd("silent edit!")
  vim.cmd("silent undo")
  assert.equals(7, state.draft_row(buf))
  vim.cmd("silent undo")
  assert.same(joined(conversation(4), { "x", "y" }), buffer_lines(buf))
  assert.is_nil((state.draft_text(buf)))
end)

it("takes no conversation line as draft when an undo restores a deleted end of the conversation", function()
  local buf = transcript(conversation(4), { "x", "y" })
  vim.cmd("silent 10delete")
  undo_break()
  vim.cmd("silent 9delete")
  vim.cmd("silent undo")
  assert.is_nil((state.draft_text(buf)))
  state.append(buf, "assistant", nil, "answer")
  vim.cmd("silent undo")
  vim.cmd("silent undo")
  assert_boundary(buf, conversation(4), { "x", "y" })
  for _ = 1, 2 do vim.cmd("silent redo") end
  assert.is_nil((state.draft_text(buf)))
end)

local function idle(buf)
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  vim.wait(200, function() return vim.api.nvim_buf_get_changedtick(buf) ~= tick end, 1)
end

for name, case in pairs({
  ["dd on the marker"] = { "10normal! dd", {}, { "x", "y" } },
  ["a deletion on both sides"] = { "9,11delete", { [9] = false }, { "y" } },
  ["J on the marker"] = { "10normal! J", {}, { " x", "y" } },
  ["J on the last conversation line"] = { "9normal! J", { [9] = "turn 4 " }, { "x", "y" } },
  ["x on the marker"] = { "10normal! x", {}, { "x", "y" } },
  ["cc on the marker"] = { "10normal! cc", {}, { "x", "y" } },
  ["typing on the marker"] = { "10normal! Aword", {}, { "word", "x", "y" } },
  ["replacing the marker's text"] = { "10normal! ccword", {}, { "word", "x", "y" } },
  ["deleting everything"] = { "%delete", "none", { "" } },
}) do
  it("restores the marker after " .. name .. ", and one undo reverts both", function()
    local buf = transcript(conversation(4), { "x", "y" })
    local history = case[2] == "none" and {} or conversation(4)
    if case[2] ~= "none" then
      if case[2][9] == false then table.remove(history, 9) elseif case[2][9] then history[9] = case[2][9] end
    end
    vim.cmd("silent " .. case[1])
    undo_break()
    idle(buf)
    assert_boundary(buf, history, case[3])
    vim.cmd("silent undo")
    assert_boundary(buf, conversation(4), { "x", "y" })
    vim.cmd("silent redo")
    assert_boundary(buf, history, case[3])
  end)
end

it("puts the cursor in the draft after an insert-mode <BS> joins the draft with the marker", function()
  local buf = transcript(conversation(4), { "x", "y" })
  vim.api.nvim_buf_set_text(buf, 9, #DRAFT, 10, 0, { "" })
  vim.api.nvim_win_set_cursor(0, { 10, #DRAFT })
  idle(buf)
  assert_boundary(buf, conversation(4), { "x", "y" })
  assert.same({ 11, 0 }, vim.api.nvim_win_get_cursor(0))
end)

it("does not restore the marker after an undo or in a buffer that is not modifiable", function()
  local buf = transcript(conversation(4), { "x", "y" })
  vim.v.errmsg = ""
  vim.cmd("silent 10delete")
  vim.bo[buf].modifiable = false
  vim.wait(20)
  assert.equals("", vim.v.errmsg)
  vim.bo[buf].modifiable = true
  assert.is_nil(state.draft_row(buf))
  assert.equals("x\ny", (state.draft_text(buf)))
  vim.cmd("silent undo")
  vim.cmd("silent 10delete")
  undo_break()
  vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "z" })
  vim.cmd("silent undo")
  vim.wait(20)
  assert.equals("", vim.v.errmsg)
  assert.is_nil(state.draft_row(buf))
end)

it("keeps a line pasted below the marker in the draft when the marker is deleted next", function()
  local buf = transcript(conversation(4), { "x", "y" })
  vim.api.nvim_buf_set_lines(buf, 10, 10, false, { "pasted" })
  undo_break()
  vim.cmd("silent 10delete")
  assert.equals("pasted\nx\ny", (state.draft_text(buf)))
end)

for _, command in ipairs({ "%s/$/ changed/", "%!cat" }) do
  it("takes no conversation line as draft when undos of " .. command .. " and of a pasted marker return the old text", function()
    local buf = transcript(conversation(4), { "x", "y" })
    vim.api.nvim_buf_set_lines(buf, 7, 7, false, { DRAFT })
    undo_break()
    vim.cmd("silent " .. command)
    undo_break()
    vim.cmd("silent undo")
    vim.cmd("silent undo")
    assert.same(joined(conversation(4), { "x", "y" }), buffer_lines(buf))
    assert.is_nil((state.draft_text(buf)))
  end)
end

it("takes no appended line as draft when a redo returns to a text that had no draft", function()
  local buf, path = transcript(conversation(4), { "x", "y" })
  vim.cmd("silent 10delete")
  write(path, table.concat(joined(conversation(2), { "other" }), "\n") .. "\n")
  vim.cmd("silent edit!")
  vim.cmd("silent undo")
  assert.is_nil((state.draft_text(buf)))
  state.append(buf, "assistant", nil, "answer")
  vim.cmd("silent undo")
  vim.cmd("silent undo")
  assert_boundary(buf, conversation(4), { "x", "y" })
  for _ = 1, 2 do
    vim.cmd("silent redo")
    assert.is_nil((state.draft_text(buf)))
  end
  assert.equals("answer", vim.api.nvim_buf_get_lines(buf, -2, -1, false)[1])
end)

it("keeps a boundary without a marker through an edit of the lines around it and an undo", function()
  for name, edit in pairs({
    replace = function(buf) vim.api.nvim_buf_set_lines(buf, 7, 11, false, { "one", "two", "three", "four" }) end,
    filter = function() vim.cmd("silent 8,11!sed s/$/./") end,
    ["filter that adds lines"] = function() vim.cmd("silent 8,9!sed 's/$/\\nnew/'") end,
  }) do
    local buf = transcript(conversation(4), { "x", "y", "z" })
    vim.cmd("silent 10delete")
    undo_break()
    edit(buf)
    assert.equals(3, #vim.split(state.draft_text(buf), "\n"), name)
    vim.cmd("silent undo")
    assert_boundary(buf, conversation(4), { "x", "y", "z" }, name)
  end
end)

it("reads no draft after the undo of a filter over a whole buffer that has no marker", function()
  local buf = transcript(conversation(4), { "x", "y" })
  vim.cmd("silent 10delete")
  undo_break()
  vim.cmd("silent %!sed 's/^turn 1/new\\n&/'")
  assert.equals("x\ny", state.draft_text(buf))
  vim.cmd("silent undo")
  assert.is_nil((state.draft_text(buf)))
end)

it("finds the draft after :noautocmd checktime, and in a BufReadPost callback of :checktime", function()
  for _, command in ipairs({ "noautocmd checktime", "checktime" }) do
    local buf, path = transcript(conversation(6), { "typed" })
    write(path, table.concat(joined(conversation(1), { "other", "lines" }), "\n") .. "\n")
    vim.uv.fs_utime(path, 1000, 1000)
    vim.o.autoread = true
    local row
    local id = vim.api.nvim_create_autocmd("BufReadPost", { buffer = buf, callback = function() row = state.draft_row(buf) end })
    vim.cmd("silent " .. command)
    vim.api.nvim_del_autocmd(id)
    assert.equals(command == "checktime" and 6 or nil, row)
    assert_boundary(buf, conversation(1), { "other", "lines" }, command)
  end
end)

it("gives a fold expression the boundary of the changed text", function()
  local buf = transcript(conversation(4), { "x", DRAFT, "y", DRAFT, "z", DRAFT })
  local expected, seen, calls = nil, {}, 0
  _G.draft_fold = function()
    calls = calls + 1
    if expected then seen[#seen + 1] = { state.draft_row(buf) or false, state.transcript_end(buf) } end
    return 0
  end
  local saved = { vim.wo.foldmethod, vim.wo.foldexpr }
  vim.wo.foldexpr, vim.wo.foldmethod = "v:lua.draft_fold()", "expr"
  local function change(row, last, lines, draft_row, tail)
    expected, seen = { draft_row, tail or draft_row }, {}
    vim.api.nvim_buf_set_lines(buf, row, last, false, lines)
    vim.cmd("redraw")
    assert.is_true(#seen > 0)
    for _, found in ipairs(seen) do assert.same(expected, found) end
  end
  change(2, 3, { "a", "b", "c" }, 11)
  change(2, 5, { "a" }, 9)
  change(10, 11, { "p", "q", "r" }, 9)
  change(10, 13, { "p" }, 9)
  change(9, 10, {}, false, 9)
  vim.wo.foldmethod, vim.wo.foldexpr = saved[1], saved[2]
end)

it("reads no draft after the undo of a deletion across a boundary that has no marker", function()
  local buf = transcript(conversation(4), { "x", "y" })
  vim.cmd("silent 10delete")
  undo_break()
  vim.cmd("silent 9,10delete")
  assert_boundary(buf, vim.list_slice(conversation(4), 1, 8), { "y" })
  undo_break()
  vim.api.nvim_buf_set_lines(buf, 8, 8, false, { "new" })
  assert_boundary(buf, vim.list_slice(conversation(4), 1, 8), { "new", "y" })
  vim.cmd("silent undo")
  vim.cmd("silent undo")
  assert.is_nil(state.draft_text(buf))
  vim.cmd("silent undo")
  assert_boundary(buf, conversation(4), { "x", "y" })
end)

it("finds the draft after undos past two reloads that an undo file holds", function()
  local undofile, undodir = vim.o.undofile, vim.o.undodir
  vim.o.undofile, vim.o.undodir = true, vim.fn.tempname()
  vim.fn.mkdir(vim.o.undodir, "p")
  local buf, path = session()
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, joined(conversation(2), { "a", "b" }))
  state.reset_draft(buf)
  state.persist(buf)
  local states = {}
  for i, rows in ipairs({ 9, 0, 6 }) do
    write(path, table.concat(joined(conversation(rows), { "draft " .. i }), "\n") .. "\n")
    vim.cmd("silent edit!")
    states[vim.fn.undotree().seq_cur] = { conversation(rows), { "draft " .. i } }
    vim.cmd("let &l:undolevels = &l:undolevels")
    vim.api.nvim_buf_set_text(buf, -1, -1, -1, -1, { "!" })
    state.persist(buf)
    states[vim.fn.undotree().seq_cur] = { conversation(rows), { "draft " .. i .. "!" } }
  end
  local first = math.min(unpack(vim.tbl_keys(states)))
  vim.cmd("silent enew")
  vim.cmd("bwipeout! " .. buf)
  vim.cmd("silent edit " .. vim.fn.fnameescape(path))
  buf = vim.api.nvim_get_current_buf()
  vim.b[buf].straps_session = true
  assert_boundary(buf, conversation(6), { "draft 3!" })
  local undone = 0
  while vim.fn.undotree().seq_cur > first do
    vim.cmd("silent undo")
    vim.wait(0)
    undone = undone + 1
    local expected = states[vim.fn.undotree().seq_cur]
    assert_boundary(buf, expected[1], expected[2], "after undo " .. undone)
  end
  vim.o.undofile, vim.o.undodir = undofile, undodir
  assert.equals(5, undone)
  assert_boundary(buf, conversation(9), { "draft 1" })
end)

for name, commands in pairs({
  [":undo|undo|redo|redo"] = "silent undo|silent undo|silent redo|silent redo",
  ["uu<C-r><C-r>"] = vim.keycode("silent normal! uu<C-r><C-r>"),
}) do
  it("finds the draft after " .. name .. " past a reload in one tick", function()
    for _, case in ipairs({ { 9, 0 }, { 0, 9 }, { 6, 8 } }) do
      local buf, path = session()
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, joined(conversation(case[1]), { "typed", "more" }))
      state.reset_draft(buf)
      state.persist(buf)
      write(path, table.concat(joined(conversation(case[2]), { "other" }), "\n") .. "\n")
      vim.cmd("silent edit!")
      local reload = vim.fn.undotree().seq_cur
      vim.cmd(commands)
      assert.equals(reload, vim.fn.undotree().seq_cur)
      assert_boundary(buf, conversation(case[2]), { "other" }, "in the tick")
      vim.wait(0)
      assert_boundary(buf, conversation(case[2]), { "other" }, "after the tick")
      state.persist(buf)
      assert_boundary(buf, conversation(case[2]), { "other" }, "after a save")
    end
  end)
end

it("finds the draft after the undo of an edit made in the tick that undid a reload", function()
  for rows = 0, 12 do
    local buf, path = session()
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, joined(conversation(6), { "typed", "more" }))
    state.reset_draft(buf)
    state.persist(buf)
    write(path, table.concat(joined(conversation(rows), { "one", "two", "three", "four", "five" }), "\n") .. "\n")
    vim.cmd("silent edit!")
    vim.cmd("silent undo")
    vim.cmd("let &l:undolevels = &l:undolevels")
    vim.api.nvim_buf_set_lines(buf, #conversation(6) + 1, -1, false, { "changed" })
    vim.wait(0)
    assert_boundary(buf, conversation(6), { "changed" })
    vim.cmd("silent undo")
    assert_boundary(buf, conversation(6), { "typed", "more" }, "after a reload of " .. rows .. " rows")
  end
end)

it("keeps the draft when the user deletes the marker after an undo of :edit!", function()
  for _, case in ipairs({ { 2, 9 }, { 9, 2 } }) do
    local buf, path = session()
    local history, draft = conversation(case[1]), { "a", DRAFT, "b" }
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, joined(history, draft))
    state.reset_draft(buf)
    state.persist(buf)
    write(path, table.concat(joined(conversation(case[2]), { "other" }), "\n") .. "\n")
    vim.cmd("silent edit!")
    vim.cmd("silent undo")
    vim.wait(0)
    vim.api.nvim_buf_set_lines(buf, #history, #history + 1, false, {})
    state.persist(buf)
    assert_boundary(buf, history, draft)
  end
end)

it("finds the draft after an undo of :edit! and another edit in one tick", function()
  local buf, path = session()
  vim.api.nvim_set_current_buf(buf)
  local history, draft = conversation(9), { "a", DRAFT, "b" }
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, joined(history, draft))
  state.reset_draft(buf)
  state.persist(buf)
  write(path, table.concat(joined(conversation(0), { "other" }), "\n") .. "\n")
  vim.cmd("silent edit!")
  vim.cmd("silent undo")
  vim.api.nvim_buf_set_lines(buf, 6, 7, false, { "one", "two", "three" })
  history = vim.list_extend(vim.list_slice(history, 1, 6), vim.list_extend({ "one", "two", "three" }, vim.list_slice(history, 8)))
  assert_boundary(buf, history, draft)
  vim.api.nvim_buf_set_lines(buf, #history, #history + 1, false, {})
  assert.is_nil(state.draft_row(buf))
  assert_boundary(buf, history, draft)
end)

it("keeps the draft and the conversation apart when :undo jumps between branches with and without a reload", function()
  local buf, path = session()
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, joined(conversation(2), { "a", "b" }))
  state.reset_draft(buf)
  state.persist(buf)
  write(path, table.concat(joined(conversation(5), { "other" }), "\n") .. "\n")
  vim.cmd("silent edit!")
  local reload = vim.fn.undotree().seq_cur
  vim.cmd("silent undo")
  vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "c" })
  local branch = vim.fn.undotree().seq_cur
  for _ = 1, 2 do
    vim.cmd("silent undo " .. reload)
    state.persist(buf)
    assert_boundary(buf, conversation(5), { "other" })
    vim.cmd("silent undo " .. branch)
    state.persist(buf)
    assert_boundary(buf, conversation(2), { "a", "b", "c" })
  end
end)

it("keeps the draft's boundary when a reload is older than undolevels and every line changes", function()
  local buf, path = session()
  vim.api.nvim_set_current_buf(buf)
  write(path, table.concat(joined(conversation(2), { "a" }), "\n") .. "\n")
  vim.cmd("silent edit!")
  vim.bo[buf].undolevels = 1
  for i = 1, 3 do
    vim.cmd("let &l:undolevels = 1")
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "line " .. i })
  end
  vim.cmd("let &l:undolevels = 1")
  local row = state.draft_row(buf)
  vim.api.nvim_buf_set_lines(buf, row, row + 1, false, {})
  vim.cmd([[silent %s/$/./]])
  state.persist(buf)
  assert.equals("a.\nline 1.\nline 2.\nline 3.", state.draft_text(buf))
end)

it("returns the draft's row after it puts a marker on the first line", function()
  local buf = session()
  state.open_draft(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "typed" })
  assert.is_nil(state.draft_row(buf))
  assert.equals(0, state.repair_draft(buf))
  assert.equals(0, state.draft_row(buf))
  assert.equals("typed", state.draft_text(buf))
end)

for name, reloads in pairs({ ["reloads, deleted markers, edits"] = true, ["deleted markers, edits"] = false }) do
  it("keeps the draft and the conversation apart through " .. name .. ", undo and redo in any order", function()
    local seen, unknown, known = {}, 0, 0
    for seed = 1, 30 do
      math.randomseed(seed)
      local buf, path = session()
      vim.api.nvim_set_current_buf(buf)
      local current, states, trace, removed = nil, {}, {}, false
      local function text(prefix, most)
        local lines = {}
        for i = 1, math.random(most) do lines[i] = math.random(5) == 1 and DRAFT or prefix .. math.random(1000) end
        return lines
      end
      local function seq() return vim.fn.undotree().seq_cur end
      local function set(row, last, lines)
        undo_break()
        vim.api.nvim_buf_set_lines(buf, row, last, false, lines)
      end
      local function travel(...)
        for _, command in ipairs({ ... }) do
          local at = seq()
          if command == "redo" or seq() > states.first then vim.cmd("silent " .. command) end
          current = assert(states[seq()], "no state " .. seq())
          removed = removed and seq() == at
        end
      end
      local function tracked() return state.draft_text(buf) == table.concat(current.draft, "\n") end
      local function repaired() return { history = current.history, draft = current.draft, marker = true } end
      local steps = {
        reload = function()
          current = { history = conversation(math.random(0, 12)), draft = text("other ", 6), marker = true }
          write(path, table.concat(joined(current.history, current.draft), "\n") .. "\n")
          vim.cmd("silent edit!")
        end,
        type = function()
          if not tracked() then return end
          local draft = text("typed ", 6)
          if not current.marker and vim.tbl_contains(vim.list_extend(vim.deepcopy(draft), current.draft), DRAFT) then return end
          set(state.transcript_end(buf) + (current.marker and 1 or 0), -1, draft)
          current = { history = current.history, draft = draft, marker = current.marker }
        end,
        append = function()
          if not tracked() then return end
          state.append(buf, "assistant", nil, "answer")
          current = repaired()
          current.history = vim.list_extend(vim.deepcopy(current.history), { "", "%%[straps:assistant]%%", "answer" })
        end,
        save = function()
          if tracked() then current = repaired() end
          state.persist(buf)
        end,
        remove_marker = function()
          if not current.marker then return end
          set(#current.history, #current.history + 1, {})
          current = { history = current.history, draft = current.draft }
          removed = true
        end,
        undo = function() travel("undo") end,
        redo = function() travel("redo") end,
        undo_twice = function() travel("undo", "undo") end,
        undo_redo = function() travel("undo", "redo") end,
        undo_twice_redo_twice = function() travel("undo", "undo", "redo", "redo") end,
      }
      steps.reload()
      if not reloads then steps.reload = nil end
      local names = vim.tbl_keys(steps)
      table.sort(names)
      states.first = seq()
      states[seq()] = current
      local function verify(label)
        local lines = vim.deepcopy(current.history)
        if current.marker then lines[#lines + 1] = DRAFT end
        assert.same(vim.list_extend(lines, current.draft), buffer_lines(buf), label)
        if not current.marker and state.draft_text(buf) == nil then
          unknown = unknown + 1
          assert.is_true(reloads or vim.tbl_contains(current.draft, DRAFT), label)
          assert.same(lines, state.transcript_lines(buf), label)
        elseif not current.marker and reloads and vim.tbl_contains(current.draft, DRAFT) then
          assert.is_true(state.transcript_end(buf) >= #current.history, label)
        else
          known = known + (current.marker and 0 or 1)
          assert_boundary(buf, current.history, current.draft, label)
        end
      end
      for step = 1, 60 do
        local chosen = names[math.random(#names)]
        trace[#trace + 1], seen[chosen] = chosen, true
        local newest, before = vim.fn.undotree().seq_last, current
        local label = ("seed %d, step %d: %s"):format(seed, step, table.concat(trace, " ", math.max(1, #trace - 8)))
        steps[chosen]()
        for between = newest + 1, vim.fn.undotree().seq_last do
          states[between] = { history = before.history, draft = before.draft, marker = true }
        end
        states[seq()] = current
        verify(label)
        if math.random(2) == 1 then
          if removed and not current.marker and tracked() then
            current = repaired()
            if #current.draft == 0 then current.draft = { "" } end
            states[seq()] = current
          end
          removed = false
          vim.wait(10, function() return state.draft_row(buf) ~= nil end, 1)
          verify(label .. " and an idle editor")
        end
      end
      vim.cmd("enew!")
      vim.api.nvim_buf_delete(buf, { force = true })
    end
    assert.equals(reloads and 10 or 9, vim.tbl_count(seen))
    assert.is_true(known > 50)
    if reloads then assert.is_true(unknown > 10) end
  end)
end

it("reports a save that fails before the write", function()
  local buf, path = session()
  local repair = state.repair_draft
  state.append_text(buf, "kept in the buffer")
  state.repair_draft = function() error("repair failed") end
  local ok, err = pcall(state.persist, buf)
  state.repair_draft = repair
  assert(ok, err)
  assert.matches("repair failed", vim.b[buf].straps_save_error, 1, true)
  assert.equals(1, noticed("not saved"))
  state.persist(buf)
  assert.is_nil(vim.b[buf].straps_save_error)
  assert.matches("kept in the buffer", read(path), 1, true)
end)

for name, call in pairs({ ["a call from Lua"] = function(save) save() end, ["vim.cmd"] = function(save)
  _G.save_transcript = save
  vim.cmd("lua _G.save_transcript()")
end, [":try"] = function(save)
  _G.save_transcript = save
  vim.cmd("try | call v:lua.save_transcript() | endtry")
end }) do
  it("does not raise through " .. name .. " when vim.notify raises for a transcript that is not saved", function()
    local buf, path = session()
    write(path, "theirs\n")
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "mine" })
    local inside, saving = 0, false
    vim.notify = function(message)
      notices[#notices + 1] = message
      if saving then
        inside = inside + 1
        error("notify failed")
      end
    end
    saving = true
    local ok, err = pcall(call, function() state.persist(buf) end)
    saving = false
    assert(ok, err)
    assert.equals(0, inside)
    assert.matches("changed in another process", vim.b[buf].straps_save_error, 1, true)
    assert.equals(1, noticed("not saved"))
    assert.equals("theirs\n", read(path))
  end)
end

it("reads the lines of a changed part again, and no others, after its own write", function()
  local buf = session()
  state.append(buf, "assistant", nil, ("line\n"):rep(5000))
  local get_lines, rows = vim.api.nvim_buf_get_lines, 0
  vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "tail" })
  vim.api.nvim_buf_get_lines = function(...)
    local lines = get_lines(...)
    rows = rows + #lines
    return lines
  end
  state.note_saved(buf)
  vim.api.nvim_buf_get_lines = get_lines
  assert.is_true(rows > 0 and rows <= 512, rows .. " lines read")
end)

local function editor(args)
  local home = vim.fn.tempname()
  vim.fn.mkdir(home, "p")
  return vim.list_extend({ vim.v.progpath, "-u", "NONE", "-i", "NONE", "--cmd", "set noswapfile rtp^=" .. vim.fn.fnameescape(root) }, args),
    { PATH = os.getenv("PATH"), HOME = home, TERM = "xterm-256color", LANG = "C.UTF-8", VIMRUNTIME = vim.env.VIMRUNTIME }, home
end

it("saves a transcript whose ftplugin is the first to load straps", function()
  local path = vim.fn.tempname() .. ".straps"
  write(path, "%%[straps:system]%%\ns\n\n%%[straps:user]%%\ncaf\233\n")
  local args, env = editor({ "--headless", "-c", "filetype plugin on", "-c", "edit " .. vim.fn.fnameescape(path),
    "-c", "lua assert(package.loaded['straps.state'], 'the ftplugin did not load straps')",
    "-c", "lua require('straps.state').append(0, 'user', nil, 'arrow →')",
    "-c", "lua io.stdout:write(vim.b.straps_save_error or 'saved')", "-c", "qa!" })
  local result = vim.system(args, { env = env, clear_env = true, timeout = 10000 }):wait()
  assert.equals("saved", result.stdout, result.stderr)
  assert.matches("café", read(path), 1, true)
  assert.matches("arrow →", read(path), 1, true)
end)

for name, case in pairs({
  ["dd"] = { "4Gdd", { "c1", "c2" }, { "x", "y" } },
  ["J"] = { "3GJ", { "c1", "c2 " }, { "x", "y" } },
  ["an insert-mode <BS> at the start of the draft"] = { "5G0i<BS>new<Esc>", { "c1", "c2" }, { "newx", "y" } },
  ["typing on the marker line"] = { "4GAword<Esc>", { "c1", "c2" }, { "word", "x", "y" } },
  ["cc and typing"] = { "4Gccword<Esc>", { "c1", "c2" }, { "word", "x", "y" } },
  ["a visual deletion across the marker"] = { "3GVjjd", { "c1" }, { "y" } },
  ["A, <BS> and typing with pauses"] = { "4GA<BS>|<BS>|hello|<Esc>", { "c1", "c2" }, { "%%[straps:draft]hello", "x", "y" } },
  ["A, <C-u> and typing with a pause"] = { "4GA<C-u>|hello<Esc>", { "c1", "c2" }, { "hello", "x", "y" } },
  ["cc and typing with a pause"] = { "4Gcc|word|<Esc>", { "c1", "c2" }, { "word", "x", "y" } },
  ["cc and two typed lines"] = { "4Gccword<CR>two<Esc>", { "c1", "c2" }, { "word", "two", "x", "y" } },
  ["two lines typed after the marker"] = { "4GAone<CR>two<Esc>", { "c1", "c2" }, { "one", "two", "x", "y" } },
  ["cc and a later edit without a pause"] = { "4Gccword<Esc>jx", { "c1", "c2" }, { "word", "", "y" }, 2 },
  ["x on the marker"] = { "4Gx", { "c1", "c2" }, { "x", "y" } },
  ["a typed word whose letters occur in the marker"] = { "4Gccstart<Esc>", { "c1", "c2" }, { "start", "x", "y" } },
  ["dG on the marker and new text"] = { "4GdG|inew<Esc>", { "c1", "c2" }, { "new" }, 2 },
}) do
  it("restores the marker for typed keys after " .. name .. ", and u brings back the old text", function()
    local args, env, home = editor({ "--headless", "--embed" })
    local channel = vim.fn.jobstart(args, { rpc = true, env = env, clear_env = true })
    local function lua(code, ...) return vim.rpcrequest(channel, "nvim_exec_lua", code, { ... }) end
    lua([[require("straps").setup({ session_dir = ... .. "/s", render = false, terminal_status = false })
      vim.o.backspace = "indent,eol,start"
      _G.state = require("straps.state")
      _G.buf = _G.state.new_session()
      vim.api.nvim_set_current_buf(_G.buf)]], home)
    lua([[vim.api.nvim_buf_set_lines(_G.buf, 0, -1, false, { "%%[straps:user]%%", "c1", "c2", "%%[straps:draft]%%", "x", "y" })
      _G.state.reset_draft(_G.buf)
      vim.cmd("let &l:undolevels = &l:undolevels")]])
    local function press(keys)
      for part in keys:gmatch("[^|]+") do
        vim.rpcrequest(channel, "nvim_input", part)
        vim.wait(40)
      end
    end
    local function shown()
      return { lua("return vim.api.nvim_buf_get_lines(_G.buf, 1, -1, false)"), lua("return _G.state.draft_row(_G.buf) or -1") }
    end
    press(case[1])
    assert.same({ joined(case[2], case[3]), #case[2] + 1 }, shown())
    press(("u"):rep(case[4] or 1))
    assert.same({ joined({ "c1", "c2" }, { "x", "y" }), 3 }, shown())
    vim.fn.jobstop(channel)
  end)
end


local function terminal(columns)
  local args, env, home = editor({ "--cmd", ("set columns=%d lines=20"):format(columns), "--listen", vim.fn.tempname() })
  local socket = args[#args]
  local screen = vim.api.nvim_create_buf(false, true)
  local window = vim.api.nvim_open_win(screen, false,
    { relative = "editor", row = 0, col = 0, width = columns, height = 20, style = "minimal" })
  local job
  vim.api.nvim_buf_call(screen, function()
    job = vim.fn.jobstart(args, { term = true, env = env, clear_env = true, width = columns, height = 20 })
  end)
  assert(vim.wait(5000, function() return vim.uv.fs_stat(socket) ~= nil end, 10), "the editor did not start")
  local channel = vim.fn.sockconnect("pipe", socket, { rpc = true })
  local function entered() return vim.rpcrequest(channel, "nvim_eval", "v:vim_did_enter") == 1 end
  assert(vim.wait(5000, entered, 10), "the editor did not start")
  vim.rpcrequest(channel, "nvim_exec_lua",
    [[require("straps").setup({ session_dir = ... .. "/s", render = false, terminal_status = false })]], { home })
  local function text() return table.concat(vim.api.nvim_buf_get_lines(screen, 0, -1, false), "\n") end
  return channel, function(notice)
    local shown = vim.wait(3000, function() return text():find(notice, 1, true) ~= nil end, 20)
    vim.wait(100)
    local last = text()
    local mode = vim.rpcrequest(channel, "nvim_get_mode")
    local blocked = mode.blocking or mode.mode:find("^r") ~= nil
    vim.fn.jobstop(job)
    vim.api.nvim_win_close(window, true)
    assert.is_true(shown, last)
    assert.is_false(blocked, last)
  end
end

for columns, notice in pairs({ [80] = "straps: not saved. :w! keeps this buffer's text; :e! loads the file",
  [170] = "is not saved: the file changed in another process. :w! keeps this buffer's text; :e! loads the file" }) do
  it(("shows on a screen of %d columns that a transcript is not saved, and asks for no key"):format(columns), function()
    local channel, assert_shown = terminal(columns)
    local path = vim.rpcrequest(channel, "nvim_exec_lua", [[
      _G.buf = require("straps.state").new_session()
      vim.api.nvim_set_current_buf(_G.buf)
      return vim.api.nvim_buf_get_name(_G.buf)]], {})
    write(path, read(path) .. "theirs\n")
    vim.rpcnotify(channel, "nvim_exec_lua", [[require("straps.state").append(_G.buf, "user", nil, "mine")]], {})
    assert_shown(notice)
  end)
end

for columns, notice in pairs({ [80] = "straps: read invalid UTF-8 as Latin-1; the next save writes UTF-8",
  [170] = "holds bytes that are not UTF-8; Straps read each one as Latin-1, and the next save writes UTF-8" }) do
  for name, command in pairs({ [":edit"] = "edit %s", [":silent edit"] = "silent edit %s", [":StrapsResume"] = "StrapsResume %s",
    open_session_file = "lua vim.api.nvim_set_current_buf(require('straps.state').open_session_file('%s'))" }) do
    it(("shows on a screen of %d columns that %s read Latin-1, and asks for no key"):format(columns, name), function()
      local channel, assert_shown = terminal(columns)
      local path = vim.fn.tempname() .. "-20261224-120000-1.straps"
      write(path, "%%[straps:system]%%\ns\n\n%%[straps:user]%%\ncaf\233\n")
      vim.rpcrequest(channel, "nvim_command", "runtime plugin/straps.lua")
      vim.rpcnotify(channel, "nvim_input", ":" .. command:format(path) .. "\r")
      assert_shown(notice)
    end)
  end
end

for columns, notice in pairs({ [80] = "straps: no saved provider; using the global one (:StrapsProvider)",
  [170] = "has no saved provider; it will use the global provider (pick one with :StrapsProvider)" }) do
  it(("shows on a screen of %d columns that a resumed transcript has no saved provider, and asks for no key"):format(columns), function()
    local channel, assert_shown = terminal(columns)
    local path = vim.fn.tempname() .. "-20261224-120000-1.straps"
    write(path, "%%[straps:system]%%\ns\n\n%%[straps:user]%%\nhi\n\n%%[straps:assistant]%%\nhello\n")
    vim.rpcrequest(channel, "nvim_command", "runtime plugin/straps.lua")
    vim.rpcnotify(channel, "nvim_input", (":StrapsResume %s\r"):format(path))
    assert_shown(notice)
  end)
end

it("reads UTF-8 whatever fileencodings holds, then restores fileencodings and modelines", function()
  local buf, path = session()
  type_text(buf, "résumé →")
  vim.cmd("bwipeout! " .. buf)
  local encodings, modelines = vim.go.fileencodings, vim.o.modelines
  vim.go.fileencodings, vim.o.modelines = "ucs-bom,latin1", 3
  buf = state.open_session_file(path)
  local after = { vim.go.fileencodings, vim.o.modelines }
  vim.go.fileencodings, vim.o.modelines = encodings, modelines
  assert.same({ "ucs-bom,latin1", 3 }, after)
  assert.matches("résumé →", table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"), 1, true)
end)

it("rereads as UTF-8 a transcript that is already loaded as latin1", function()
  local buf, path = session()
  type_text(buf, "résumé →")
  vim.cmd("bwipeout! " .. buf)
  vim.cmd("noautocmd edit ++enc=latin1 " .. vim.fn.fnameescape(path))
  buf = vim.api.nvim_get_current_buf()
  assert.equals("latin1", vim.bo[buf].fileencoding)
  assert.equals(buf, state.open_session_file(path))
  assert.equals("utf-8", vim.bo[buf].fileencoding)
  assert.is_false(vim.bo[buf].modified)
  type_text(buf, " more")
  assert.matches("résumé → more", read(path), 1, true)
  vim.cmd.enew()
end)

local function assert_reads_utf8(buf, path)
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  assert.equals("utf-8", vim.bo[buf].fileencoding)
  assert.is_false(vim.bo[buf].readonly)
  assert.matches("café résumé", text, 1, true)
  assert.equals(1, noticed("Latin-1"))
  state.append(buf, "user", nil, "arrow →")
  assert.is_nil(vim.b[buf].straps_save_error)
  assert.matches("café résumé", read(path), 1, true)
  assert.matches("arrow →", read(path), 1, true)
end

local encoded_loads = {
  [":e!"] = function(buf) vim.api.nvim_buf_call(buf, function() vim.cmd("silent edit!") end) end,
  autoread = function(buf) vim.cmd("silent! checktime " .. buf) end,
  [":edit after a wipe"] = function(buf, path)
    vim.cmd("bwipeout! " .. buf)
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    return vim.api.nvim_get_current_buf()
  end,
  ["fn.reconcile_buf after a conflict"] = function(buf)
    vim.bo[buf].modified = true
    registry.call("fn.reconcile_buf", buf)
    vim.bo[buf].modified = false
    assert.equals("reloaded", registry.call("fn.reconcile_buf", buf))
  end,
}
for name, load in pairs(encoded_loads) do
  it("reads an invalid byte as UTF-8 through " .. name, function()
    require("straps.tools").register()
    local buf, path = session()
    write(path, read(path) .. "caf\233 résumé\n")
    buf = load(buf, path) or buf
    assert_reads_utf8(buf, path)
    vim.cmd.enew()
  end)
end

it("keeps the save state right after :e! during a run", function()
  tool_then_text("done")
  local buf, path = session()
  start(buf, "question")
  assert(vim.wait(5000, function() return _G.release ~= nil end, 5))
  local function change(text)
    write(path, read(path) .. text .. "\n")
    state.append(buf, "user", nil, "[straps] mine")
    assert.is_truthy(vim.b[buf].straps_save_error)
  end
  change("first")
  vim.api.nvim_buf_call(buf, function() vim.cmd("silent edit!") end)
  assert.is_nil(vim.b[buf].straps_save_error)
  assert.is_nil(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):find("[straps] mine", 1, true))
  vim.wait(20)
  change("second")
  assert.equals(2, noticed("not saved"))
  vim.cmd("silent! edit!")
  _G.release()
  finish(buf)
end)

for name, reopen in pairs({ bdelete = "bdelete! ", bunload = "bunload! " }) do
  it("keeps streamed text when :" .. name .. " and :edit run in one command", function()
    _G.answer = function(_, ctx)
      ctx.emit({ type = "text_delta", text = "streamed before" })
      ctx.await(function(resolve) _G.release = resolve end)
      return text_reply("streamed before")
    end
    local buf, path = session()
    for _, current in ipairs({ false, true }) do
      _G.release = nil
      start(buf, "question")
      if current then vim.api.nvim_set_current_buf(buf) end
      assert(vim.wait(5000, function() return _G.release ~= nil and vim.bo[buf].modified end, 5))
      vim.wait(50)
      vim.cmd(reopen .. buf .. " | edit " .. vim.fn.fnameescape(path))
      local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
      assert.equals(current and 2 or 1, select(2, text:gsub("streamed before", "")))
      _G.release()
      finish(buf)
      vim.cmd.enew()
    end
    assert_whole(path)
  end)
end

it("writes the transcript again when its file is removed while the buffer is unloaded", function()
  for _, reopen in ipairs({ false, true }) do
    tool_then_text("done")
    _G.release = nil
    local buf, path = session()
    type_text(buf, "question")
    assert(loop.start(buf))
    assert(vim.wait(5000, function() return _G.release ~= nil end, 5))
    state.persist(buf)
    vim.cmd("bdelete! " .. buf)
    vim.wait(20)
    os.remove(path)
    if reopen then vim.cmd("edit " .. vim.fn.fnameescape(path)) end
    _G.release()
    finish(buf)
    assert.matches("question", read(path), 1, true)
    assert_whole(path)
    vim.cmd.enew()
  end
end)

it("saves after only the file's modification time changed", function()
  local buf, path = session()
  type_text(buf, "mine")
  vim.uv.fs_utime(path, 1000, 1000)
  type_text(buf, " later")
  assert.is_nil(vim.b[buf].straps_save_error)
  state.append_text(buf, " unsaved")
  vim.uv.fs_utime(path, 2000, 2000)
  state.persist(buf)
  assert.is_nil(vim.b[buf].straps_save_error)
  assert.matches("mine later unsaved", read(path), 1, true)
end)

it("keeps streamed text when bufload() reopens the buffer in the tick that unloaded it", function()
  _G.answer = function(_, ctx)
    ctx.emit({ type = "text_delta", text = "streamed before" })
    ctx.await(function(resolve) _G.release = resolve end)
    return text_reply("streamed before")
  end
  local buf, path = session()
  start(buf, "question")
  assert(vim.wait(5000, function() return _G.release ~= nil end, 5))
  vim.wait(50)
  vim.cmd("bdelete! " .. buf)
  vim.fn.bufload(buf)
  assert.matches("streamed before", table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"), 1, true)
  _G.release()
  finish(buf)
  assert_whole(path)
end)

it("reports a conflict after noautoread kept the buffer's old text", function()
  local buf, path = session()
  type_text(buf, "mine")
  local autoread = vim.o.autoread
  vim.o.autoread = false
  write(path, read(path) .. "theirs\n")
  vim.cmd("silent! checktime " .. buf)
  vim.o.autoread = autoread
  type_text(buf, " later")
  assert.matches("changed in another process", vim.b[buf].straps_save_error, 1, true)
  assert.matches("theirs", read(path), 1, true)
end)

it("saves the current buffer when a writer gets buffer 0", function()
  local buf, path = session()
  vim.api.nvim_set_current_buf(buf)
  state.append_text(buf, "unsaved")
  state.add_to_trailing_user(0, "added")
  assert.is_nil(vim.b[buf].straps_save_error)
  assert.matches("unsaved\n\nadded", read(path), 1, true)
  vim.cmd.enew()
end)

it("saves after a write that fires no autocommand", function()
  local buf, path = session()
  state.append_text(buf, "mine")
  vim.api.nvim_buf_call(buf, function() vim.cmd("silent noautocmd write") end)
  type_text(buf, " later")
  assert.is_nil(vim.b[buf].straps_save_error)
  assert.matches("mine later", read(path), 1, true)
end)

it("saves without a question when it did not see the load and only the modification time changed", function()
  local path = vim.fn.tempname() .. ".txt"
  write(path, "%%[straps:user]%%\nold\n")
  vim.cmd("noautocmd edit " .. vim.fn.fnameescape(path))
  local buf = vim.api.nvim_get_current_buf()
  vim.uv.fs_utime(path, 1000, 1000)
  vim.bo[buf].modified = true
  state.persist(buf)
  assert.is_nil(vim.b[buf].straps_save_error)
  assert.is_false(vim.bo[buf].modified)
  vim.cmd.enew()
end)

it("does not overwrite or prompt when it did not see the buffer load a file that changed", function()
  local path = vim.fn.tempname() .. ".txt"
  write(path, "%%[straps:user]%%\nold\n")
  vim.cmd("noautocmd edit " .. vim.fn.fnameescape(path))
  local buf = vim.api.nvim_get_current_buf()
  write(path, "theirs\n")
  type_text(buf, "mine")
  assert.matches("did not see this buffer load its file", vim.b[buf].straps_save_error, 1, true)
  assert.equals("theirs\n", read(path))
  vim.cmd.enew()
end)

local function stream(pieces, finish_reply)
  _G.answer = function(_, ctx)
    for _, piece in ipairs(pieces) do
      ctx.emit({ type = "text_delta", text = piece })
      ctx.await(function(resolve) vim.defer_fn(resolve, 20) end)
    end
    return finish_reply(ctx)
  end
  local buf, path = session()
  start(buf, "question")
  return buf, path
end

local function streamed_text(path)
  return (read(path):match("%%%%%[straps:assistant_message%]%%%%\n(.-)\n\n%%%%"))
end

it("joins a character split across stream flushes", function()
  local whole = "café → 😀 end"
  local pieces = {}
  for i = 1, #whole do pieces[i] = whole:sub(i, i) end
  local buf, path = stream(pieces, function() return text_reply(whole) end)
  finish(buf)
  assert.equals(whole, streamed_text(path))
end)

it("joins a split character that a tool emits and keeps one that never completes", function()
  define("tool.emit", "tool", [[return function(_, ctx)
    for _, piece in ipairs({ "from tool caf\195", "\169 end\195" }) do
      ctx.emit({ type = "text_delta", text = piece })
      ctx.await(function(resolve) vim.defer_fn(resolve, 20) end)
    end
    return "ok"
  end]])
  _G.answer = function()
    return { stop_reason = "tool_use", content = { { type = "tool_use", id = "t1", name = "emit", input = {} } } }
  end
  local buf, path = session()
  start(buf, "question")
  finish(buf)
  assert.matches("from tool café end", read(path), 1, true)
  assert.equals(1, select(2, read(path):gsub("\239\191\189", "")))
end)

it("completes a character that the stream cut off from the final answer", function()
  local buf, path = stream({ "caf\195" }, function() return text_reply("café") end)
  finish(buf)
  assert.equals("café", streamed_text(path))
end)

it("scrubs a character that the stream never completes, and keeps the text around it", function()
  local buf, path = stream({ "a\195", "b\255c\240\159" }, function() return text_reply("a\195b\255c\240\159") end)
  finish(buf)
  assert.equals("a\239\191\189b\239\191\189c\239\191\189\239\191\189", streamed_text(path))
end)

it("replaces a held character when the provider fails", function()
  local buf, path = stream({ "caf\195" }, function() error("HTTP 529", 0) end)
  finish(buf)
  assert.equals("caf\239\191\189", streamed_text(path))
end)

it("discards a held character when the user stops the run", function()
  local buf, path = stream({ "caf\195" }, function(ctx) loop.stop(ctx.bufnr); return text_reply("a\195") end)
  finish(buf)
  assert.equals("caf", streamed_text(path))
end)

it("holds an incomplete character only while it can complete", function()
  assert.same({ "a", "\195" }, { state.utf8_split("a\195") })
  assert.same({ "a", "\240\159\152" }, { state.utf8_split("a\240\159\152") })
  assert.same({ "a\240\128", "" }, { state.utf8_split("a\240\128") })
  assert.same({ "a\237\160", "" }, { state.utf8_split("a\237\160") })
  assert.same({ "a\128", "" }, { state.utf8_split("a\128") })
  assert.same({ "é", "" }, { state.utf8_split("é") })
  assert.same({ "", "" }, { state.utf8_split("") })
end)

it("stores a submission with invalid bytes so that its digest matches", function()
  local buf, path = session()
  local provenance = require("straps.provenance")
  provenance.append(buf, "caf\233 one")
  assert.equals("caf\239\191\189 one", provenance.get(buf).latest)
  vim.cmd("bunload! " .. buf)
  provenance.append(buf, "two")
  assert.equals("two", provenance.get(buf).latest)
  assert_whole(path)
end)

it("does not overwrite a file another process changed, and :w! saves the buffer's text", function()
  local buf, path = session()
  type_text(buf, "mine")
  write(path, "theirs\n")
  type_text(buf, " again")
  type_text(buf, " and again")
  assert.equals("theirs\n", read(path))
  assert.matches("changed in another process", vim.b[buf].straps_save_error, 1, true)
  assert.equals(1, noticed("not saved"))
  assert.equals(1, noticed(":w! keeps this buffer's text; :e! loads the file"))
  vim.api.nvim_buf_call(buf, function() vim.cmd("silent write!") end)
  assert.is_nil(vim.b[buf].straps_save_error)
  assert.matches("mine again and again", read(path), 1, true)
  type_text(buf, " later")
  assert.matches("and again later", read(path), 1, true)
end)

it("does not put back text that another process deleted from the file", function()
  local buf, path = session()
  local before = read(path)
  type_text(buf, "mine")
  write(path, before)
  type_text(buf, " later")
  assert.matches("changed in another process", vim.b[buf].straps_save_error, 1, true)
  assert.equals(before, read(path))
end)

it("saves after a compaction wrote the file", function()
  local buf, path = session()
  type_text(buf, "mine")
  state.append(buf, "user", nil, "compacted")
  local on_disk = read(path)
  assert(require("straps.context_management").persist_checked(buf, on_disk))
  type_text(buf, " later")
  assert.is_nil(vim.b[buf].straps_save_error)
  assert.matches("compacted", read(path), 1, true)
  assert.matches(" later", read(path), 1, true)
end)

it("refuses a context transaction after another process changed the file", function()
  local buf, path = session()
  local management = require("straps.context_management")
  type_text(buf, "mine")
  local theirs = read(path) .. "theirs\n"
  write(path, theirs)
  type_text(buf, " later")
  local saved, reason, status = management.persist_checked(buf, theirs)
  assert.is_nil(saved)
  assert.matches("changed in another process", reason, 1, true)
  assert.equals("unchanged", status)
  assert.is_nil(management.transaction_status(buf))
  assert.equals(theirs, read(path))
end)

it("saves a context transaction without a question after a changed modification time was ignored", function()
  local buf, path = session()
  type_text(buf, "mine")
  state.append_text(buf, " unsaved")
  vim.uv.fs_utime(path, 1000, 1000)
  vim.api.nvim_create_autocmd("FileChangedShell", { buffer = buf, once = true, callback = function() vim.v.fcs_choice = "" end })
  vim.cmd("silent checktime " .. buf)
  assert(require("straps.context_management").persist_checked(buf, read(path)))
  assert.matches("mine unsaved", read(path), 1, true)
end)

it("does not overwrite a draft another process wrote", function()
  local buf, path = session()
  type_text(buf, "mine")
  local theirs = read(path) .. "%%[straps:draft]%%\ntheir draft\n"
  write(path, theirs)
  type_text(buf, " later")
  assert.matches("changed in another process", vim.b[buf].straps_save_error, 1, true)
  assert.equals(theirs, read(path))
end)

it("saves again after :e! loads the other process's text", function()
  local buf, path = session()
  type_text(buf, "mine")
  write(path, "%%[straps:system]%%\ntheirs\n\n%%[straps:user]%%\n")
  type_text(buf, " lost")
  assert.is_truthy(vim.b[buf].straps_save_error)
  vim.api.nvim_buf_call(buf, function() vim.cmd("silent edit!") end)
  assert.is_nil(vim.b[buf].straps_save_error)
  state.append(buf, "user", nil, "new text")
  assert.matches("theirs", read(path), 1, true)
  assert.matches("new text", read(path), 1, true)
end)

it("reports a write that fails once and clears the report when a write succeeds", function()
  local buf, path = session()
  vim.uv.fs_chmod(path, 256)
  vim.bo[buf].readonly = true
  type_text(buf, "unsaved one")
  type_text(buf, " two")
  assert.matches("E45", vim.b[buf].straps_save_error, 1, true)
  assert.equals(1, noticed("not saved"))
  assert.is_nil(read(path):find("unsaved one", 1, true))
  vim.uv.fs_chmod(path, 420)
  vim.bo[buf].readonly = false
  type_text(buf, " three")
  assert.is_nil(vim.b[buf].straps_save_error)
  assert.matches("unsaved one two three", read(path), 1, true)
end)

it("reports a session directory it cannot write", function()
  local buf, path = session()
  local dir = vim.fs.dirname(path)
  vim.uv.fs_unlink(path)
  vim.uv.fs_chmod(dir, 320)
  local ok, err = pcall(type_text, buf, "kept in the buffer")
  local reason = vim.b[buf].straps_save_error
  vim.uv.fs_chmod(dir, 448)
  assert(ok, err)
  assert.is_truthy(reason)
  assert.equals(1, noticed("not saved"))
  vim.api.nvim_buf_call(buf, function() vim.cmd("silent write!") end)
  assert.is_nil(vim.b[buf].straps_save_error)
  assert.matches("kept in the buffer", read(path), 1, true)
end)
