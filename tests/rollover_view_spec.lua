local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local parsers = vim.env.STRAPS_BENCH_PARSERS
local job

local function lua(code, ...) return vim.rpcrequest(job, "nvim_exec_lua", code, { ... }) end

local function press(keys, mode)
  vim.rpcrequest(job, "nvim_input", keys)
  assert(vim.wait(2000, function() return vim.rpcrequest(job, "nvim_get_mode").mode == mode end, 5), "no mode " .. mode)
end

local function eventually(label, code, ...)
  local args = { ... }
  assert(vim.wait(2000, function() return lua(code, unpack(args)) == true end, 10), label)
end

local function start(parser)
  job = vim.fn.jobstart({ vim.env.NVIM_PROG or vim.v.progpath, "--embed", "--headless", "-u", "NONE", "-i", "NONE", "-n" }, { rpc = true })
  assert(job > 0, "child Neovim did not start")
  lua([[
    local root, parser = ...
    vim.o.columns, vim.o.lines, vim.o.backupskip = 120, 40, ""
    vim.opt.rtp:prepend(root)
    if parser then
      vim.opt.rtp:append(parser)
    else
      local add = vim.treesitter.language.add
      vim.treesitter.language.add = function(lang, ...) if lang ~= "straps" then return add(lang, ...) end end
    end
    vim.cmd("filetype plugin on | syntax on")
    require("straps").setup({ session_dir = vim.fn.tempname(), terminal_status = false })
    vim.cmd.runtime("plugin/straps.lua")
    api, ui, state = vim.api, require("straps.ui"), require("straps.state")
    local store, tools = require("straps.rollover_store"), require("straps.session_tools")
    SUCCESSOR = { "%%[straps:system]%%", "one", "two", "%%[straps:user]%%", "[straps] Predecessor session path: x",
      "%%[straps:assistant]%%", "Historical handoff:", "goal", "work", "%%[straps:user]%%", "[straps] Continue the current work." }
    function open(hidden)
      buf = state.new_session()
      if not hidden then
        ui.show_session(buf, "none")
        win = api.nvim_get_current_win()
      end
      state.append(buf, "user", nil, "question")
      tool("before")
      state.open_draft(buf)
      state.persist(buf)
      path = api.nvim_buf_get_name(buf)
    end
    function tool(id)
      state.append(buf, "tool_use", { name = id, id = id }, "{}")
      state.append(buf, "tool_result", { id = id }, "r1\nr2")
    end
    function line(text)
      for l, value in ipairs(api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if value:find(text, 1, true) then return l end
      end
      error("no line " .. text)
    end
    function closed(l) return api.nvim_win_call(win, function() return vim.fn.foldclosed(l) end) end
    function tool_closed(id) return closed(line('"id":"' .. id .. '"') + 1) == line('"id":"' .. id .. '"') end
    function marks(l)
      local from, to = l and { l - 1, 0 } or 0, l and { l - 1, -1 } or -1
      return #api.nvim_buf_get_extmarks(buf, api.nvim_create_namespace("straps_render"), from, to, {})
    end
    function language()
      local highlighter = vim.treesitter.highlighter.active[buf]
      return highlighter and highlighter.tree:lang() or "none"
    end
    function text() return api.nvim_buf_get_lines(buf, 0, -1, false) end
    function rows(count)
      vim.cmd("normal! gg")
      vim.cmd("redraw!")
      local out = {}
      for y = 1, count do
        local cells = {}
        for x = 1, 60 do cells[x] = vim.fn.screenstring(y, x) end
        out[y] = table.concat(cells)
      end
      return out
    end
    function file()
      local fd = assert(vim.uv.fs_open(path, "r", 0))
      local st = vim.uv.fs_fstat(fd)
      local bytes = vim.uv.fs_read(fd, st.size, 0)
      vim.uv.fs_close(fd)
      return { ino = st.ino, bytes = bytes }
    end
    function roll(fails)
      local rebind = tools.rollover
      if fails then
        tools.rollover = function(...)
          rebind(...)
          return function() error("forced rollback") end
        end
      end
      local next_path, err = store.commit(buf, assert(store.capture(buf)), SUCCESSOR, function() return true end)
      tools.rollover = rebind
      if fails then
        assert(not next_path and err:find("forced rollback", 1, true) and not err:find("buffer rollback failed", 1, true), err)
      else
        assert(next_path, err)
      end
    end
  ]], root, parser)
end

after_each(function()
  if job then vim.fn.jobstop(job) end
  job = nil
end)

local function edit_draft() press("Gi", "i") end
local function leave() press("<Esc>", "n") end

for _, during in ipairs({ false, true }) do
  it("folds tool blocks that arrive in Insert after a commit " .. (during and "during" or "before") .. " Insert", function()
    start()
    lua("open()")
    if during then edit_draft() end
    lua("roll()")
    if not during then edit_draft() end
    lua("tool('after')")
    leave()
    eventually("the appended tool block is not folded", "return tool_closed('after')")
  end)
end

for _, fails in ipairs({ false, true }) do
  local outcome = fails and "rollback" or "commit"
  for _, insert in ipairs({ false, true }) do
    it("keeps an opened system fold after a " .. outcome .. (insert and " in Insert" or " in Normal"), function()
      start()
      lua("open(); vim.cmd('1foldopen')")
      if insert then edit_draft() end
      lua("roll(...); tool('after')", fails)
      if insert then leave() end
      eventually("the appended tool block is not folded", "return tool_closed('after')")
      assert.are.equal(-1, lua("return closed(1)"))
    end)
  end

  it("keeps the outline's window options after a " .. outcome, function()
    start()
    lua([[
      open()
      state.append(buf, "user", nil, "second question")
      state.append(buf, "assistant", nil, "reply")
      state.persist(buf)
      require("straps.outline").toggle()
      for _, w in ipairs(vim.fn.win_findbuf(buf)) do
        vim.wo[w][0].foldlevel, vim.wo[w][0].conceallevel, vim.wo[w][0].concealcursor = 3, 1, "n"
      end
      function options()
        local all = {}
        for _, w in ipairs(vim.fn.win_findbuf(buf)) do
          for _, name in ipairs({ "foldmethod", "foldexpr", "foldtext", "foldenable", "foldminlines", "foldlevel",
            "conceallevel", "concealcursor" }) do
            all[#all + 1] = w .. name .. tostring(vim.wo[w][name])
          end
        end
        return all
      end
    ]])
    local before = lua("return options()")
    assert.are.equal(16, #before)
    lua("roll(...)", fails)
    assert.are.same(before, lua("return options()"))
  end)

  it("draws and highlights after a " .. outcome .. " without the parser", function()
    start()
    lua("open()")
    assert.is_true(lua("return vim.fn.synID(1, 3, 1) > 0"))
    lua("roll(...)", fails)
    assert.is_true(lua("return marks(state.draft_row(buf) + 1) > 0"))
    lua("tool('after')")
    eventually("the appended block has no render mark", [[return marks(line('"id":"after"')) > 0]])
    assert.are.equal("none", lua("return language()"))
    assert.is_true(lua("return vim.fn.synID(1, 3, 1) > 0"))
  end)

  it("keeps the treesitter language after a " .. outcome, function()
    if not parsers then return pending("STRAPS_BENCH_PARSERS is unset") end
    start(parsers)
    lua("open()")
    assert.are.equal("straps", lua("return language()"))
    lua("roll(...)", fails)
    assert.are.equal("straps", lua("return language()"))
    lua("vim.treesitter.start(buf, 'markdown'); roll(...)", fails)
    assert.are.equal("markdown", lua("return language()"))
  end)
end

for _, insert in ipairs({ false, true }) do
  it("keeps folds after a rollback to a file without a draft marker" .. (insert and " in Insert" or " in Normal"), function()
    start()
    lua("open(); vim.cmd('1foldopen'); vim.fn.writefile(state.transcript_lines(buf), path)")
    if insert then edit_draft() end
    lua("roll(true); tool('after')")
    if insert then leave() end
    eventually("the appended tool block is not folded", "return tool_closed('after')")
    assert.is_true(lua("return tool_closed('before')"))
    assert.are.equal(-1, lua("return closed(1)"))
  end)
end

it("keeps an opened system fold after two commits in one Insert session", function()
  start()
  lua("open(); vim.cmd('1foldopen')")
  edit_draft()
  lua("roll(); tool('between'); roll(); tool('after')")
  leave()
  eventually("the appended tool block is not folded", "return tool_closed('after')")
  assert.are.equal(-1, lua("return closed(1)"))
end)

for _, marker in ipairs({ true, false }) do
  local kind = marker and "with" or "without"
  it("a rollback restores the draft and leaves a predecessor " .. kind .. " a draft marker unchanged", function()
    start()
    lua([[
      open()
      api.nvim_buf_set_lines(buf, -2, -1, true, { "unsent", "draft" })
      state.persist(buf)
      if not ... then vim.fn.writefile(state.transcript_lines(buf), path) end
    ]], marker)
    local before = lua("return { text = text(), modified = vim.bo[buf].modified, file = file() }")
    assert.are.equal(marker, before.file.bytes:find("[straps:draft]", 1, true) ~= nil)
    lua("roll(true)")
    assert.are.same(before, lua("return { text = text(), modified = vim.bo[buf].modified, file = file() }"))
    assert.are.equal("unsent\ndraft", lua("return state.draft_text(buf)"))
  end)
end

for _, marker in ipairs({ true, false }) do
  local kind = marker and "with" or "without"
  it("a rollback " .. kind .. " a draft marker keeps typing in the draft and each window's view", function()
    start()
    lua([=[
      open()
      state.append(buf, "assistant", nil, table.concat(vim.fn["repeat"]({ "reply" }, 100), "\n"))
      api.nvim_buf_set_lines(buf, -2, -1, true, { "unsent", "draft" })
      state.persist(buf)
      if not ... then vim.fn.writefile(state.transcript_lines(buf), path) end
      vim.cmd("split")
      reader = api.nvim_get_current_win()
      vim.fn.winrestview({ lnum = line("reply") + 40, topline = line("reply") + 35, col = 2 })
      vim.cmd("wincmd p")
      function reading() return api.nvim_win_call(reader, vim.fn.winsaveview) end
    ]=], marker)
    press("GkA", "i")
    local before = lua("return reading()")
    lua("roll(true)")
    press("!", "i")
    eventually("the typed text is not in the draft", [=[return state.draft_text(buf) == "unsent!\ndraft"]=])
    assert.are.same(before, lua("return reading()"))
  end)
end

it("a commit to a longer successor keeps typing in the draft and leaves a transcript cursor alone", function()
  start()
  lua([=[
    open()
    for _ = 1, 2000 do table.insert(SUCCESSOR, 8, "more") end
    vim.cmd("split")
    reader = api.nvim_get_current_win()
    api.nvim_win_set_cursor(reader, { 3, 1 })
    vim.cmd("wincmd p")
  ]=])
  edit_draft()
  lua("roll()")
  press("typed", "i")
  eventually("the typed text is not in the draft", "return state.draft_text(buf) == 'typed'")
  assert.are.same({ 3, 1 }, lua("return api.nvim_win_get_cursor(reader)"))
end)

for _, place in ipairs({ "below the successor's end", "on the draft marker" }) do
  it("a commit keeps a transcript cursor " .. place .. " out of the draft", function()
    start()
    lua([=[
      open()
      state.append(buf, "assistant", nil, table.concat(vim.fn["repeat"]({ "reply" }, 100), "\n"))
      api.nvim_buf_set_lines(buf, -2, -1, true, { "unsent", "draft" })
      state.persist(buf)
      vim.cmd("split")
      reader = api.nvim_get_current_win()
      api.nvim_win_set_cursor(reader, { ... and state.draft_row(buf) + 1 or line("reply") + 50, 3 })
      vim.cmd("wincmd p")
    ]=], place == "on the draft marker")
    press("GkA", "i")
    lua("roll()")
    assert.are.same({ 11, 0 }, lua("return api.nvim_win_get_cursor(reader)"))
    assert.are.equal(11, lua("return #state.transcript_lines(buf)"))
    press("!", "i")
    eventually("the typed text is not in the draft", [=[return state.draft_text(buf) == "unsent!\ndraft"]=])
  end)
end

it("a commit keeps the end-of-line column of a cursor in the draft", function()
  start()
  lua([=[
    open()
    api.nvim_buf_set_lines(buf, -2, -1, true, { "short", "a longer line" })
    state.persist(buf)
  ]=])
  press("Gk$", "n")
  lua("roll()")
  press("jx", "n")
  assert.are.equal("short\na longer lin", lua("return state.draft_text(buf)"))
end)

it("a commit keeps the column and the virtual column of cursors in the draft", function()
  start()
  lua([=[
    open()
    api.nvim_buf_set_lines(buf, -2, -1, true, { ("x"):rep(80), "short" })
    state.persist(buf)
    for _ = 1, 2000 do table.insert(SUCCESSOR, 8, "more") end
    vim.o.virtualedit = "all"
    long, short = api.nvim_get_current_win(), nil
    vim.cmd("split")
    short = api.nvim_get_current_win()
    vim.fn.cursor(state.draft_row(buf) + 3, 5, 7)
    api.nvim_win_set_cursor(long, { state.draft_row(buf) + 2, 50 })
    roll()
    function place(w) return api.nvim_win_call(w, function()
      local v = vim.fn.winsaveview()
      return { v.lnum - state.draft_row(buf) - 1, v.col, v.coladd }
    end) end
  ]=])
  assert.are.same({ 1, 50, 0 }, lua("return place(long)"))
  assert.are.same({ 2, 4, 7 }, lua("return place(short)"))
end)

for _, undofile in ipairs({ false, true }) do
  local setting = undofile and " with undofile" or ""
  for _, marker in ipairs({ true, false }) do
    local kind = marker and "with" or "without"
    it("undo after a rollback to a file " .. kind .. " a draft marker keeps the predecessor" .. (undofile and setting or " and the draft"), function()
      start()
      lua([[
        local undofile, marker = ...
        vim.o.undodir, vim.go.undofile = vim.fn.tempname(), undofile
        vim.fn.mkdir(vim.o.undodir, "p")
        open()
        api.nvim_buf_set_lines(buf, -2, -1, true, { "unsent" })
        state.persist(buf)
        if not marker then vim.fn.writefile(state.transcript_lines(buf), path) end
        vim.bo[buf].undolevels = 50
        before = { text = text(), transcript = state.transcript_lines(buf) }
        options = { vim.bo[buf].undolevels, vim.go.undoreload }
        roll(true)
        vim.cmd("silent! undo")
      ]], undofile, marker)
      local before = lua("return before")
      assert.are.same(before.transcript, lua("return state.transcript_lines(buf)"))
      if not undofile then assert.are.same(before.text, lua("return text()")) end
      assert.are.same(lua("return options"), lua("return { vim.bo[buf].undolevels, vim.go.undoreload }"))
      lua("state.persist(buf)")
      assert.are.same(before.transcript, lua("return vim.fn.readfile(path, '', #before.transcript)"))
      local text = lua("return text()")
      press("Gox", "i")
      press("<Esc>u", "n")
      assert.are.same(text, lua("return text()"))
    end)
  end

  it("undo after a commit keeps the successor" .. setting, function()
    start()
    lua([[
      vim.o.undodir, vim.go.undofile = vim.fn.tempname(), ...
      vim.fn.mkdir(vim.o.undodir, "p")
      open()
      roll()
      after = text()
      vim.cmd("silent! undo")
    ]], undofile)
    assert.are.same(lua("return after"), lua("return text()"))
    assert.are.equal(10000, lua("return vim.go.undoreload"))
  end)
end

local function reopened(old_rollover, how, rolls, before)
  start()
  lua([=[
    local old_rollover, rolls = ...
    vim.o.undodir, vim.go.undofile = vim.fn.tempname(), true
    vim.fn.mkdir(vim.o.undodir, "p")
    open()
    first = path
    for i = 1, rolls do
      SUCCESSOR[5] = "[straps] Predecessor session path: " .. vim.json.encode(api.nvim_buf_get_name(buf))
      if old_rollover then
        local name = vim.fs.dirname(first) .. "/old" .. i .. ".straps"
        vim.fn.writefile(vim.list_extend(vim.deepcopy(SUCCESSOR), { "%%[straps:draft]%%", "" }), name)
        vim.cmd("silent noautocmd keepalt file " .. name .. " | silent noautocmd edit!")
        state.note_loaded(buf)
        state.reset_draft(buf)
      else
        roll()
      end
      state.append(buf, "assistant", nil, "reply " .. i)
      vim.cmd("let &l:undolevels = &l:undolevels")
      state.append(buf, "user", nil, "later " .. i)
    end
    path, saved = api.nvim_buf_get_name(buf), text()
    api.nvim_buf_delete(buf, { force = true })
  ]=], old_rollover, rolls)
  if before then before() end
  return lua([=[
    local how = ...
    if how == "edit" then
      vim.cmd.edit(path)
      buf = api.nvim_get_current_buf()
    elseif how == "view" then
      vim.go.modifiable = false
      vim.cmd.view(path)
      buf = api.nvim_get_current_buf()
    else
      buf = state.open_session_file(path)
      if vim.fn.getcmdwintype() ~= "" then return { deferred = #vim.fn.undotree(buf).entries } end
      vim.cmd.buffer(buf)
    end
    local loaded = { same = vim.deep_equal(text(), saved), modified = vim.bo[buf].modified, readonly = vim.bo[buf].readonly,
      modifiable = vim.bo[buf].modifiable, undolevels = vim.go.undolevels == 1000 and vim.bo[buf].undolevels }
    vim.bo[buf].modifiable = true
    loaded.entries = #vim.fn.undotree(buf).entries
    vim.cmd("silent! undo 0")
    loaded.root_has_predecessor = vim.tbl_contains(text(), SUCCESSOR[5])
    loaded.root_same = vim.deep_equal(text(), saved)
    return loaded
  ]=], how)
end

for _, old in ipairs({ true, false }) do
  it("a session opened from the command-line window " .. (old and "drops its old" or "keeps its own") .. " undo history", function()
    local loaded = reopened(old, "open", 1, function() press("q:", "n") end)
    assert.is_true(loaded.deferred > 0)
    local buffers = lua("return #api.nvim_list_bufs()")
    press(":q<CR>", "n")
    if old then eventually("the old undo history is still there", "return #vim.fn.undotree(buf).entries == 0") else vim.wait(100) end
    assert.are.equal(old and 0 or loaded.deferred, lua("return #vim.fn.undotree(buf).entries"))
    assert.is_false(lua("return vim.bo[buf].modified"))
    assert.are.equal(buffers - 1, lua("return #api.nvim_list_bufs()"))
    assert.is_true(lua("return vim.deep_equal(text(), saved)"))
  end)
end

it("drops an old undo history that is not in the first undo directory", function()
  local loaded = reopened(true, "open", 1, function() lua([=[
    local first, missing, used = vim.fn.tempname(), vim.fn.tempname(), vim.fn.tempname() .. ",comma"
    vim.fn.mkdir(first, "p")
    assert(vim.uv.fs_rename(vim.o.undodir, used))
    dirs = missing .. "," .. first .. "," .. used:gsub(",", "\\,")
    vim.o.undodir, absent = dirs, missing
  ]=]) end)
  assert.are.equal(0, loaded.entries)
  assert.are.same({ true, 0 }, lua("return { vim.o.undodir == dirs, vim.fn.isdirectory(absent) }"))
end)

for name, entries in pairs({ ["a path below ~"] = "~/u,", ["a space after a comma"] = "/none, " }) do
  it("drops an old undo history when 'undodir' has " .. name, function()
    local loaded = reopened(true, "open", 1, function() lua([=[
      vim.env.HOME, work = vim.fn.tempname(), vim.fn.tempname()
      vim.fn.mkdir(vim.env.HOME .. "/u", "p")
      vim.fn.mkdir(work, "p")
      vim.cmd.cd(work)
      dirs = ... .. vim.o.undodir
      vim.o.undodir = dirs
      dirs = vim.o.undodir
    ]=], entries) end)
    assert.are.equal(0, loaded.entries)
    assert.are.same({ true, 0 }, lua("return { vim.o.undodir == dirs, vim.fn.isdirectory(work .. '/~') }"))
  end)
end

it("loads a session and restores 'undodir' when the undo history check fails", function()
  local loaded = reopened(true, "open", 1, function() lua([=[
    dirs = "/none," .. vim.o.undodir
    vim.o.undodir = dirs
    vim.fn.undofile = function() error("no undo file name") end
  ]=]) end)
  assert.is_true(loaded.same and loaded.entries > 0)
  assert.is_true(lua("return vim.o.undodir == dirs"))
end)

it("dropping an old undo history keeps marks on the first line", function()
  reopened(true, "edit", 1, function() lua([=[
    vim.api.nvim_create_autocmd("FileType", { pattern = "straps", once = true, callback = function(ev)
      ns = api.nvim_create_namespace("probe")
      api.nvim_buf_set_mark(ev.buf, "a", 1, 3, {})
      extmark = api.nvim_buf_set_extmark(ev.buf, ns, 0, 4, {})
    end })
  ]=]) end)
  assert.are.same({ { 1, 3 }, { 0, 4 }, 0 },
    lua("return { api.nvim_buf_get_mark(buf, 'a'), api.nvim_buf_get_extmark_by_id(buf, ns, extmark, {}), #vim.fn.undotree(buf).entries }"))
end)

for _, how in ipairs({ "open", "edit", "view" }) do
  for rolls = 1, 2 do
    it(("undo in a session with %d rollovers from an older version does not reach the predecessor after :%s"):format(rolls, how), function()
      local loaded = reopened(true, how, rolls)
      assert.are.same({ same = true, modified = false, readonly = how == "view", modifiable = how ~= "view", undolevels = -123456,
        entries = 0, root_has_predecessor = true, root_same = true }, loaded)
    end)
  end
  it("a successor keeps its own saved undo history after :" .. how, function()
    local loaded = reopened(false, how, 2)
    assert.is_true(loaded.same and loaded.root_has_predecessor)
    assert.is_true(loaded.entries > 0)
    assert.is_false(loaded.root_same)
  end)
end

it("reloading a session after its old undo history was dropped keeps new undo states", function()
  reopened(true, "open", 1)
  lua([=[
    api.nvim_buf_set_lines(buf, -2, -1, true, { "typed" })
    vim.cmd("silent edit!")
    vim.cmd("silent undo")
  ]=])
  assert.are.equal("typed", lua("return state.draft_text(buf)"))
end)

it("a rollback that restores an unsaved draft keeps the predecessor's saved undo history", function()
  start()
  lua([=[
    vim.o.undodir, vim.go.undofile = vim.fn.tempname(), true
    vim.fn.mkdir(vim.o.undodir, "p")
    open()
    api.nvim_buf_set_lines(buf, -2, -1, true, { "unsent" })
    state.persist(buf)
    saved = #vim.fn.undotree(buf).entries
    api.nvim_buf_set_lines(buf, -2, -1, true, { "unsent and unsaved" })
    before = text()
    roll(true)
  ]=])
  assert.are.same(lua("return before"), lua("return text()"))
  assert.is_true(lua("return saved > 0 and #vim.fn.undotree(buf).entries >= saved"))
end)

it("a rollback that cannot restore the draft keeps undo on", function()
  start()
  lua([=[
    open()
    state.persist(buf)
    api.nvim_buf_set_lines(buf, -2, -1, true, { "unsaved" })
    vim.bo[buf].undolevels = 50
    vim.bo[buf].modifiable = false
    outcome = { pcall(roll, true) }
  ]=])
  assert.are.equal(50, lua("return vim.bo[buf].undolevels"))
  assert.are_not.equal("unsaved", lua("return text()[#text()]"))
end)

it("leaves a fold alone that the user opens in the keys right after Insert", function()
  start()
  lua("open()")
  edit_draft()
  lua("roll(); tool('after')")
  press("<Esc>ggzo", "n")
  eventually("the appended tool block is not folded", "return tool_closed('after')")
  vim.wait(50)
  assert.are.equal(-1, lua("return closed(1)"))
end)

it("a commit draws nothing in a session that no window has shown", function()
  start()
  lua("open(true); roll()")
  vim.wait(100)
  assert.are.equal(0, lua("return marks()"))
end)

it("a commit adds no render marks or highlighter after the filetype changed", function()
  start(parsers)
  lua("open()")
  eventually("the session has no render marks", "return marks() > 0")
  lua("vim.bo[buf].filetype = 'text'; roll()")
  vim.wait(100)
  assert.are.equal(0, lua("return marks()"))
  assert.are.equal("none", lua("return language()"))
end)

it("a failed fold read does not stop the commit, the rendering or the highlighting", function()
  start()
  lua([[
    open()
    ui.system_fold_states = function() error("no folds") end
    ui.restore_system_folds = ui.system_fold_states
    roll()
  ]])
  assert.are_not.equal(lua("return path"), lua("return api.nvim_buf_get_name(buf)"))
  assert.is_true(lua("return marks() > 0"))
  assert.is_true(lua("return vim.fn.synID(1, 3, 1) > 0"))
end)

it("closes the handoff to one labelled row and leaves other assistant text open", function()
  start()
  lua([[open(); roll(); state.append(buf, "assistant", nil, "ordinary reply")]])
  assert.are.equal(6, lua("return closed(8)"))
  assert.are.equal(-1, lua("return closed(line('ordinary reply'))"))
  local screen = lua("return rows(20)")
  local row = vim.iter(screen):find(function(text) return text:find("handoff · 3 lines", 1, true) end)
  assert(row and row:find("▸ handoff · 3 lines", 1, true), table.concat(screen, "\n"))
end)

local function live_run(stop_reason)
  start()
  lua([[
    local stop_reason = ...
    local registry, loop = require("straps.registry"), require("straps.loop")
    local config = require("straps").config
    config.provider, config.model, config.gzip, config.max_tokens = "anthropic", "fixture", false, 4096
    config.models = { { id = "fixture", context = 32000, max_output = 4096 } }
    registry.define({ name = "fn.system_prompt", kind = "fn", source = "return function() return 'system' end" })
    registry.define({ name = "fn.anthropic_api_key", kind = "fn", source = "return function() return 'fixture', 'env' end" })
    registry.define({ name = "fn.build_tools", kind = "fn", source = "return function() return {} end" })
    notices, summaries, answers = {}, 0, 0
    vim.notify = function(text) notices[#notices + 1] = text end
    vim.system = function(_, opts, done)
      local messages = vim.json.decode(opts.stdin).messages
      local summary = vim.startswith(messages[#messages].content[1].text or "", "Write a historical handoff")
      local function event(value) opts.stdout(nil, "data: " .. vim.json.encode(value) .. "\n\n") end
      local function finish()
        event({ type = "message_start", message = { usage = { input_tokens = 10, output_tokens = 0 } } })
        event({ type = "content_block_start", index = 0, content_block = { type = "text", text = "" } })
        event({ type = "content_block_delta", index = 0, delta = { type = "text_delta", text = summary and "SUMMARY" or "ANSWER" } })
        event({ type = "content_block_stop", index = 0 })
        event({ type = "message_delta", delta = { stop_reason = summary and stop_reason or "end_turn" }, usage = { output_tokens = 10 } })
        event({ type = "message_stop" })
        done({ code = 0, stderr = "STRAPS_HTTP_STATUS:200\n" })
      end
      if summary then summaries, reply = summaries + 1, finish else answers = answers + 1; vim.schedule(finish) end
      return { kill = function() end }
    end
    open()
    state.append(buf, "user", nil, ("a"):rep(70000))
    loop.start(buf)
  ]], stop_reason)
  eventually("no summary request", "return summaries == 1")
  press("q:", "n")
  assert.are.equal(":", lua("return vim.fn.getcmdwintype()"))
  lua("vim.schedule(reply)")
  if stop_reason then return end
  eventually("no notice", "return vim.tbl_contains(notices, 'straps: close the command-line window to finish the rollover')")
  vim.wait(300)
  assert.is_true(lua("return api.nvim_buf_get_name(buf) == path and require('straps.loop').running(buf)"))
  assert.are.equal(1, lua("return #vim.fn.globpath(vim.fs.dirname(path), '*.straps', false, true)"))
end

it("a rollover waits for the command-line window to close and then uses the same summary", function()
  live_run()
  press(":q<CR>", "n")
  eventually("the run did not finish", "return vim.fn.getcmdwintype() == '' and not require('straps.loop').running(buf)")
  assert.are.same({ 1, 1 }, lua("return { summaries, answers }"))
  assert.are.equal(1, lua("return #vim.tbl_filter(function(n) return n:find('command-line window', 1, true) end, notices)"))
  assert.are_not.equal(lua("return path"), lua("return api.nvim_buf_get_name(buf)"))
  assert.is_true(lua("return line('SUMMARY') < line('ANSWER')"))
end)

local function second_wait()
  live_run()
  lua([=[
    local registry = require("straps.registry")
    local call, held = registry.call, false
    registry.call = function(name, request, ctx, ...)
      if name == "fn.provider" and ctx.context_prepare and not held then
        held = true
        ctx.await(function(resolve) release = resolve end)
      end
      return call(name, request, ctx, ...)
    end
  ]=])
  press(":q<CR>", "n")
  eventually("the successor was not prepared", "return release ~= nil")
  press("q:", "n")
  lua("release()")
  eventually("no second notice", "return #vim.tbl_filter(function(n) return n:find('command-line window', 1, true) end, notices) == 2")
  assert.is_true(lua("return api.nvim_buf_get_name(buf) == path"))
end

it("a rollover waits again when the command-line window opens just before the switch", function()
  second_wait()
  press(":q<CR>", "n")
  eventually("the run did not finish", "return vim.fn.getcmdwintype() == '' and not require('straps.loop').running(buf)")
  assert.are.same({ 1, 1 }, lua("return { summaries, answers }"))
  assert.are_not.equal(lua("return path"), lua("return api.nvim_buf_get_name(buf)"))
end)

it("a message sent during the second wait gets a new summary", function()
  second_wait()
  lua("require('straps.loop').steer(buf, 'NEW MESSAGE')")
  press(":q<CR>", "n")
  eventually("no second summary request", "return summaries == 2")
  assert.is_true(lua("return line('NEW MESSAGE') > 0"))
  lua("vim.schedule(reply)")
  eventually("the run did not finish", "return not require('straps.loop').running(buf)")
  assert.are.equal(1, lua("return answers"))
  assert.are_not.equal(lua("return path"), lua("return api.nvim_buf_get_name(buf)"))
end)

it("a run that stops during the second wait reports the stop", function()
  second_wait()
  lua("require('straps.loop').stop(buf)")
  eventually("the run did not stop", "return not require('straps.loop').running(buf)")
  assert.matches("rollover: run cancelled", lua("return table.concat(text(), '\\n')"), 1, true)
  assert.are.equal(lua("return path"), lua("return api.nvim_buf_get_name(buf)"))
end)

it("an unusable summary does not ask the user to close the command-line window", function()
  live_run("max_tokens")
  eventually("the run did not stop", "return not require('straps.loop').running(buf)")
  assert.are.equal(":", lua("return vim.fn.getcmdwintype()"))
  assert.is_false(lua("return vim.iter(notices):any(function(n) return n:find('command-line window', 1, true) ~= nil end)"))
  assert.are.equal(lua("return path"), lua("return api.nvim_buf_get_name(buf)"))
end)

it("a run that stops while the command-line window is open leaves no successor", function()
  live_run()
  lua("require('straps.loop').stop(buf)")
  eventually("the run did not stop", "return not require('straps.loop').running(buf)")
  press(":q<CR>", "n")
  vim.wait(300)
  assert.are.same({ 1, 0 }, lua("return { summaries, answers }"))
  assert.are.equal(lua("return path"), lua("return api.nvim_buf_get_name(buf)"))
  assert.are.equal(1, lua("return #vim.fn.globpath(vim.fs.dirname(path), '*.straps', false, true)"))
end)

it("the request to close the command-line window fits a narrow screen", function()
  start()
  press("q:", "n")
  local shown = lua([=[
    vim.o.columns = 60
    local waits = 0
    local ctx = { cancelled = function() return waits > 0 end, on_cancel = function() end, await = function() waits = waits + 1 end }
    local function upvalue(fn, wanted)
      for i = 1, 60 do
        local name, value = debug.getupvalue(fn, i)
        if name == wanted then return value end
      end
    end
    local wait = upvalue(upvalue(require("straps.rollover").prepare, "prepare_successor"), "await_command_window")
    vim.notify = function(text) notice = text end
    wait(ctx)
    return { #notice <= vim.v.echospace, notice }
  ]=])
  assert.are.same({ true, "straps: close the command-line window" }, shown)
end)

it("a commit in the command-line window changes no file and no buffer", function()
  start()
  lua("open()")
  press("q:", "n")
  local refused = lua([[
    local store = require("straps.rollover_store")
    local dir, before = vim.fs.dirname(path), text()
    local files = vim.fn.readdir(dir)
    local next_path, err = store.commit(buf, assert(store.capture(buf)), SUCCESSOR, function() return true end)
    return { next_path == nil, err:find("close the command-line window", 1, true) ~= nil, vim.deep_equal(files, vim.fn.readdir(dir)),
      api.nvim_buf_get_name(buf) == path, vim.deep_equal(before, text()) }
  ]])
  assert.are.same({ true, true, true, true, true }, refused)
end)
