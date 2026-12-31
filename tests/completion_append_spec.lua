-- tests/completion_append_spec.lua — transcript writes while the user completes a word in the draft.
-- Run from the repo root: busted tests/completion_append_spec.lua

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local job

local function lua(code, ...) return vim.rpcrequest(job, "nvim_exec_lua", code, { ... }) end

local function settle()
  for _ = 1, 3 do lua("return 1") end
end

local function press(keys)
  vim.rpcrequest(job, "nvim_input", keys)
  settle()
end

local function start(opts)
  opts = opts or {}
  job = vim.fn.jobstart({ vim.env.NVIM_PROG or vim.v.progpath, "--embed", "--headless", "-u", "NONE", "-i", "NONE", "-n" }, { rpc = true })
  assert(job > 0, "child Neovim did not start")
  lua([[
    local root, completeopt, words = ...
    vim.o.columns, vim.o.lines = 120, 40
    vim.opt.rtp:prepend(root)
    vim.cmd("filetype plugin on")
    require("straps").setup({ session_dir = vim.fn.tempname(), terminal_status = false })
    vim.cmd.runtime("plugin/straps.lua")
    assert(debug.getinfo(require("straps.state").append, "S").source == "@" .. root .. "/lua/straps/state.lua")
    if completeopt then vim.o.completeopt = completeopt end
    api, state, ui = vim.api, require("straps.state"), require("straps.ui")
    buf = state.new_session()
    ui.show_session(buf, "none")
    state.append(buf, "user", nil, "question")
    state.open_draft(buf)
    function _G.Words(findstart, base)
      local before = api.nvim_get_current_line():sub(1, api.nvim_win_get_cursor(0)[2])
      if findstart == 1 then return #before - #before:match("%a*$") end
      return vim.tbl_filter(function(word) return vim.startswith(word, base) end, words)
    end
    vim.o.completefunc = "v:lua.Words"
    function tool(id)
      state.append(buf, "tool_use", { name = id, id = id }, "{}")
      state.append(buf, "tool_result", { id = id }, "r1\nr2")
    end
    function tools()
      local found = {}
      for _, line in ipairs(api.nvim_buf_get_lines(buf, 0, -1, false)) do
        local id = line:match('^%%%%%[straps:tool_use%]%%%% .*"id":"(%w+)"')
        if id then found[#found + 1] = id end
      end
      return table.concat(found, " ")
    end
    function draft() return state.draft_row(buf) and state.draft_text(buf) or "no marker" end
    function completing() return vim.fn.complete_info({ "mode" }).mode end
    function matches() return #vim.fn.complete_info({ "items" }).items end
    empty = state.transcript_lines(buf)
    api.nvim_win_set_cursor(0, { api.nvim_buf_line_count(buf), 0 })
  ]], root, opts.completeopt, opts.words or { "alpha", "alps", "also" })
  if opts.idle then return end
  press("ix al<C-x><C-u>")
  assert.are.equal("function", lua("return completing()"))
end

local function restart()
  press("<Esc>")
  lua("state.replace_transcript(buf, empty); state.clear_draft(buf); api.nvim_win_set_cursor(0, { api.nvim_buf_line_count(buf), 0 })")
  press("ix al<C-x><C-u>")
  assert.are.equal("function", lua("return completing()"))
  assert.are.equal("", lua("return tools()"))
end

after_each(function()
  if job then vim.fn.jobstop(job) end
  job = nil
end)

local function text() return lua("return draft()") end

local AFTER = {
  ["<C-n>"] = "", ["<C-p>"] = "", ["<C-e>"] = "", ["<Esc>"] = "", ["l"] = "l", ["<Space>"] = " ", ["<CR>"] = "\n",
}
local SETTINGS = {
  { name = "the default completeopt", kept = "x alpha" },
  { name = "one match", kept = "x alpha", words = { "alpha" } },
  { name = "noinsert", kept = "x al", completeopt = "menuone,noinsert" },
  { name = "noselect", kept = "x al", completeopt = "menuone,noselect" },
}

for _, setting in ipairs(SETTINGS) do
  it("keeps the transcript for each key after an append with " .. setting.name, function()
    start(setting)
    for key, added in pairs(AFTER) do
      for _, count in ipairs({ 1, 2 }) do
        restart()
        for n = 1, count do
          lua("tool('t' .. ...)", n)
          settle()
        end
        press(key)
        assert.are.equal(count == 1 and "t1" or "t1 t2", lua("return tools()"), key)
        assert.are.equal(setting.kept .. added, text(), key)
      end
    end
  end)
end

it("keeps the transcript when <BS> follows an append", function()
  start()
  lua("tool('t1')")
  settle()
  press("<BS>")
  assert.are.equal("t1", lua("return tools()"))
  assert.are.equal("x alph", text())
end)

it("keeps the transcript when <C-y> follows an append", function()
  start({ completeopt = "menuone,noselect" })
  lua("tool('t1')")
  settle()
  press("<C-y>")
  assert.are.equal("t1", lua("return tools()"))
  assert.are.equal("x al", text():sub(1, 4))
end)

it("ends the completion before a key queued in the append's turn", function()
  for _, send in ipairs({ "api.nvim_input('<C-n>')", "api.nvim_feedkeys(vim.keycode('<C-n>'), 't', false)" }) do
    start()
    lua("tool('t1'); " .. send)
    settle()
    assert.are.equal("t1", lua("return tools()"), send)
    assert.are.equal("x alpha", text(), send)
    vim.fn.jobstop(job)
  end
end)

it("ends the completion for a direct write above the draft", function()
  start()
  lua([[local row = state.draft_row(buf); api.nvim_buf_set_lines(buf, row, row, false, { "one", "two" }); api.nvim_input('<C-n>')]])
  settle()
  assert.are.equal("x alpha", text())
  assert.are.same({ "one", "two" }, lua("local row = state.draft_row(buf); return api.nvim_buf_get_lines(buf, row - 2, row, false)"))
end)

it("ends the completion when lines go in directly above the draft text", function()
  start()
  lua("state.prepend_draft(buf, 'queued'); api.nvim_input('<C-n>')")
  settle()
  assert.are.equal("queued\n\nx alpha", text())
end)

it("ends the completion when prepend_draft replaces a blank draft", function()
  start({ idle = true, completeopt = "menuone,noselect" })
  press("i<C-x><C-u>")
  assert.are.equal(3, lua("return matches()"))
  lua("state.prepend_draft(buf, 'one\\ntwo'); api.nvim_input('<C-n>')")
  settle()
  assert.are.equal("one\ntwo", text())
end)

it("keeps a streamed line", function()
  start()
  lua("state.append(buf, 'assistant', nil, 'one'); state.append_text(buf, '\\ntwo', true)")
  settle()
  press("<C-n>")
  assert.are.equal("x alpha", text())
  assert.is_truthy(lua("return table.concat(state.transcript_lines(buf), '\\n'):find('one\\ntwo', 1, true)"))
end)

it("keeps the transcript when replace_transcript changes its length", function()
  for _, change in ipairs({ "vim.list_extend(lines, { 'a', 'b', 'c' })", "table.remove(lines); table.remove(lines)" }) do
    start()
    local expected = lua("local lines = state.transcript_lines(buf); " .. change .. "; state.replace_transcript(buf, lines); return state.transcript_lines(buf)")
    settle()
    press("<C-n>")
    assert.are.same(expected, lua("return state.transcript_lines(buf)"), change)
    assert.are.equal("x alpha", text(), change)
    vim.fn.jobstop(job)
  end
end)

it("leaves a <C-x> that waits for its second key alone", function()
  start()
  press("<C-e><C-x>")
  lua("tool('t1')")
  settle()
  press("<C-u>")
  assert.are.equal("x alpha", text())
  assert.are.equal(3, lua("return matches()"))
  assert.are.equal("t1", lua("return tools()"))
end)

it("leaves the completion open when a write changes no line count", function()
  start()
  lua("state.append(buf, 'assistant', nil, 'one')")
  settle()
  press("<C-e> al<C-x><C-u>")
  lua("state.append_text(buf, ' more', true)")
  settle()
  assert.are.equal(3, lua("return matches()"))
end)

it("leaves a completion in another buffer open", function()
  start()
  press("<Esc>")
  lua("vim.cmd('vnew'); api.nvim_buf_set_lines(0, 0, -1, false, vim.fn['repeat']({ '' }, 5000)); vim.cmd('normal! G')")
  press("ix al<C-x><C-u>")
  lua("tool('t1')")
  settle()
  assert.are.equal(3, lua("return matches()"))
end)

it("leaves a popup open that the user opens after the append", function()
  start()
  lua("tool('t1'); api.nvim_input('<C-w>al<C-x><C-u>')")
  settle()
  assert.are.equal(3, lua("return matches()"))
  assert.are.equal("x alpha", text())
end)

it("ends the completion after a prompt that was open during the append", function()
  start()
  lua("vim.schedule(function() vim.fn.input('name: ') end)")
  settle()
  assert.are.equal("c", vim.rpcrequest(job, "nvim_get_mode").mode)
  lua("tool('t1')")
  settle()
  press("<CR>")
  press("<C-n>")
  assert.are.equal("t1", lua("return tools()"))
  assert.are.equal("x alpha", text())
end)

for name, write in pairs({
  append = "tool('t1')",
  prepend_draft = "state.prepend_draft(buf, 'queued')",
  replace_transcript = "local lines = state.transcript_lines(buf); vim.list_extend(lines, { 'a', 'b', 'c' }); state.replace_transcript(buf, lines)",
}) do
  it("keeps the text with preinsert after " .. name, function()
    start({ completeopt = "menu,menuone,preinsert" })
    lua("before = api.nvim_buf_line_count(buf)")
    lua(write .. "; written = api.nvim_buf_line_count(buf)")
    settle()
    assert.is_true(lua("return written > before"))
    assert.is_true(lua("return written == api.nvim_buf_line_count(buf)"))
    press("<C-n>")
    assert.is_true(lua("return written == api.nvim_buf_line_count(buf)"))
    assert.are.equal("x alpha", text():match("[^\n]*$"))
  end)
end

it("runs no CompleteDone handler while it ends the completion", function()
  start()
  lua("done = 0; api.nvim_create_autocmd('CompleteDone', { callback = function() done = done + 1 end })")
  lua("tool('t1')")
  settle()
  assert.are.equal(0, lua("return matches()"))
  assert.are.equal(0, lua("return done"))
end)

for _, case in ipairs({ {}, { fails = true }, { completeopt = "menu,menuone,preinsert" } }) do
  local fails = case.fails or false
  it("keeps the transcript after a rollover " .. (fails and "that rolls back" or "to a longer successor")
    .. (case.completeopt and " with preinsert" or ""), function()
    start(case)
    local expected = lua([[
      local fails = ...
      local store, tools_store = require("straps.rollover_store"), require("straps.session_tools")
      local lines = { "%%[straps:system]%%" }
      for n = 1, fails and 3 or api.nvim_buf_line_count(buf) + 50 do lines[#lines + 1] = "line " .. n end
      local before = state.transcript_lines(buf)
      local rebind = tools_store.rollover
      if fails then
        tools_store.rollover = function(...)
          rebind(...)
          return function() error("forced rollback") end
        end
      end
      state.persist(buf)
      local path, err = store.commit(buf, assert(store.capture(buf)), lines, function() return true end)
      tools_store.rollover = rebind
      if fails then assert(not path and err:find("forced rollback", 1, true), err) else assert(path, err) end
      return fails and before or lines
    ]], fails)
    settle()
    press("<C-n>")
    assert.are.same(expected, lua("return state.transcript_lines(buf)"))
    assert.are.equal("x alpha", text())
  end)
end

it("keeps the transcript with preinsert when a prompt was open during the append", function()
  start({ completeopt = "menu,menuone,preinsert" })
  lua("vim.schedule(function() vim.fn.input('name: ') end)")
  settle()
  assert.are.equal("c", vim.rpcrequest(job, "nvim_get_mode").mode)
  lua("tool('t1')")
  settle()
  press("<CR>")
  press("<C-n>")
  assert.are.equal("t1", lua("return tools()"))
  assert.are.equal("x alpha", text())
  assert.are.equal("menu,menuone,preinsert", lua("return vim.o.completeopt"))
  assert.are.equal("", lua("return api.nvim_get_option_value('completeopt', { scope = 'local', buf = buf })"))
end)

it("keeps the transcript with autocomplete and longest", function()
  start({ idle = true, completeopt = "menu,longest" })
  if lua("return vim.fn.exists('+autocomplete')") == 0 then return pending("this Neovim has no 'autocomplete'") end
  lua("state.append(buf, 'user', nil, 'alphabet alphabetical'); vim.o.autocomplete = true; vim.o.complete = '.'; api.nvim_win_set_cursor(0, { api.nvim_buf_line_count(buf), 0 })")
  press("ix alp")
  assert.are_not.equal("", lua("return completing()"))
  lua("tool('t1')")
  settle()
  press("<C-n>")
  assert.are.equal("t1", lua("return tools()"))
  assert.are.equal("x alphabet", text())
end)

for place, prepare in pairs({
  ["the draft"] = "",
  ["a transcript without a draft"] = "buf = api.nvim_create_buf(false, true); api.nvim_buf_set_lines(buf, 0, -1, false, { '%%[straps:user]%%', 'q' }); api.nvim_set_current_buf(buf); state.transcript_end(buf); assert(not state.draft_row(buf))",
  ["the transcript above the draft"] = "api.nvim_win_set_cursor(0, { state.draft_row(buf), 0 })",
}) do
  it("moves through items that contain a newline in " .. place, function()
    start({ idle = true, completeopt = "menuone,noselect", words = { "alpha\nbeta", "alps\nbet", "also" } })
    lua(prepare)
    press("ox al<C-x><C-u>")
    local row = lua("return api.nvim_win_get_cursor(0)[1] - 1")
    for _, expected in ipairs({ { "x alpha", "beta" }, { "x alps", "bet" }, { "x also" } }) do
      press("<C-n>")
      assert.are.same(expected, lua("return api.nvim_buf_get_lines(buf, ..., api.nvim_win_get_cursor(0)[1], false)", row))
    end
  end)
end

for name, write in pairs({
  ["a save handler waits in another buffer after the append"] = "tool('t1'); api.nvim_buf_call(other, function() vim.wait(60) end)",
  ["the append runs while another buffer is current"] = "api.nvim_buf_call(other, function() tool('t1') end)",
  ["another session gets an append in the same turn"] = "tool('t1'); api.nvim_buf_call(other, function() state.append(second, 'user', nil, 'q'); vim.wait(60) end)",
}) do
  it("keeps the transcript when " .. name, function()
    start()
    lua("other = api.nvim_create_buf(true, false); second = state.new_session()")
    assert.are.equal("function", lua("return completing()"))
    lua(write)
    settle()
    press("<C-n>")
    assert.are.equal("t1", lua("return tools()"))
    assert.are.equal("x alpha", text())
    press("l")
    assert.are.equal("x alphal", text())
  end)
end

it("keeps the successor of a rollover that runs while another buffer is current", function()
  start()
  local expected = lua([[
    local store = require("straps.rollover_store")
    local lines = state.transcript_lines(buf)
    for n = 1, 30 do vim.list_extend(lines, { "%%[straps:assistant]%%", "reply " .. n, "" }) end
    state.persist(buf)
    api.nvim_buf_call(api.nvim_create_buf(true, false), function()
      assert(store.commit(buf, assert(store.capture(buf)), lines, function() return true end))
    end)
    return lines
  ]])
  settle()
  press("<C-n>")
  assert.are.same(expected, lua("return state.transcript_lines(buf)"))
  assert.are.equal("x alpha", text())
end)
