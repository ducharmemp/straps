-- tests/insert_folds_spec.lua — transcript folds that change while the user is in Insert or Replace mode.
-- Run from the repo root: busted tests/insert_folds_spec.lua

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

local function mode() return vim.rpcrequest(job, "nvim_get_mode").mode end

local function start()
  job = vim.fn.jobstart({ vim.env.NVIM_PROG or vim.v.progpath, "--embed", "--headless", "-u", "NONE", "-i", "NONE", "-n" }, { rpc = true })
  assert(job > 0, "child Neovim did not start")
  lua([[
    local root = ...
    vim.o.columns, vim.o.lines, vim.o.hidden = 120, 40, true
    vim.opt.rtp:prepend(root)
    vim.cmd("filetype plugin on")
    require("straps").setup({ session_dir = vim.fn.tempname(), terminal_status = false })
    vim.cmd.runtime("plugin/straps.lua")
    assert(debug.getinfo(require("straps.ui").foldexpr, "S").source == "@" .. root .. "/lua/straps/ui.lua")
    api, state, ui = vim.api, require("straps.state"), require("straps.ui")
    buf = state.new_session()
    ui.show_session(buf, "none")
    win = api.nvim_get_current_win()
    function tool(id, count)
      state.append(buf, "tool_use", { name = id, id = id }, "{}")
      state.append(buf, "tool_result", { id = id }, ("r\n"):rep(count or 2))
    end
    function line(text)
      for l, value in ipairs(api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if value:find(text, 1, true) then return l end
      end
      error("no line " .. text)
    end
    function at(id) return line('"id":"' .. id .. '"') end
    function inside(w, f) return api.nvim_win_call(w or win, f) end
    function closed(id, w) return inside(w, function() return vim.fn.foldclosed(at(id) + 1) == at(id) end) end
    function fold_end(id) return inside(win, function() return vim.fn.foldclosedend(at(id)) end) end
    function row(w) vim.cmd("redraw") return inside(w, vim.fn.winline) end
    function cursor_line(w) return api.nvim_win_get_cursor(w or win)[1] - state.draft_row(buf) - 1 end
    function to_draft() api.nvim_win_set_cursor(win, { api.nvim_buf_line_count(buf), 0 }) end
    function shrink(count, offset)
      local lines = state.transcript_lines(buf)
      for _ = 1, count do table.remove(lines, #lines - offset) end
      state.replace_transcript(buf, lines)
    end
    function fail_updates() real_update = vim._foldupdate; vim._foldupdate = function() error("forced") end end
    function allow_updates() vim._foldupdate = real_update end
    state.append(buf, "user", nil, "first-question")
    for n = 1, 30 do state.append(buf, "assistant", nil, "reply " .. n .. "\nsecond line") end
    tool("before")
    state.append(buf, "assistant", nil, "between")
    state.open_draft(buf)
    to_draft()
    vim.cmd("redraw")
  ]], root)
  assert.is_true(lua("return closed('before')"))
end

before_each(start)
after_each(function()
  if job then vim.fn.jobstop(job) end
  job = nil
end)

local function is_closed(id, win) return lua("return closed(...)", id, win) end

for _, case in ipairs({ { "Insert", "i", "i" }, { "Replace", "R", "R" } }) do
  it("closes an appended block in " .. case[1], function()
    press(case[2] .. "text")
    lua("tool('new')")
    settle()
    assert.are.equal(case[3], mode())
    assert.is_true(is_closed("new"))
  end)

  it("keeps the text and the cursor column at the end of a line in " .. case[1], function()
    press(case[2] .. "hello")
    lua("tool('new')")
    settle()
    press("X")
    assert.are.equal("helloX", lua("return state.draft_text(buf)"))
  end)

  it("keeps the cursor column after an update that fails in " .. case[1], function()
    press(case[2] .. "hello")
    lua("fail_updates(); tool('new')")
    settle()
    press("X")
    assert.are.equal("helloX", lua("return state.draft_text(buf)"))
    lua("allow_updates()")
    assert.is_false(is_closed("new"))
    press("<Esc>")
    assert.is_true(is_closed("new"))
  end)
end

it("closes two blocks that arrive in one turn", function()
  press("itext")
  lua("tool('one'); state.append(buf, 'assistant', nil, 'prose-text'); tool('two')")
  settle()
  assert.is_true(is_closed("one"))
  assert.is_true(is_closed("two"))
  assert.are.equal(-1, lua("return vim.fn.foldclosed(line('prose-text'))"))
end)

it("keeps a fold open that the user opened", function()
  lua("vim.cmd(at('before') .. 'foldopen')")
  press("itext")
  lua("state.append(buf, 'assistant', nil, 'prose-text'); tool('new')")
  settle()
  assert.are.equal(1, lua("return vim.fn.foldlevel(at('new'))"))
  assert.is_false(is_closed("before"))
end)

it("closes the block in a session window that is not focused", function()
  lua("vim.cmd('vnew')")
  press("itext")
  lua("tool('new')")
  settle()
  assert.are.equal("i", mode())
  assert.is_true(is_closed("new"))
  assert.are.equal("text", lua("return api.nvim_get_current_line()"))
end)

for name, prepare in pairs({
  ["the bottom row"] = "vim.cmd('normal! zb')",
  ["the middle of the window"] = "vim.cmd('normal! zz')",
  ["the bottom row of an unfocused window"] = "vim.cmd('normal! zb'); vim.cmd('vnew')",
}) do
  it("keeps the draft in the lower half of the window after a long block, from " .. name, function()
    lua(prepare)
    press("itext")
    local before = lua("return row()")
    for n = 1, 3 do
      lua("tool('n' .. ..., 60)", n)
      settle()
      assert.is_true(is_closed("n" .. n))
      assert.is_true(lua("return row()") >= before, "the draft moved up")
    end
  end)
end

it("keeps the draft's row after a failed update and a later long block", function()
  lua("vim.cmd('normal! zb')")
  press("itext")
  local before = lua("return row()")
  lua("fail_updates(); tool('one', 60)")
  settle()
  lua("allow_updates(); tool('two', 60)")
  settle()
  assert.is_true(is_closed("one"))
  assert.is_true(is_closed("two"))
  assert.is_true(lua("return row()") >= before, "the draft moved up")
end)

it("keeps the draft's row when one turn appends a block and removes lines above it", function()
  lua("vim.cmd('normal! zb')")
  press("itext")
  local before = lua("return row()")
  lua("tool('new'); shrink(15, 60)")
  settle()
  assert.is_true(is_closed("new"))
  assert.is_true(lua("return row()") >= before, "the draft moved up")
end)

it("keeps every window's cursor in the draft when the transcript shrinks", function()
  lua("vim.cmd('split'); other = api.nvim_get_current_win(); vim.cmd('vnew')")
  lua("for _, w in ipairs({ win, other }) do api.nvim_win_set_cursor(w, { api.nvim_buf_line_count(buf), 0 }) end")
  press("itext")
  lua("shrink(20, 30)")
  settle()
  assert.are.equal(1, lua("return cursor_line(win)"))
  assert.are.equal(1, lua("return cursor_line(other)"))
end)

it("keeps a whole block folded when its first line is replaced", function()
  lua("tool('new', 5)")
  local last = lua("return fold_end('new')")
  press("itext")
  lua([[local lines = state.transcript_lines(buf); lines[at('new')] = lines[at('new')]:gsub('"name":"new"', '"name":"old"'); state.replace_transcript(buf, lines)]])
  settle()
  assert.are.equal(last, lua("return fold_end('new')"))
  press("<Esc>")
  assert.are.equal(last, lua("return fold_end('new')"))
end)

it("folds the rest of a block when a marker goes in above it", function()
  press("itext")
  lua([[local l = line('reply 30'); api.nvim_buf_set_lines(buf, l - 1, l - 1, false, { '%%[straps:tool_use]%% {"id":"new","name":"new"}' })]])
  settle()
  assert.is_true(is_closed("new"))
  assert.is_true(lua("return fold_end('new') >= line('reply 30') + 1"))
end)

it("folds a user block when its text becomes a notice", function()
  press("itext")
  lua("local l = line('first-question'); api.nvim_buf_set_lines(buf, l - 1, l, false, { '[straps] status' })")
  settle()
  assert.are.equal(lua("return line('[straps] status') - 1"), lua("return vim.fn.foldclosed(line('[straps] status'))"))
end)

it("reopens a fold over the cursor and keeps the cursor's row", function()
  lua([[local l = line('reply 30'); body = {}; for n = 1, 20 do body[n] = 'body ' .. n end; api.nvim_buf_set_lines(buf, l, l, false, body)
    api.nvim_win_set_cursor(win, { line('body 12'), 0 }); vim.cmd('normal! zz')]])
  press("iZ")
  local before = lua("return row()")
  lua([[local l = line('reply 30'); api.nvim_buf_set_lines(buf, l - 1, l - 1, false, { '%%[straps:tool_use]%% {"id":"new","name":"new"}' })]])
  settle()
  assert.are.equal(1, lua("return vim.fn.foldlevel('.')"))
  assert.are.equal(-1, lua("return vim.fn.foldclosed('.')"))
  assert.is_true(math.abs(lua("return row()") - before) <= 2, "the cursor's row moved")
  assert.are.equal("Zbody 12", lua("return api.nvim_get_current_line()"))
end)

for _, fails in ipairs({ false, true }) do
  it("folds the last block when draft lines go away " .. (fails and "after a failed update" or "in the same turn"), function()
    press("i" .. ("x<CR>"):rep(30))
    if fails then lua("fail_updates()") end
    lua("tool('one'); tool('two')")
    if fails then settle() end
    lua("state.clear_draft(buf)")
    settle()
    if fails then lua("allow_updates()") end
    press("<Esc>")
    assert.is_true(is_closed("one"))
    assert.is_true(is_closed("two"))
  end)
end

for _, hidden_mode in ipairs({ "Normal", "Insert" }) do
  it("folds a block that arrived in a hidden session in " .. hidden_mode .. " when Insert shows it", function()
    lua("vim.cmd('vnew'); other = api.nvim_create_buf(true, false); api.nvim_win_set_buf(win, other)")
    if hidden_mode == "Normal" then lua("tool('new')") end
    press("itext")
    if hidden_mode == "Insert" then lua("tool('new')") end
    settle()
    lua("api.nvim_win_set_buf(win, buf)")
    settle()
    assert.are.equal("i", mode())
    assert.is_true(is_closed("new"))
  end)
end

it("folds a session that Insert shows for the first time", function()
  lua("vim.cmd('vnew'); fresh = state.new_session(); buf = fresh; tool('new')")
  press("itext")
  lua("api.nvim_win_set_buf(win, fresh)")
  settle()
  assert.are.equal("i", mode())
  assert.is_true(is_closed("new"))
end)

it("folds the successor of a rollover with no later append", function()
  press("itext")
  lua([[
    local store = require("straps.rollover_store")
    state.persist(buf)
    local lines = { "%%[straps:system]%%", "one", "%%[straps:assistant]%%", "reply", '%%[straps:tool_use]%% {"id":"next","name":"next"}', "{}" }
    assert(store.commit(buf, assert(store.capture(buf)), lines, function() return true end))
  ]])
  settle()
  assert.are.equal("i", mode())
  assert.is_true(is_closed("next"))
end)

it("folds the block when stopinsert runs in the update's turn", function()
  press("itext")
  lua("fail_updates(); tool('new')")
  settle()
  lua("vim.schedule(function() vim.cmd('noautocmd normal! ' .. vim.keycode('<Cmd>lua allow_updates()<CR>')); vim.cmd('stopinsert') end)")
  settle()
  press("<Ignore>")
  assert.are.equal("n", mode())
  assert.is_true(is_closed("new"))
end)

it("folds the block on the next append after an update refused during an expression mapping", function()
  lua([[vim.keymap.set('i', '<F7>', function()
    ui.reattach(buf, { folds = {} })
    vim.wait(50)
    refused = not closed('one')
    return 'X'
  end, { expr = true })]])
  press("itext")
  lua("fail_updates(); tool('one')")
  settle()
  lua("allow_updates()")
  press("<F7>")
  vim.wait(1000, function() return lua("return refused ~= nil") end, 10)
  settle()
  assert.is_true(lua("return refused"))
  assert.are.equal("textX", lua("return state.draft_text(buf)"))
  lua("tool('two')")
  settle()
  assert.is_true(is_closed("one"))
  assert.is_true(is_closed("two"))
end)

it("inserts a literal character around an append", function()
  press("itext")
  vim.rpcrequest(job, "nvim_input", "<C-v>")
  vim.rpcnotify(job, "nvim_exec_lua", "tool('new')", {})
  vim.rpcrequest(job, "nvim_input", "065")
  settle()
  assert.are.equal("textA", lua("return state.draft_text(buf)"))
  assert.is_true(is_closed("new"))
end)

it("undoes text typed before and after an update in one step", function()
  press("ihello")
  lua("tool('new')")
  settle()
  press(" world<Esc>")
  assert.are.equal("hello world", lua("return state.draft_text(buf)"))
  assert.are.equal("hello world", lua("return vim.fn.getreg('.')"))
  press("u")
  assert.are.equal("", lua("return state.draft_text(buf)"))
end)

it("reports no mode change while it updates folds", function()
  press("itext")
  lua("modes = {}; api.nvim_create_autocmd('ModeChanged', { callback = function(ev) modes[#modes + 1] = ev.match end }); tool('new')")
  settle()
  assert.is_true(is_closed("new"))
  assert.are.same({}, lua("return modes"))
end)

it("folds the whole session when one turn shows it and appends to it", function()
  lua("vim.cmd('vnew'); other = api.nvim_create_buf(true, false); api.nvim_win_set_buf(win, other); tool('hidden')")
  press("itext")
  lua("api.nvim_win_set_buf(win, buf); state.append(buf, 'assistant', nil, 'prose-text'); tool('new')")
  settle()
  assert.is_true(is_closed("hidden"))
  assert.is_true(is_closed("new"))
end)

it("folds a window that gets its fold options during Insert", function()
  lua("vim.wo[win][0].foldexpr = '0'; vim.cmd('normal! zX')")
  press("itext")
  lua("ui.apply_fold_opts(buf, win)")
  settle()
  assert.are.equal("i", mode())
  assert.is_true(is_closed("before"))
end)

it("keeps the cursor of an unfocused window on its line when wrapped lines scroll", function()
  lua([[for n = 1, 12 do state.append(buf, 'assistant', nil, ('word '):rep(150)) end
    to_draft(); vim.wo[win].smoothscroll = false; vim.cmd('normal! zb'); vim.cmd('new'); api.nvim_win_set_height(win, 12); vim.cmd('redraw')]])
  press("itext")
  lua("api.nvim_win_set_cursor(win, { api.nvim_buf_line_count(buf), 0 })")
  for n = 1, 4 do
    lua("tool('n' .. ..., 60)", n)
    settle()
    assert.are.equal(1, lua("return cursor_line(win)"))
  end
end)

for name, show in pairs({ ["a hidden buffer"] = "", ["a visible buffer"] = "vim.cmd('sbuffer ' .. other); api.nvim_set_current_win(win)" }) do
  it("keeps the cursor column when a save handler waits in " .. name .. " during the update", function()
    lua("other = api.nvim_create_buf(true, false); " .. show)
    press("ihello")
    lua("tool('new'); api.nvim_buf_call(other, function() vim.wait(60) end)")
    settle()
    assert.is_true(is_closed("new"))
    press("X")
    assert.are.equal("helloX", lua("return state.draft_text(buf)"))
  end)
end

it("reopens a fold over the cursor when a save handler waits in another buffer", function()
  lua([[local l = line('reply 30'); api.nvim_win_set_cursor(win, { l + 1, 0 }); other = api.nvim_create_buf(true, false)]])
  press("iZ")
  lua([[local l = line('reply 30'); api.nvim_buf_set_lines(buf, l - 1, l - 1, false, { '%%[straps:tool_use]%% {"id":"new","name":"new"}' })
    api.nvim_buf_call(other, function() vim.wait(60) end)]])
  settle()
  assert.are.equal(1, lua("return vim.fn.foldlevel('.')"))
  assert.are.equal(-1, lua("return vim.fn.foldclosed('.')"))
end)

it("keeps a cursor past the end of the line when a save handler waits in another buffer", function()
  lua("other = api.nvim_create_buf(true, false); vim.wo[win].virtualedit = 'insert'")
  press("ihello<Right><Right><Right>")
  lua("tool('new'); api.nvim_buf_call(other, function() vim.wait(60) end)")
  settle()
  assert.is_true(is_closed("new"))
  press("X")
  assert.are.equal("hello   X", lua("return state.draft_text(buf)"))
end)

it("reopens a fold over the cursor in a window entered during Insert when a save handler waits", function()
  lua([[local l = line('reply 30'); api.nvim_win_set_cursor(win, { l + 1, 0 }); other = api.nvim_create_buf(true, false); vim.cmd('vnew')]])
  press("iZ")
  lua("api.nvim_set_current_win(win)")
  settle()
  lua([[local l = line('reply 30'); api.nvim_buf_set_lines(buf, l - 1, l - 1, false, { '%%[straps:tool_use]%% {"id":"new","name":"new"}' })
    api.nvim_buf_call(other, function() vim.wait(60) end)]])
  settle()
  assert.are.equal(1, lua("return vim.fn.foldlevel('.')"))
  assert.are.equal(-1, lua("return vim.fn.foldclosed('.')"))
end)

for _, call in ipairs({ "input('name: ')", "confirm('ok?')" }) do
  it("keeps the cursor column when " .. call .. " opens in the turn of an append", function()
    if lua("return vim.fn.has('nvim-0.13')") == 1 then return pending("Neovim 0.13 moves the cursor here without a fold update") end
    vim.rpcrequest(job, "nvim_ui_attach", 120, 40, { rgb = true })
    press("ihello")
    lua("vim.schedule(function() tool('new'); vim.fn." .. call .. " end)")
    settle()
    assert.are_not.equal("i", mode())
    press("<CR>Y")
    assert.is_true(is_closed("new"))
    assert.are.equal("helloY", lua("return state.draft_text(buf)"))
  end)
end

describe("a running call while the user types", function()
  local function run()
    start()
    lua([[
      local registry = require("straps.registry")
      local function define(name, source, extra)
        local spec = { name = name, kind = name:match("^[^.]+"), doc = "x", source = source }
        registry.define(vim.tbl_extend("force", spec, extra or {}), { scope = "global" })
      end
      define("hook.confirm", "return function() return true end")
      define("fn.provider", "return function() return { stop_reason = 'tool_use', content = _G.calls } end")
      define("tool.slow", "return function(input, ctx) ctx.await(function() end) end", { capability = "read" })
      calls = {}
      for i, name in ipairs({ "one", "two" }) do calls[i] = { type = "tool_use", id = name, name = "slow", input = { name = name } } end
      state.append(buf, "user", nil, "go")
      state.open_draft(buf)
      drawn = {}
      api.nvim_set_decoration_provider(api.nvim_create_namespace("drawn"), { on_end = function()
        for lnum = 1, vim.o.lines do
          local text = {}
          for col = 1, 30 do text[col] = vim.fn.screenstring(lnum, col) end
          local time = table.concat(text):match("▸ slow · (%d+s)")
          if time then drawn[time] = true end
        end
      end })
    ]])
    vim.rpcrequest(job, "nvim_ui_attach", 120, 40, { rgb = true })
    press("Gahello")
    lua([[require("straps.loop").start(buf)]])
  end

  it("repaints its time and keeps the calls closed", function()
    run()
    local function both() return lua([[return drawn["2s"] and drawn["3s"] or false]]) end
    assert.is_true(vim.wait(8000, both, 50), vim.inspect(lua("return drawn")))
    assert.are.equal("i", mode())
    assert.is_true(is_closed("one"))
    assert.is_true(is_closed("two"))
  end)

  it("keeps the cursor column across repaints while a prompt is open", function()
    run()
    lua([[vim.schedule(function() answer = vim.fn.input("name: ") end)]])
    local before = lua("return ui.call_repaints(buf)")
    vim.wait(1300, function() return false end, 10)
    assert.are.equal("c", mode())
    assert.is_true(lua("return ui.call_repaints(buf)") > before)
    press("x<CR>Y")
    assert.are.equal("x", lua("return answer"))
    assert.are.equal("helloY", lua("return state.draft_text(buf)"))
  end)
end)
