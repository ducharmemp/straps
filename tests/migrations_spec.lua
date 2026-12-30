local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(here, ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local uv = vim.uv
local scratch = vim.fn.tempname()
for name, folder in pairs({ XDG_DATA_HOME = "data", XDG_STATE_HOME = "state", XDG_CACHE_HOME = "cache", XDG_CONFIG_HOME = "config" }) do
  vim.env[name] = scratch .. "/" .. folder
  vim.fn.mkdir(scratch .. "/" .. folder, "p")
end
vim.env.XDG_RUNTIME_DIR = scratch .. "/run"
vim.env.NVIM_LOG_FILE = scratch .. "/nvim.log"
vim.fn.mkdir(scratch .. "/run", "p", 448)
local sessions = scratch .. "/sessions"
vim.fn.mkdir(sessions, "p")
sessions = uv.fs_realpath(sessions)
assert(vim.startswith(vim.fn.stdpath("data"), scratch), "the tests must not touch the real data folder")
assert(vim.startswith(vim.fn.stdpath("run"), scratch), "the tests must not ask other Neovims")

local straps = require("straps")
straps.setup({ session_dir = sessions })
local registry, state, loop, migrations = straps.registry, straps.state, straps.loop, require("straps.migrations")
local notes = {}
state.fitting_notice = function(texts) return texts[1] end
vim.notify = function(text) notes[#notes + 1] = text end

local OLD_PARAGRAPH = "# Notebooks\n\nCall collab_read to read a notebook."
local NEW_PARAGRAPH = "# Notebooks\n\nCall org_read to read a notebook."
local STEP = {
  id = "test/notebooks-1",
  tools = {
    collab_read = { to = "org_read" },
    collab_edit = { to = "org_edit", input = function(input)
      if input.old_text then input.expected, input.old_text = input.old_text, nil end
      return input
    end },
  },
  paragraphs = { { old = OLD_PARAGRAPH, new = NEW_PARAGRAPH } },
}

local function session(parts)
  local lines = { "%%[straps:system]%%", "You are Cinch.", "" }
  vim.list_extend(lines, vim.split(parts.system or OLD_PARAGRAPH, "\n"))
  vim.list_extend(lines, { "", "%%[straps:user]%%", parts.user or "Call collab_read for me.", "" })
  for i, call in ipairs(parts.calls or { { "collab_read", '{"n": 12345678901234567890, "r": 1.0}' } }) do
    vim.list_extend(lines, { "%%[straps:assistant]%%", "I use collab_read.", "",
      ('%%%%[straps:tool_use]%%%% {"id":"call_%d","name":"%s"}'):format(i, call[1]) })
    vim.list_extend(lines, vim.split(call[2], "\n"))
    vim.list_extend(lines, { "", ('%%%%[straps:tool_result]%%%% {"id":"call_%d","is_error":false}'):format(i) })
    vim.list_extend(lines, { "Call collab_read next.", "" })
  end
  vim.list_extend(lines, { "%%[straps:user]%%", parts.last or "go on" })
  if parts.draft then vim.list_extend(lines, { "%%[straps:draft]%%", unpack(vim.split(parts.draft, "\n")) }) end
  return table.concat(lines, "\n") .. "\n"
end

local function put(name, text, age)
  local path = sessions .. "/" .. name
  local file = assert(io.open(path, "wb"))
  file:write(text)
  file:close()
  local time = os.time() - (age or 3 * 24 * 60 * 60)
  assert(uv.fs_utime(path, time, time))
  return path
end

local function get(path)
  local file = assert(io.open(path, "rb"))
  local text = file:read("*a")
  file:close()
  return text
end

local function has(text, part) return text:find(part, 1, true) ~= nil end

local function health_report()
  vim.cmd("silent checkhealth straps")
  local buf = vim.api.nvim_get_current_buf()
  assert(vim.wait(20000, function() return vim.bo[buf].filetype == "checkhealth" end, 10), "checkhealth did not finish")
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

local function reset()
  notes = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(buf):find("%.straps$") then vim.api.nvim_buf_delete(buf, { force = true }) end
  end
  vim.fn.delete(sessions, "rf")
  vim.fn.mkdir(sessions, "p")
  vim.fn.delete(vim.fn.stdpath("data") .. "/straps/migrations", "rf")
end

local uis = vim.api.nvim_list_uis
local function pass()
  vim.api.nvim_list_uis = function() return { {} } end
  migrations.run()
  local done = vim.wait(9000, function() return not migrations.running() end, 5)
  vim.api.nvim_list_uis = uis
  assert(done, "the pass did not end")
end

local function fresh(...)
  local before = package.loaded["straps.migrations"]
  package.loaded["straps.migrations"] = nil
  local other = require("straps.migrations")
  package.loaded["straps.migrations"] = before
  for _, step in ipairs({ ... }) do other.register(step) end
  return other
end

local function pass_of(one)
  vim.api.nvim_list_uis = function() return { {} } end
  one.run()
  local done = vim.wait(9000, function() return not one.running() end, 5)
  vim.api.nvim_list_uis = uis
  assert(done, "the pass did not end")
end

local function rewritten(text, steps) return assert(migrations.rewrite(text, steps)) end

describe("rewriting one transcript", function()
  setup(function() migrations.register(STEP) end)

  it("changes only the name on the marker line without an input function", function()
    local old = session({})
    local new = rewritten(old)
    assert(has(new, '"name":"org_read"'), new)
    assert(not has(new, '"name":"collab_read"'))
    assert(has(new, '{"n": 12345678901234567890, "r": 1.0}'), "the input was written again")
    assert(has(new, '"id":"call_1"'))
  end)

  it("changes the input", function()
    local new = rewritten(session({ calls = { { "collab_edit", '{"old_text": "a", "text": "%%[straps:user]%% x"}' } } }))
    assert(has(new, '"name":"org_edit"') and has(new, '"expected": "a"') and not has(new, "old_text"), new)
  end)

  it("leaves a call whose numbers or repeated keys would be lost, and counts it", function()
    for _, part in ipairs({ '"n": 12345678901234567890', '"n": 0.30000000000000004', '"n": 1e999', '"n": 1, "n": 2',
      '"n": {"a": 1, "\\u0061": 2}', '"n": -0x10', '"n": NaN', '"n": [Infinity]', '"n": -Infinity' }) do
      local call = '{"old_text": "a", ' .. part .. "}"
      local text = session({ calls = { { "collab_edit", call }, { "collab_read", "{}" } } })
      local new, _, kept = migrations.rewrite(text)
      assert(new and has(new, '"name":"collab_edit"}\n' .. call), part .. "\n" .. tostring(new))
      assert(has(new, '"name":"org_read"'), "the other call was not changed")
      assert.are.equal(1, kept)
      assert.are.equal(new, rewritten(new))
    end
  end)

  it("changes a call whose numbers and keys stay the same", function()
    local call = '{"old_text": "a \\" {\\"n\\": 1", "n": [1.50, -2, 0, 1e3, 0.1, -0.0], "o": {"n": 1, "q": 1}, "q": 2,'
      .. ' "p": {"n": 2, "old": "n"}, "w": [true, false, null, "NaN"]}'
    local new, _, kept = migrations.rewrite(session({ calls = { { "collab_edit", call } } }))
    assert(has(new, '"name":"org_edit"'), new)
    assert.are.equal(0, kept)
  end)

  it("replaces only the name on the first line of a call", function()
    local shape = '{ "name" : "%s", "x":1.50, "u":"\\u00e9","id":"call_1"}\r'
    local old = session({}):gsub('{"id":"call_1","name":"collab_read"}', function() return shape:format("collab_read") end)
    assert(has(rewritten(old), "%%[straps:tool_use]%% " .. shape:format("org_read") .. "\n"), rewritten(old))
  end)

  it("refuses a first line that names the tool twice", function()
    local new, why = migrations.rewrite((session({}):gsub('"id":"call_1","name"', '"x":{"name":"collab_read"},"id":"call_1","name"')))
    assert(new == nil and has(why, "unusual first line"), tostring(why))
  end)

  it("keeps system lines that look like markers byte for byte", function()
    local lines = "%%[straps:foo]%% hi\n%%[[esc]]%%[straps:user]%%\n%%[straps:user_x"
    local new = rewritten(session({ system = lines .. "\n\n" .. OLD_PARAGRAPH }))
    assert(has(new, "\n" .. lines .. "\n\n" .. NEW_PARAGRAPH), new)
  end)

  it("leaves an input that is no JSON and changes the name", function()
    local new = rewritten(session({ calls = { { "collab_edit", '{"old_text": ' } } }))
    assert(has(new, '"name":"org_edit"') and has(new, '{"old_text": '), new)
  end)

  it("leaves user text, assistant text and results", function()
    local new = rewritten(session({}))
    for _, kept in ipairs({ "Call collab_read for me.", "I use collab_read.", "Call collab_read next." }) do
      assert(has(new, kept), kept)
    end
  end)

  it("replaces the known paragraph and adds the list of new names once", function()
    local new = rewritten(session({}))
    assert(has(new, NEW_PARAGRAPH) and not has(new, OLD_PARAGRAPH), new)
    assert(has(new, "- `collab_read` is now `org_read`."), new)
    assert(not has(new, "`collab_edit` is now"), "a tool that the session does not name is listed")
    assert.are.equal(new, rewritten(new))
  end)

  it("lists a name that only the replaced paragraph held, and none that stands only behind the list", function()
    local step = { id = "test/listed-1", paragraphs = { { old = "# One\nCall one_list.", new = "# Two\nCall two_list." } },
      tools = { one_list = { to = "two_list" }, one_open = { to = "two_open" } } }
    local new = rewritten(session({ system = "# One\nCall one_list." }), { step })
    assert(has(new, "# Two\nCall two_list.") and has(new, "- `one_list` is now `two_list`."), new)
    assert(not has(new, "`one_open` is now"), new)
    local later = new:gsub("(%- `one_list` is now `two_list`%.)", "%1\nText with one_open.")
    assert(later ~= new)
    assert.are.equal(later, rewritten(later, { step }))
  end)

  it("keeps project instructions that quote the paragraph before the plugin's own section", function()
    local project = "# Project instructions\n\n" .. OLD_PARAGRAPH .. "\n\nMy rule: collab_read first."
    local new = rewritten(session({ system = project .. "\n\n" .. OLD_PARAGRAPH }))
    assert(has(new, project .. "\n\n" .. NEW_PARAGRAPH), new)
  end)

  it("keeps project instructions that quote the paragraph after the plugin's own section", function()
    local project = "\n\n# Project instructions\n\n" .. OLD_PARAGRAPH .. "\n\nMy rule."
    for _, own in ipairs({ OLD_PARAGRAPH, NEW_PARAGRAPH }) do
      local new = rewritten(session({ system = own .. project }))
      assert(has(new, NEW_PARAGRAPH .. project), new)
    end
  end)

  it("changes at most one paragraph of the project instructions, and only the plugin's section", function()
    local function pair(old, new) return { old = old, new = new } end
    local head = "# Project instructions\n\n"
    local two = { { id = "v", tools = {}, paragraphs = { pair("# V\none", "# V\nnew"), pair("# V\ntwo", "# V\nnew") } } }
    local function only(id, ...) return { id = id, tools = {}, paragraphs = { ... } } end
    local chain = { only("a", pair("P1", "P2")), only("b", pair("P2", "P3")) }
    for _, case in ipairs({
      { two, head .. "# V\none\n\nmine\n\n# V\ntwo", head .. "# V\none\n\nmine\n\n# V\nnew" },
      { two, head .. "# V\none\n\nmine\n\n# V\nnew", nil },
      { two, head .. "# V\none\n\nmine\n\n# V\nedited later", nil },
      { two, "# V\nedited later\n\n" .. head .. "# V\none", nil },
      { two, "# V\ntwo\n\n" .. head .. "# V\none", "# V\nnew\n\n" .. head .. "# V\none" },
      { two, "# V\none\n\n# V\ntwo\n\n" .. head .. "mine", "# V\nnew\n\n# V\nnew\n\n" .. head .. "mine" },
      { two, head .. "mine\n\n# V\none", head .. "mine\n\n# V\nnew" },
      { chain, head .. "P1\n\nP3", nil },
      { chain, head .. "P2\n\nP1", head .. "P2\n\nP3" },
      { { only("s", pair("# S\na", "# S\na\n\nmore")) }, "# S\na", "# S\na\n\nmore" },
      { { { id = "l", tools = {}, paragraphs = { pair("P1", "P0\n\nP1") } } }, "P1\n\nP1", "P0\n\nP1\n\nP0\n\nP1" },
    }) do
      local text = session({ system = case[2] })
      assert.are.equal(case[3] and session({ system = case[3] }) or text, rewritten(text, case[1]))
    end
  end)

  it("replaces the older line in the list of names", function()
    local first = { id = "a", tools = { one = { to = "two" } }, paragraphs = {} }
    local second = { id = "b", tools = { two = { to = "three" } }, paragraphs = {} }
    local text = session({ system = "Hi.", calls = { { "one", "{}" } } })
    local new = rewritten(rewritten(text, { first }), { first, second })
    assert.are.equal(rewritten(text, { first, second }):gsub("%- `two` [^\n]*\n", ""), (new:gsub("%- `two` [^\n]*\n", "")))
    assert(has(new, "- `one` is now `three`.") and not has(new, "- `one` is now `two`."), new)
  end)

  it("lists a name that only the project instructions hold and keeps their text", function()
    local project = "# Project instructions\n\nMy rule: collab_edit first."
    local new = rewritten(session({ system = project, calls = {} }))
    assert(has(new, project) and has(new, "- `collab_edit` is now `org_edit`."), new)
  end)

  it("takes whole names only", function()
    local text = session({ system = "Use collab_reader and x-collab_read.", calls = { { "collab_reader", "{}" } }, user = "hi" })
    assert.are.equal(text, rewritten(text))
  end)

  it("stops at the draft", function()
    local draft = 'I type\n%%[straps:tool_use]%% {"id":"x","name":"collab_read"}\n{}'
    local new = rewritten(session({ draft = draft }))
    assert(has(new, draft), new)
  end)

  it("follows a chain of steps to the last name", function()
    local chain = {
      { id = "a", tools = { one = { to = "two" } }, paragraphs = {} },
      { id = "b", tools = { two = { to = "three" } }, paragraphs = {} },
    }
    local new = rewritten(session({ calls = { { "one", "{}" }, { "two", "{}" } } }), chain)
    assert(not has(new, '"name":"one"') and not has(new, '"name":"two"'), new)
    assert(has(new, "- `one` is now `three`.") and has(new, "- `two` is now `three`."), new)
  end)

  it("refuses a step that changes its own result again", function()
    local grows = { { id = "g", tools = { t = { to = "t", input = function(input) return { deep = input } end } }, paragraphs = {} } }
    local new, reason = migrations.rewrite(session({ calls = { { "t", "{}" } } }), grows)
    assert(new == nil and has(reason, "a step changes its result again: g"), tostring(reason))
    local wrong = {
      { id = "b", tools = { two = { to = "three" } }, paragraphs = {} },
      { id = "a", tools = { one = { to = "two" } }, paragraphs = {} },
    }
    new, reason = migrations.rewrite(session({ calls = { { "one", "{}" } } }), wrong)
    assert(new == nil and reason == "a step changes its result again: b", tostring(reason))
  end)

  it("refuses a result that has other blocks", function()
    local escape = state.escape_line
    state.escape_line = function(line) return line end
    local step = { id = "m", tools = {}, paragraphs = { { old = OLD_PARAGRAPH, new = "%%[straps:user]%%" } } }
    local new, reason = migrations.rewrite(session({}), { step })
    state.escape_line = escape
    assert(new == nil and has(reason, "damages a block"), tostring(reason))
  end)

  it("names the step and the tool when an input function fails", function()
    local fails = { { id = "f/1", tools = { t = { to = "t", input = function() error("boom") end } }, paragraphs = {} } }
    local new, reason = migrations.rewrite(session({ calls = { { "t", "{}" } } }), fails)
    assert(new == nil and has(reason, "f/1, t:") and has(reason, "boom"), tostring(reason))
  end)

  it("refuses Windows line endings, a byte order mark and bytes that are not UTF-8", function()
    local text = session({})
    for reason, bad in pairs({ ["Windows"] = (text:gsub("\n", "\r\n")), ["byte order"] = "\239\187\191" .. "\n" .. text,
      ["not UTF-8"] = (text:gsub("go on", "go \255 on")) }) do
      local new, why = migrations.rewrite(bad)
      assert(new == nil and has(why, reason), reason .. ": " .. tostring(why))
    end
  end)
end)

describe("registering", function()
  it("refuses wrong steps", function()
    for _, bad in ipairs({ {}, { id = "x", system = print }, { id = "x", tools = { a = { to = "a" } } }, { id = "x", tools = { a = {} } },
      { id = "x", paragraphs = { { old = " ", new = "y" } } }, { id = "x", tools = { collab_read = { to = "other" } } },
      { id = "x", tools = { a = { to = "b", inputs = print } } }, { id = "x", paragraphs = { { old = "a", new = "b", from = 1 } } },
      { id = "x", paragraphs = { { old = "a", new = "a\n" } } }, { id = "x", tools = { read_file = { to = "file_read" } } } }) do
      assert(not pcall(migrations.register, bad), vim.inspect(bad))
    end
    local source = "return function(step) return pcall(function() require('straps.migrations').register(step) end) end"
    local other = assert(loadstring(source, "@/other/plugin.lua"))()
    local ok, reason = other({ id = STEP.id, tools = { x = { to = "y" } } })
    assert(not ok and has(reason, "another file registered the step"), tostring(reason))
    assert.are.same({ STEP.id }, migrations.status().steps)
  end)

  it("refuses a step for a tool of Straps that is registered before setup", function()
    local is_default = registry.is_default
    registry.is_default = function() return false end
    migrations.register({ id = "test/own-1", tools = { read_file = { to = "file_read" } } })
    registry.is_default = is_default
    notes = {}
    straps.setup({})
    assert.are.same({ STEP.id }, migrations.status().steps)
    assert(has(notes[1], "refused the migration step test/own-1: read_file is a tool of Straps"), vim.inspect(notes))
  end)

  it("ignores blank lines around a paragraph", function()
    migrations.register({ id = "test/blank-1", paragraphs = { { old = "\n \n# Blank\nold\n\n", new = "\n# Blank\nnew\n" } } })
    local new = rewritten(session({ system = "Hi.\n\n# Blank\nold", calls = {} }))
    migrations.register({ id = "test/blank-1" })
    assert.are.equal(session({ system = "Hi.\n\n# Blank\nnew", calls = {} }), new)
  end)
end)

describe("a session that opens or runs", function()
  local seen
  setup(function()
    _G.migration_provider = function(request)
      seen = vim.deepcopy(request)
      return { content = { { type = "text", text = "done" } }, stop_reason = "end_turn", complete = true }
    end
    registry.define({ name = "fn.provider", kind = "fn", doc = "scripted",
      source = "return function(req) return _G.migration_provider(req) end" })
  end)
  before_each(function() reset() seen = nil end)

  local function run(buf)
    assert(loop.start(buf))
    assert(vim.wait(5000, function() return not loop.running(buf) end, 10), "the run did not end")
    return vim.json.encode(seen)
  end

  local function open(path)
    vim.cmd.edit(vim.fn.fnameescape(path))
    return vim.api.nvim_get_current_buf()
  end
  local function shown(buf) return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end
  local function backup_text(at)
    local one = assert(migrations.backups()[1], "no backup")
    return get(one.dir .. "/" .. one.entries[at or 1].file)
  end
  local function warnings(part) return #vim.tbl_filter(function(text) return has(text, part) end, notes) end

  it("does not change when it opens", function()
    for name, text in pairs({ plain = session({}), bytes = (session({}):gsub("go on", "go \255 on")),
      dos = (session({}):gsub("\n", "\r\n")), bom = "\239\187\191" .. session({}), eol = session({}):sub(1, -2) }) do
      local path = put(name .. ".straps", text)
      local before = uv.fs_stat(path)
      local buf = state.open_session_file(path)
      assert(vim.bo[buf].modified == (name == "bytes"), name)
      assert(has(shown(buf), '"name":"collab_read"'), name)
      assert.are.equal(text, get(path))
      assert.are.same({ before.ino, before.mtime }, { uv.fs_stat(path).ino, uv.fs_stat(path).mtime })
    end
    assert.are.same({}, migrations.backups())
  end)

  it("is changed and saved before a run, with a backup of the file before", function()
    local text = session({ draft = "my collab_read draft" })
    local path = put("e.straps", text)
    local buf, persist, copy_at_save = open(path), state.persist, nil
    state.persist = function(...)
      if not copy_at_save then copy_at_save = get(path) == text and backup_text() end
      return persist(...)
    end
    migrations.check(buf)
    state.persist = persist
    assert(has(shown(buf), '"name":"org_read"'), shown(buf))
    assert.are.equal(text, copy_at_save)
    assert.are.equal(shown(buf) .. "\n", get(path))
    assert.are.equal(vim.fn.sha256(get(path)), migrations.backups()[1].entries[1].tail)
    assert(has(get(path), "my collab_read draft") and vim.trim(state.draft_text(buf)) == "my collab_read draft")
    local folder = migrations.backups()[1]
    assert.are.equal(384, uv.fs_stat(folder.dir .. "/" .. folder.entries[1].file).mode % 512)
    local sent = run(buf)
    assert(has(sent, '"name":"org_read"') and not has(sent, '"name":"collab_read"'), sent)
    assert(not vim.bo[buf].modified and has(get(path), '"name":"org_read"') and has(get(path), "done"), get(path))
    assert.are.equal(1, #migrations.backups()[1].entries)
    vim.cmd.enew()
  end)

  it("can be put back without a question after a run that ended before it wrote more", function()
    local text = session({})
    local path = put("r.straps", text)
    local buf = open(path)
    migrations.check(buf)
    vim.cmd("enew | bwipeout! " .. buf)
    assert.are.equal(1, #migrations.backups())
    local count, left, used = migrations.restore(migrations.backups()[1].name)
    assert(count == 1 and #left == 0 and not next(used), vim.inspect({ count, left, used }))
    assert.are.equal(text, get(path))
  end)

  it("can be put back without a question when the file had no newline at its end", function()
    local text = session({}):gsub("\n$", "")
    local path = put("r.straps", text)
    local buf = open(path)
    migrations.check(buf)
    assert(has(get(path), '"name":"org_read"') and get(path):sub(-1) == "\n", get(path))
    vim.cmd("enew | bwipeout! " .. buf)
    local count, left, used = migrations.restore(migrations.backups()[1].name)
    assert(count == 1 and #left == 0 and not next(used), vim.inspect({ count, left, used }))
    assert.are.equal(text, get(path))
  end)

  it("is put back only after a question when the run saved typed text too", function()
    local path = put("r.straps", session({}))
    local buf = open(path)
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "typed before" })
    migrations.check(buf)
    vim.cmd("enew | bwipeout! " .. buf)
    local count, _, used = migrations.restore(migrations.backups()[1].name)
    assert(count == 0 and used[path], vim.inspect({ count, used }))
    assert(has(get(path), "typed before") and has(get(path), "org_read"), get(path))
  end)

  it("notes no hash and goes on when another program writes or deletes the file right after the save", function()
    local persist, copies = state.persist, {}
    for name, act in pairs({ w = function(path) put(vim.fs.basename(path), "text of another program\n", 5) end, d = os.remove }) do
      local text = session({})
      local path = put(name .. ".straps", text)
      local buf = open(path)
      state.persist = function(...)
        persist(...)
        act(path)
      end
      local ok, err = pcall(migrations.check, buf)
      state.persist = persist
      assert(ok, err)
      assert(has(shown(buf), '"name":"org_read"'), shown(buf))
      vim.cmd("enew | bwipeout! " .. buf)
      copies[name] = path
    end
    for _, entry in ipairs(migrations.backups()[1].entries) do assert(entry.tail == nil, "a hash was noted for " .. entry.path) end
    local count, _, used = migrations.restore(migrations.backups()[1].name)
    assert(count == 0 and used[copies.w], vim.inspect({ count, used }))
    assert.are.equal("text of another program\n", get(copies.w))
  end)

  it("keeps its first copy when the hash of the saved file cannot be noted", function()
    local text = session({})
    local buf = open(put("r.straps", text))
    local write, entries = uv.fs_write, 0
    uv.fs_write = function(fd, data, at)
      entries = entries + (at == -1 and 1 or 0)
      if at ~= -1 or entries ~= 2 then return write(fd, data, at) end
      write(fd, data:sub(1, 60), -1)
      return nil, "ENOSPC: no space left on device"
    end
    migrations.check(buf)
    uv.fs_write = write
    assert.are.equal(2, entries)
    assert.are.equal(text, backup_text())
    assert.are.same({}, migrations.backups()[1].damaged)
    vim.cmd.enew()
  end)

  it("keeps the copy and gets all new names when a callback of another plugin fails", function()
    local text = session({})
    local path = put("r.straps", text)
    local buf = open(path)
    vim.api.nvim_buf_attach(buf, false, { on_lines = function() error("their fault\nsecond line") end })
    migrations.check(buf)
    assert(has(shown(buf), '"name":"org_read"') and has(shown(buf), "Call org_read to read a notebook."), shown(buf))
    assert.are.equal(text, backup_text())
    assert.are.equal(shown(buf) .. "\n", get(path))
    assert(#notes == 1 and has(notes[1], "another plugin failed while a session got new tool names: "), vim.inspect(notes))
    assert(has(notes[1], "their fault") and not has(notes[1], "\n"), notes[1])
    vim.cmd("enew | bwipeout! " .. buf)
  end)

  it("keeps the copy when the change ends halfway", function()
    local text = session({})
    local buf, set_lines, calls = open(put("r.straps", text)), vim.api.nvim_buf_set_lines, 0
    vim.api.nvim_buf_set_lines = function(...)
      calls = calls + 1
      if calls == 2 then error("halfway") end
      return set_lines(...)
    end
    migrations.check(buf)
    vim.api.nvim_buf_set_lines = set_lines
    assert(calls == 2 and has(shown(buf), '"name":"org_read"') and has(shown(buf), OLD_PARAGRAPH:match("Call.*")), shown(buf))
    assert.are.equal(text, backup_text())
    assert.are.equal(1, warnings("halfway"))
    vim.cmd("enew | bwipeout! " .. buf)
  end)

  it("makes no copy when the text cannot be changed", function()
    local buf = open(put("r.straps", session({})))
    vim.bo[buf].modifiable = false
    migrations.check(buf)
    vim.bo[buf].modifiable = true
    assert(has(shown(buf), '"name":"collab_read"'))
    assert.are.same({}, migrations.backups())
    assert.are.equal(1, warnings("r.straps keeps old tool names"))
    vim.cmd.enew()
  end)

  it("keeps old names when a step changes its result again", function()
    local buf = open(put("r.straps", session({ system = "Hi.", calls = { { "grows", "{}" } } })))
    migrations.register({ id = "test/grows-1", tools = { grows = { to = "grows", input = function(input) return { deep = input } end } } })
    migrations.check(buf)
    migrations.register({ id = "test/grows-1" })
    assert(has(shown(buf), '"name":"grows"}\n{}') and #migrations.backups() == 0, shown(buf))
    assert.are.equal(1, warnings("a step changes its result again: test/grows-1"))
    vim.cmd.enew()
  end)

  it("opened through a symbolic link is known by its file", function()
    local target, link = scratch .. "/linked.straps", sessions .. "/link.straps"
    os.rename(put("t.straps", session({})), target)
    assert(uv.fs_symlink(target, link))
    vim.cmd("silent! edit " .. link)
    local buf = vim.api.nvim_get_current_buf()
    local get_name = vim.api.nvim_buf_get_name
    vim.api.nvim_buf_get_name = function(at) return at == buf and link or get_name(at) end
    migrations.check(buf)
    vim.api.nvim_buf_get_name = get_name
    assert.are.equal(uv.fs_realpath(target), migrations.backups()[1].entries[1].path)
    vim.cmd("enew | bwipeout! " .. buf)
  end)

  it("is changed by the start of a run", function()
    local path = put("s.straps", session({}))
    local sent = run(state.open_session_file(path))
    assert(has(sent, '"name":"org_read"') and not has(sent, '"name":"collab_read"'), sent)
    assert(has(get(path), '"name":"org_read"'))
  end)

  it("can be undone without the text that was typed before", function()
    local buf = open(put("t.straps", session({})))
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "typed before" })
    migrations.check(buf)
    vim.cmd("silent undo")
    assert(has(shown(buf), '"name":"collab_read"') and has(shown(buf), "typed before"), shown(buf))
    vim.cmd.enew()
  end)

  it("keeps old names while the session itself defines the old tool", function()
    local mine, other = open(put("i.straps", session({}))), open(put("j.straps", session({})))
    registry.define({ name = "tool.collab_read", kind = "tool", doc = "own", capability = "read", input_schema = { type = "object" },
      source = "return function() return '' end" }, { scope = mine })
    migrations.check(mine)
    migrations.check(other)
    assert(has(shown(mine), '"name":"collab_read"') and has(shown(other), '"name":"org_read"'))
    vim.cmd.enew()
  end)

  it("is changed again before a run after an undo", function()
    local buf = open(put("u.straps", session({})))
    migrations.check(buf)
    vim.cmd("silent undo")
    assert(has(shown(buf), '"name":"collab_read"'), "undo does not work")
    assert(not has(run(buf), '"name":"collab_read"'))
    vim.cmd.enew()
  end)

  it("runs with old names and one warning when it cannot be changed", function()
    local path = put("o.straps", session({}))
    local file = assert(io.open(path .. ".tools.json", "w"))
    local own = { kind = "tool", name = "tool.collab_read", source = "return function() end" }
    file:write(vim.json.encode({ version = 1, nonce = "n", tools = { own } }))
    file:close()
    local buf = open(path)
    migrations.check(buf)
    migrations.check(buf)
    assert.are.equal(1, warnings("o.straps keeps old tool names: it defines its own tool collab_read"))
    assert(has(shown(buf), '"name":"collab_read"'))
    vim.cmd.enew()
  end)

  it("runs with old names and one warning when the file has other bytes than text", function()
    for name, case in pairs({ y1 = { (session({}):gsub("go on", "go \255 on")), "it holds bytes that are not UTF-8" },
      y2 = { (session({}):gsub("\n", "\r\n")), "it has Windows line endings" },
      y3 = { "\239\187\191" .. session({}), "it starts with a byte order mark" } }) do
      local buf = open(put(name .. ".straps", case[1]))
      migrations.check(buf)
      assert(has(run(buf), '"name":"collab_read"'))
      assert(warnings(name .. ".straps keeps old tool names: " .. case[2]) == 1, vim.inspect(notes))
    end
    assert.are.same({}, migrations.backups())
    vim.cmd.enew()
  end)

  it("runs with old names and one warning when no backup can be written", function()
    local buf = open(put("x.straps", session({})))
    vim.fn.mkdir(vim.fn.stdpath("data") .. "/straps/migrations", "p")
    vim.fn.writefile({ "" }, vim.fn.stdpath("data") .. "/straps/migrations/backups")
    assert(has(run(buf), '"name":"collab_read"'))
    migrations.check(buf)
    assert.are.equal(1, warnings("x.straps keeps old tool names"))
    vim.cmd.enew()
  end)

  it("runs with old names and one warning when the file cannot be read", function()
    local path = put("z.straps", session({}))
    local buf = open(path)
    assert(uv.fs_chmod(path, 0))
    migrations.check(buf)
    migrations.check(buf)
    assert(uv.fs_chmod(path, 384))
    assert(has(shown(buf), '"name":"collab_read"'), shown(buf))
    assert.are.equal(1, warnings("z.straps keeps old tool names: its file cannot be read"))
    assert.are.same({}, migrations.backups())
    vim.cmd.enew()
  end)

  it("changes a session that has no file yet", function()
    local buf = open(sessions .. "/none.straps")
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(session({}), "\n"))
    migrations.check(buf)
    assert(has(shown(buf), '"name":"org_read"') and #migrations.backups() == 0, shown(buf))
    vim.cmd("enew!")
  end)

  it("runs with new names and one warning when the save is refused", function()
    local path = put("p.straps", session({}))
    local buf = state.open_session_file(path)
    put("p.straps", "text of another process\n", 5)
    assert(has(run(buf), '"name":"org_read"'))
    vim.wait(50)
    assert.are.equal("text of another process\n", get(path))
    assert(warnings("not saved") == 1 and warnings("old tool names") == 0, vim.inspect(notes))
    assert(has(vim.b[buf].straps_save_error, "changed in another process"))
  end)

  it("names the calls that stay unchanged", function()
    local call = { "collab_edit", '{"old_text": "a", "n": 12345678901234567890}' }
    local buf = open(put("q.straps", session({ system = "Hi.", calls = { call } })))
    assert(has(run(buf), '"name":"collab_edit"'))
    assert.are.equal(1, warnings("q.straps keeps old tool names: 1 old tool call stays unchanged"))
    vim.cmd.enew()
  end)

  it("waits while the old tool is defined", function()
    registry.define({ name = "tool.collab_read", kind = "tool", doc = "old", capability = "read", input_schema = { type = "object" },
      source = "return function() return '' end" })
    local text = session({})
    local path = put("w.straps", text)
    migrations.check(state.open_session_file(put("opened.straps", text)))
    pass()
    registry.remove("tool.collab_read")
    assert.are.equal(text, get(path))
    assert(has(shown(vim.fn.bufnr("opened.straps")), '"name":"collab_read"'))
    pass()
    assert(has(get(path), '"name":"org_read"'), "the file counts as done")
    assert(#notes == 0 or not has(table.concat(notes, "\n"), "old tool names"), table.concat(notes, "\n"))
  end)
end)

describe("the pass over saved sessions", function()
  before_each(reset)

  it("changes old files, keeps their order and mode, and does nothing the second time", function()
    local first, second = put("1.straps", session({}), 9 * 86400), put("2.straps", session({}), 5 * 86400)
    assert(uv.fs_chmod(first, 416))
    local before = uv.fs_stat(first)
    pass()
    local after = uv.fs_stat(first)
    assert(has(get(first), "org_read") and has(get(second), "org_read"))
    assert.are.equal(416, after.mode % 512)
    assert.are.equal(before.mtime.sec, after.mtime.sec)
    assert(before.mtime.nsec ~= after.mtime.nsec, "the file time is the same")
    assert(has(table.concat(notes, "\n"), "new tool names in 2 saved sessions; 0 sessions and 0 calls"), table.concat(notes, "\n"))
    notes = {}
    pass()
    local again = uv.fs_stat(first)
    assert.are.same({ after.ino, after.ctime, after.mtime }, { again.ino, again.ctime, again.mtime })
    assert.are.same({}, notes)
    assert.are.equal(1, #migrations.backups())
  end)

  it("names the step and the tool in the health report when an input function fails", function()
    local path = put("f.straps", session({ system = "Hi.", calls = { { "fails", "{}" } } }))
    migrations.register({ id = "test/fails-1", tools = { fails = { to = "fails", input = function() error("/x/two.lua:3: first") end } } })
    pass()
    migrations.register({ id = "test/fails-1" })
    assert.are.equal("test/fails-1, fails: /x/two.lua:3: first", migrations.status().named[path])
  end)

  it("announces after a quit during the pass what was changed before", function()
    for i = 1, 5 do put(i .. ".straps", session({})) end
    put("6.straps", (session({}):gsub("go on", "go \255 on")))
    local one, defer, gaps, next_step = fresh(STEP), vim.defer_fn, {}, nil
    vim.defer_fn = function(action, delay)
      if delay == 1000 or delay >= 5000 then return defer(action, delay) end
      gaps[#gaps + 1] = delay
      if #gaps < 3 then return defer(action, delay) end
      next_step = action
    end
    vim.api.nvim_list_uis = function() return { {} } end
    one.run()
    assert(vim.wait(9000, function() return #gaps == 3 end, 5))
    vim.api.nvim_list_uis = uis
    vim.defer_fn = defer
    assert.are.same({ 5, 5, 5 }, gaps)
    assert.are.same({}, notes)
    vim.api.nvim_exec_autocmds("VimLeavePre", { group = "straps_migration_pass" })
    next_step()
    assert.are.equal(3, vim.iter(vim.fn.readdir(sessions)):fold(0, function(count, name)
      return count + (has(get(sessions .. "/" .. name), "org_read") and 1 or 0)
    end) + (vim.tbl_count(one.status().named)))
    local record = vim.json.decode(get(vim.fn.stdpath("data") .. "/straps/migrations/record.json"))
    assert.are.equal(3, record.unreported.changed + record.unreported.failed)
    local ffi = require("ffi")
    for fd = 3, 200 do
      if uv.fs_readlink("/proc/self/fd/" .. fd) == vim.fn.stdpath("data") .. "/straps/migrations/lock" then ffi.C.flock(fd, 8) end
    end
    pass_of(fresh(STEP))
    assert(#notes == 1 and has(notes[1], "in 5 saved sessions; 1 session and 0 calls"), vim.inspect(notes))
    notes = {}
    put("7.straps", session({}))
    pass_of(fresh(STEP))
    assert(#notes == 1 and has(notes[1], "in 1 saved session; 0 sessions"), vim.inspect(notes))
  end)

  it("keeps the counts when Neovim quits during the question to other Neovims", function()
    put("r.straps", session({}))
    local folder = vim.fn.stdpath("data") .. "/straps/migrations"
    vim.fn.mkdir(folder, "p")
    vim.fn.writefile({ '{"unreported": {"changed": 7, "failed": 0, "kept": 0}}' }, folder .. "/record.json")
    local one, answer = fresh(STEP), nil
    one.ask_peers = function(done) answer = done end
    vim.api.nvim_list_uis = function() return { {} } end
    one.run()
    vim.api.nvim_list_uis = uis
    vim.api.nvim_exec_autocmds("VimLeavePre", { group = "straps_migration_pass" })
    answer(nil, "no answer")
    assert.are.equal(7, vim.json.decode(get(folder .. "/record.json")).unreported.changed)
    assert.are.same({}, notes)
  end)

  it("says nothing about a session that is deleted during the pass", function()
    local path = put("r.straps", session({}))
    local ask = migrations.ask_peers
    migrations.ask_peers = function(done)
      os.remove(path)
      done({})
    end
    pass()
    migrations.ask_peers = ask
    assert.are.same({}, notes)
    assert.are.same({}, migrations.status().named)
  end)

  it("ends after an error that belongs to no file", function()
    local text = session({})
    for i = 1, 3 do put(i .. ".straps", text) end
    local list, ask = vim.api.nvim_list_bufs, migrations.ask_peers
    migrations.ask_peers = function(done)
      vim.api.nvim_list_bufs = function() error("no list") end
      done({})
    end
    pass()
    vim.api.nvim_list_bufs, migrations.ask_peers = list, ask
    for i = 1, 3 do assert.are.equal(text, get(sessions .. "/" .. i .. ".straps")) end
    assert(#notes == 1 and has(notes[1], "the migration stopped: no list"), vim.inspect(notes))
  end)

  it("does nothing while every step waits for its old tool", function()
    put("r.straps", session({}))
    registry.define({ name = "tool.held_old", kind = "tool", doc = "old", capability = "read", input_schema = { type = "object" },
      source = "return function() return '' end" })
    pass_of(fresh({ id = "test/held-2", tools = { held_old = { to = "held_new" } } }))
    registry.remove("tool.held_old")
    assert.are.equal(nil, uv.fs_stat(vim.fn.stdpath("data") .. "/straps/migrations"))
  end)

  it("finds sessions in a folder whose name holds pattern characters", function()
    local folder, session_dir = scratch .. "/a[b]{c}*", state.session_dir
    vim.fn.mkdir(folder, "p")
    os.rename(put("r.straps", session({})), folder .. "/r.straps")
    state.session_dir = function() return folder end
    pass()
    state.session_dir = session_dir
    assert(has(get(folder .. "/r.straps"), "org_read"))
  end)

  it("does not start on a system without the calls for the lock and the time limit, and health says so", function()
    local text = session({})
    local path, ffi = put("r.straps", text), package.loaded.ffi
    local function missing(_, name) error("missing symbol: " .. name) end
    package.loaded.ffi = { cdef = function() end, C = setmetatable({}, { __index = missing }) }
    pass()
    local report = health_report()
    package.loaded.ffi = ffi
    assert.are.equal(text, get(path))
    assert.are.same({}, notes)
    assert(has(report, "this system cannot ask other Neovims safely: missing symbol: flock"), report)
  end)

  it("reads a finished file again only after it changed", function()
    local path = put("r.straps", session({}))
    pass()
    local open, reads = io.open, 0
    io.open = function(name, mode) if name == path then reads = reads + 1 end return open(name, mode) end
    pass()
    io.open = open
    assert.are.equal(0, reads)
    put("r.straps", session({}))
    pass()
    assert(has(get(path), '"name":"org_read"'))
  end)

  it("leaves files of the last day and files that are open here", function()
    local text = session({})
    local recent, open = put("n.straps", text, 60), put("o.straps", text)
    vim.cmd.edit(vim.fn.fnameescape(open))
    pass()
    assert.are.equal(text, get(recent))
    assert.are.equal(text, get(open))
    assert(uv.fs_unlink(open))
    local ask = migrations.ask_peers
    migrations.ask_peers = function() error("a pass without old files asks other Neovims") end
    pass()
    migrations.ask_peers = ask
    assert.are.equal(nil, migrations.status().waiting)
    vim.cmd.enew()
  end)

  local function reads_of(part, action)
    local open, reads = io.open, 0
    io.open = function(name, mode)
      if vim.endswith(name, part) and mode == "rb" then reads = reads + 1 end
      return open(name, mode)
    end
    action()
    io.open = open
    return reads
  end

  it("does not read a finished file again when one step registers late", function()
    local path = put("r.straps", session({}))
    local late = { id = "test/late-1", tools = { late_old = { to = "late_new" } } }
    pass_of(fresh(STEP))
    assert.are.equal(1, reads_of("/r.straps", function() pass_of(fresh(STEP, late)) end))
    assert.are.equal(0, reads_of("/r.straps", function() pass_of(fresh(STEP)) end))
    assert.are.equal(0, reads_of("/r.straps", function() pass_of(fresh(late, STEP)) end))
    assert(has(get(path), "org_read"))
  end)

  it("holds back only the step whose old tool is still defined", function()
    local other = { id = "test/held-1", tools = { held_old = { to = "held_new" } } }
    local path = put("r.straps", session({ calls = { { "collab_read", "{}" }, { "held_old", "{}" } } }))
    registry.define({ name = "tool.held_old", kind = "tool", doc = "old", capability = "read", input_schema = { type = "object" },
      source = "return function() return '' end" })
    pass_of(fresh(STEP, other))
    registry.remove("tool.held_old")
    local text = get(path)
    assert(has(text, '"name":"org_read"') and has(text, '"name":"held_old"'), text)
    pass_of(fresh(STEP, other))
    assert(has(get(path), '"name":"held_new"'), get(path))
  end)

  it("writes the record during a long pass", function()
    for i = 1, 201 do put(i .. ".straps", session({})) end
    local rename, sizes = uv.fs_rename, {}
    uv.fs_rename = function(from, to)
      if has(to, "record.json") then sizes[#sizes + 1] = vim.tbl_count(vim.json.decode(get(from)).files) end
      return rename(from, to)
    end
    pass()
    uv.fs_rename = rename
    assert.are.same({ 1, 201 }, sizes)
  end)

  it("reads the record once for a list of texts", function()
    assert.are.equal(0, reads_of("record.json", function() for _ = 1, 5 do migrations.names_old("collab_read") end end))
  end)

  it("runs again when a run is asked for during the pass", function()
    put("r.straps", session({}))
    local path, ask = sessions .. "/later.straps", migrations.ask_peers
    migrations.ask_peers = function(done)
      migrations.ask_peers = ask
      put("later.straps", session({}))
      migrations.run()
      done({})
    end
    vim.api.nvim_list_uis = function() return { {} } end
    migrations.run()
    local done = vim.wait(5000, function() return has(get(path), '"name":"org_read"') and not migrations.running() end, 10)
    vim.api.nvim_list_uis = uis
    assert(done, get(path))
  end)

  it("does not run before setup", function()
    local provider = registry.get("fn.provider")
    registry.remove("fn.provider")
    put("r.straps", session({}))
    pass()
    registry.define({ name = provider.name, kind = "fn", doc = provider.doc, source = provider.source })
    assert.are.equal(nil, uv.fs_stat(vim.fn.stdpath("data") .. "/straps/migrations"))
  end)

  it("syncs the backup, the list, the new file and their folders before it goes on", function()
    local path = put("r.straps", session({}))
    local names, log, original = {}, {}, {}
    for _, name in ipairs({ "fs_open", "fs_mkstemp", "fs_fsync", "fs_rename" }) do original[name] = uv[name] end
    uv.fs_open = function(name, ...)
      local fd, err = original.fs_open(name, ...)
      if fd then names[fd] = name end
      return fd, err
    end
    uv.fs_mkstemp = function(template)
      local fd, name = original.fs_mkstemp(template)
      names[fd] = "new file"
      return fd, name
    end
    uv.fs_fsync = function(fd)
      log[#log + 1] = vim.fs.basename(names[fd])
      return original.fs_fsync(fd)
    end
    uv.fs_rename = function(from, to)
      log[#log + 1] = "rename " .. vim.fs.basename(to)
      return original.fs_rename(from, to)
    end
    pass()
    for name, fn in pairs(original) do uv[name] = fn end
    local folder = migrations.backups()[1].name
    assert.are.same({ "backups", "1-r.straps", "manifest.jsonl", folder, "new file", "rename r.straps", "sessions",
      "new file", "rename record.json", "migrations" }, log)
    assert(has(get(path), "org_read"))
  end)

  it("runs after a setup that comes later", function()
    local path = put("v.straps", session({}))
    vim.api.nvim_list_uis = function() return { {} } end
    straps.setup({})
    local done = vim.wait(4000, function() return has(get(path), "org_read") and not migrations.running() end, 20)
    vim.api.nvim_list_uis = uis
    assert(done, "setup starts no pass")
  end)

  it("never runs without a UI", function()
    local text = session({})
    local path = put("h.straps", text)
    migrations.run()
    vim.wait(100)
    assert.are.equal(text, get(path))
    assert.are.equal(nil, uv.fs_stat(vim.fn.stdpath("data") .. "/straps/migrations"))
  end)

  it("names a file that it cannot change, once, and changes the others", function()
    local broken, fine = put("b.straps", (session({}):gsub("go on", "go \255 on"))), put("f.straps", session({}))
    local locked = put("l.straps", session({}))
    assert(uv.fs_chmod(locked, 256))
    local bytes = get(broken)
    pass()
    assert(has(get(fine), "org_read"))
    assert.are.equal(bytes, get(broken))
    assert(has(get(locked), '"name":"collab_read"'))
    assert(#notes == 1 and has(notes[1], "new tool names in 1 saved session; 2 sessions and 0 calls keep old names"), vim.inspect(notes))
    local named = migrations.status().named
    assert(has(named[broken], "it holds bytes that are not UTF-8") and has(named[locked], "it is read-only"), vim.inspect(named))
    notes = {}
    pass()
    assert.are.same({}, notes)
    assert(uv.fs_unlink(broken) and uv.fs_unlink(fine))
    pass()
    assert.are.equal(nil, migrations.status().named[broken])
    assert(not has(get(vim.fn.stdpath("data") .. "/straps/migrations/record.json"), "f.straps"), "a deleted file stays in the record")
  end)

  it("leaves a file that changes meanwhile, and a file when the disk is full, and keeps a copy only of the first", function()
    local moving, full = put("m.straps", session({ calls = { { "moving", "{}" } } })), put("z.straps", session({}))
    local bytes = get(full)
    migrations.register({ id = "test/moving-1", tools = { moving = { to = "moving", input = function()
      put("m.straps", "newer text\n")
      return { a = 1 }
    end } } })
    local write = uv.fs_write
    uv.fs_write = function(fd, data, at)
      if #data == #migrations.rewrite(bytes) then return nil, "ENOSPC: no space left on device" end
      return write(fd, data, at)
    end
    pass()
    uv.fs_write = write
    migrations.register({ id = "test/moving-1", tools = {} })
    assert.are.equal("newer text\n", get(moving))
    assert.are.equal(bytes, get(full))
    local named = migrations.status().named
    assert(has(named[moving], "it changed meanwhile") and has(named[full], "ENOSPC"), vim.inspect(named))
    assert.are.same({}, vim.fn.glob(sessions .. "/*.straps.*", true, true))
    local kept = migrations.backups()
    assert(#kept == 1 and #kept[1].entries == 1 and kept[1].entries[1].path == moving, vim.inspect(kept))
  end)

  it("makes no backup when the folder is read-only or the disk is almost full, and says so once", function()
    local path = put("r.straps", session({}))
    local statfs = uv.fs_statfs
    local function full() return { bavail = 10, bsize = 4096 } end
    for reason, change in pairs({ ["its folder is read-only"] = function(on) uv.fs_chmod(sessions, on and 320 or 448) end,
      ["the disk is almost full"] = function(on) uv.fs_statfs = on and full or statfs end }) do
      notes = {}
      change(true)
      pass()
      pass()
      change(false)
      assert(#notes == 1 and has(notes[1], "1 session and 0 calls keep old names"), vim.inspect(notes))
      assert.are.equal(reason, migrations.status().named[path])
      assert.are.same({}, migrations.backups())
    end
    for _, sessions_full in ipairs({ false, true }) do
      uv.fs_statfs = function(folder) return (folder == sessions) == sessions_full and full() or statfs(folder) end
      notes = {}
      vim.fn.delete(vim.fn.stdpath("data") .. "/straps/migrations", "rf")
      pass()
      uv.fs_statfs = statfs
      assert.are.equal("the disk is almost full", migrations.status().named[path])
    end
    assert(has(get(path), '"name":"collab_read"'))
  end)

  it("keeps the backups of the other files when one entry of the list is written in part", function()
    local text = session({})
    for _, name in ipairs({ "a", "b", "c" }) do put(name .. ".straps", text) end
    local write, entries = uv.fs_write, 0
    uv.fs_write = function(fd, data, at)
      entries = entries + (at == -1 and 1 or 0)
      if at ~= -1 or entries ~= 2 then return write(fd, data, at) end
      write(fd, data:sub(1, 60), -1)
      return nil, "ENOSPC: no space left on device"
    end
    pass()
    uv.fs_write = write
    assert.are.equal(3, entries)
    local first = migrations.backups()[1]
    assert.are.equal(2, #first.entries)
    assert.are.same({}, first.damaged)
    assert.are.equal(3, #vim.fn.readdir(first.dir), "the copy of the unchanged file is still there")
    pass()
    local restored = 0
    for _, one in ipairs(migrations.backups()) do restored = restored + migrations.restore(one.name) end
    assert.are.equal(3, restored)
    for _, name in ipairs({ "a", "b", "c" }) do assert.are.equal(text, get(sessions .. "/" .. name .. ".straps")) end
  end)

  it("keeps no copy when the list cannot be written, also if the file changes then", function()
    local path = put("r.straps", session({}))
    local write = uv.fs_write
    uv.fs_write = function(fd, data, at)
      if at ~= -1 then return write(fd, data, at) end
      put("r.straps", "newer text\n")
      return nil, "ENOSPC: no space left on device"
    end
    pass()
    uv.fs_write = write
    assert.are.equal("newer text\n", get(path))
    assert.are.same({}, migrations.backups())
  end)

  it("leaves a file that is saved after the list was made", function()
    local path = put("a.straps", session({}))
    local ask = migrations.ask_peers
    migrations.ask_peers = function(done)
      put("a.straps", session({}), 5)
      done({})
    end
    pass()
    migrations.ask_peers = ask
    assert.are.equal(session({}), get(path))
    local time = os.time
    os.time = function(...) return time(...) + (... and 0 or 2 * 86400) end
    pass()
    os.time = time
    assert(has(get(path), '"name":"org_read"'), "the file counts as done")
  end)

  it("does not count a file as done that another program writes right after the change", function()
    local path, rename = put("a.straps", session({})), uv.fs_rename
    uv.fs_rename = function(from, to)
      local ok, err = rename(from, to)
      if to == path then put("a.straps", session({})) end
      return ok, err
    end
    pass()
    uv.fs_rename = rename
    assert(has(get(path), '"name":"collab_read"'))
    pass()
    assert(has(get(path), '"name":"org_read"'), "the file counts as done")
  end)

  it("changes a file with a name of 255 bytes", function()
    local path = put(("n"):rep(248) .. ".straps", session({}))
    pass()
    assert(has(get(path), '"name":"org_read"'), vim.inspect(notes))
    assert.are.equal(1, (migrations.restore(migrations.backups()[1].name)))
    assert.are.equal(session({}), get(path))
  end)

  it("counts the calls that stay unchanged", function()
    local call = { "collab_edit", '{"old_text": "a", "n": 1, "n": 2}' }
    put("a.straps", session({ system = "Hi.", calls = { call, call } }))
    pass()
    assert(has(table.concat(notes, "\n"), "2 calls keep old names"), vim.inspect(notes))
    notes = {}
    pass()
    assert.are.same({}, notes)
    put("a.straps", get(sessions .. "/a.straps") .. "more\n")
    pass()
    assert(#notes == 1 and has(notes[1], "in 0 saved sessions; 0 sessions and 2 calls"), vim.inspect(notes))
  end)

  it("changes the target of a symbolic link and keeps the link", function()
    local target = scratch .. "/target.straps"
    os.rename(put("t.straps", session({})), target)
    assert(uv.fs_symlink(target, sessions .. "/link.straps"))
    pass()
    assert.are.equal("link", uv.fs_lstat(sessions .. "/link.straps").type)
    assert(has(get(target), "org_read"))
  end)

  it("does nothing while another process holds the lock", function()
    local text = session({})
    local path = put("k.straps", text)
    vim.fn.mkdir(vim.fn.stdpath("data") .. "/straps/migrations", "p")
    local lock = vim.fn.stdpath("data") .. "/straps/migrations/lock"
    if vim.fn.executable("flock") == 0 then return pending("the program flock is missing") end
    local holder = vim.system({ "flock", "--no-fork", lock, "sleep", "20" })
    assert(vim.wait(3000, function() return vim.system({ "flock", "-n", lock, "true" }):wait().code == 1 end, 20))
    vim.api.nvim_list_uis = function() return { {} } end
    migrations.run()
    vim.wait(200)
    vim.api.nvim_list_uis = uis
    holder:kill(9)
    assert.are.equal(text, get(path))
  end)
end)

describe("another Neovim", function()
  local peer, address
  before_each(function()
    reset()
    address = scratch .. "/run/nvim.peer"
    peer = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "--listen", address })
    assert(vim.wait(5000, function() return uv.fs_stat(address) ~= nil end, 10), "the other Neovim did not start")
  end)
  after_each(function()
    peer:kill(9)
    peer:wait()
    os.remove(address)
  end)

  local function tell(expression)
    return vim.system({ vim.v.progpath, "--server", address, "--remote-expr", expression }, { text = true }):wait(5000)
  end

  it("keeps the sessions that it has open", function()
    local text = session({})
    local open, other = put("p.straps", text), put("q.straps", text)
    tell(("execute('edit %s')"):format(open))
    pass()
    assert.are.equal(text, get(open))
    assert(has(get(other), "org_read"))
  end)

  it("keeps the session that it has open when a command names it, and lets go of it after that", function()
    local text = session({})
    local path = put("p.straps", text)
    vim.cmd("runtime plugin/straps.lua")
    local function migrate()
      notes = {}
      vim.cmd("StrapsMigrateTranscripts p.straps")
      assert(vim.wait(9000, function() return #notes > 0 end, 5), "no message")
      return notes[1]
    end
    tell(("execute('edit %s')"):format(path))
    assert.are.equal("straps: p.straps was not migrated: another Neovim has it open", migrate())
    assert.are.equal(text, get(path))
    tell("execute('bwipeout')")
    assert.are.equal("straps: p.straps has new tool names", migrate())
  end)

  it("keeps a session whose buffer it unloaded during a run", function()
    local text = session({})
    local path = put("p.straps", text)
    tell(("execute('badd %s')"):format(path))
    pass()
    assert(has(get(path), "org_read"), "a listed session that is not loaded and has no run is kept")
    put("p.straps", text)
    tell([[execute("lua package.loaded['straps.loop'] = { running_sessions = function() return { vim.fn.bufnr('p.straps') } end }")]])
    pass()
    assert.are.equal(text, get(path))
  end)

  it("keeps a session that it has open through a symbolic link", function()
    local text = session({})
    local path, link = put("p.straps", text), scratch .. "/other-name.straps"
    os.remove(link)
    assert(uv.fs_symlink(path, link))
    local names, system = vim.mpack.encode({ link }), vim.system
    vim.system = function(command, opts, done)
      return system({ "printf", "%s", "ok " .. vim.base64.encode(names) }, opts, done)
    end
    pass()
    vim.system = system
    assert.are.equal(text, get(path))
  end)

  local function ask_child(before, limit)
    local script = scratch .. "/child.lua"
    vim.fn.writefile({ before or "", ("dofile(%q)"):format(root .. "/lua/straps/migration_peers.lua") }, script)
    local command = { vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-n", "-l", script }
    return vim.system(command, { text = true }):wait(limit or 5000)
  end

  local function names_of(result)
    return vim.mpack.decode(vim.base64.decode(assert(result.stdout:match("^ok (%S+)$"), vim.inspect(result))))
  end

  it("does not meet the child of another question", function()
    local answers = {}
    for i = 1, 6 do migrations.ask_peers(function(open, problem) answers[#answers + 1] = open and "ok" or i .. ": " .. problem end) end
    assert(vim.wait(9000, function() return #answers == 6 end, 5), "no answer")
    assert.are.same({ "ok", "ok", "ok", "ok", "ok", "ok" }, answers)
  end)

  it("is asked also when the name of a temporary file is too long for a socket", function()
    local tempname, result = vim.fn.tempname, nil
    vim.fn.tempname = function() return scratch .. "/" .. ("x"):rep(150) end
    migrations.ask_peers(function(open, problem) result = open or problem end)
    vim.fn.tempname = tempname
    assert(vim.wait(9000, function() return result ~= nil end, 5))
    assert.are.same({}, result)
  end)

  it("names only loaded sessions to the child", function()
    local open, listed = put("p.straps", session({})), put("q.straps", session({}))
    vim.fn.writefile({ "secret" }, scratch .. "/letter.txt")
    tell(("execute('edit %s | badd %s | split %s')"):format(open, listed, scratch .. "/letter.txt"))
    assert.are.same({ open }, names_of(ask_child()))
  end)

  it("is found among sockets of other programs, which are not asked", function()
    local other = assert(uv.new_pipe())
    local asked = 0
    assert(other:bind(scratch .. "/run/bus"))
    other:listen(8, function() asked = asked + 1 end)
    local result = ask_child(nil, 4000)
    other:close()
    os.remove(scratch .. "/run/bus")
    assert.are.same({}, names_of(result))
    assert.are.equal(0, asked)
  end)

  it("that ends while the child looks for it does not count", function()
    local gone = scratch .. "/run/nvim.gone"
    assert.are.same({}, names_of(ask_child(("vim.fs.find = function() return { %q } end"):format(gone))))
  end)

  it("is not asked by a child that cannot limit its time", function()
    local result = ask_child("package.loaded.ffi = { cdef = function() error('no such call') end }")
    assert(result.stdout:find("^no the system call alarm is missing: .*no such call"), vim.inspect(result))
    assert.are.equal("", result.stderr)
  end)

  it("that is stopped does not keep the child alive after this one has quit", function()
    tell("1")
    uv.kill(peer.pid, "sigstop")
    local started = uv.hrtime()
    local result = ask_child(nil, 9000)
    uv.kill(peer.pid, "sigcont")
    assert(result.signal == 14, vim.inspect(result))
    assert((uv.hrtime() - started) / 1e9 < 8)
  end)

  it("cannot hold up the pass through a child that does not end", function()
    local text = session({})
    local path, system, child = put("s.straps", text), vim.system, nil
    vim.system = function(_, opts, done)
      child = { pid = system({ "sh", "-c", "trap '' TERM; echo 'asking /run/nvim.7' >&2; kill -STOP $$" }, opts, done).pid }
      function child:kill(signal) self.signal = signal end
      return child
    end
    pass()
    vim.system = system
    uv.kill(child.pid, "sigkill")
    assert.are.equal(9, child.signal)
    assert.are.equal("/run/nvim.7: no answer", migrations.status().waiting)
    assert.are.equal(text, get(path))
    pass()
    assert(has(get(path), "org_read"), "the lock is still held")
  end)

  it("that is not listed does not write the old text back over a change of the same size", function()
    local text = session({ system = "Hi.", calls = { { "same_old", "{}" } } })
    local path = put("u.straps", text)
    local elsewhere = vim.fn.tempname()
    vim.fn.mkdir(elsewhere, "p", 448)
    local job = vim.fn.jobstart({ vim.v.progpath, "--embed", "--headless", "-u", "NONE" },
      { rpc = true, env = { XDG_RUNTIME_DIR = elsewhere } })
    vim.rpcrequest(job, "nvim_exec_lua", ([[
      vim.opt.rtp:prepend(%q)
      vim.notify = function() end
      _G.buf = require("straps.state").open_session_file(%q)
    ]]):format(root, path), {})
    migrations.register({ id = "test/same-1", tools = { same_old = { to = "same_new" } } })
    pass()
    migrations.register({ id = "test/same-1", tools = {} })
    local changed = get(path)
    assert(has(changed, '"name":"same_new"'), changed)
    local problem = vim.rpcrequest(job, "nvim_exec_lua", [[
      vim.api.nvim_buf_set_lines(_G.buf, -1, -1, false, { "typed" })
      require("straps.state").persist(_G.buf)
      return vim.b[_G.buf].straps_save_error
    ]], {})
    vim.fn.jobstop(job)
    assert(type(problem) == "string" and has(problem, "changed in another process"), tostring(problem))
    assert.are.equal(changed, get(path))
  end)

  it("that does not answer stops the pass without blocking this one", function()
    local text = session({})
    local path = put("s.straps", text)
    vim.system({ vim.v.progpath, "--server", address, "--remote-expr", "luaeval('vim.uv.sleep(20000)')" })
    vim.wait(300)
    local longest, last = 0, uv.hrtime()
    local timer = uv.new_timer()
    timer:start(0, 10, function()
      longest, last = math.max(longest, uv.hrtime() - last), uv.hrtime()
    end)
    vim.api.nvim_list_uis = function() return { {} } end
    migrations.run()
    assert(vim.wait(9000, function() return not migrations.running() end, 10), "the pass did not end")
    vim.api.nvim_list_uis = uis
    timer:close()
    assert(longest < 5e8, "blocked for " .. longest / 1e6 .. " ms")
    assert.are.equal(text, get(path))
    assert.are.equal(address .. ": no answer", migrations.status().waiting)
    assert.are.same({}, migrations.backups())
  end)

  it("is not asked when it is this one", function()
    local path = put("t.straps", session({}))
    vim.system({ vim.v.progpath, "--server", address, "--remote-expr", "luaeval('vim.uv.sleep(20000)')" })
    vim.wait(300)
    local list = vim.fn.serverlist
    vim.fn.serverlist = function() return { address } end
    pass()
    vim.fn.serverlist = list
    assert(has(get(path), "org_read"), tostring(migrations.status().waiting))
  end)

  it("that answers with an error stops the pass", function()
    local text = session({})
    local path = put("s.straps", text)
    vim.fn.writefile(vim.split(([[
      local server = vim.uv.new_pipe()
      server:bind(%q)
      server:listen(8, function()
        local client = vim.uv.new_pipe()
        server:accept(client)
        client:read_start(function(_, data)
          if data then client:write(vim.mpack.encode({ 1, vim.mpack.decode(data)[2], { 0, "broken" }, vim.NIL })) end
        end)
      end)
      vim.wait(20000)
    ]]):format(scratch .. "/run/nvim.broken"), "\n"), scratch .. "/broken.lua")
    local job = vim.fn.jobstart({ vim.v.progpath, "--headless", "-u", "NONE", "-l", scratch .. "/broken.lua" })
    assert(vim.wait(5000, function() return uv.fs_stat(scratch .. "/run/nvim.broken") ~= nil end, 10))
    pass()
    vim.fn.jobstop(job)
    os.remove(scratch .. "/run/nvim.broken")
    assert.are.equal(text, get(path))
    local waiting = tostring(migrations.status().waiting)
    assert(has(waiting, "nvim.broken: ") and has(waiting, ": broken"), waiting)
    pass()
    assert.are.equal(nil, migrations.status().waiting)
    assert(has(get(path), "org_read"))
  end)

  it("whose session has a name that is not UTF-8 keeps it", function()
    local text = session({})
    local path = put("caf\233.straps", text)
    tell([[execute("edit " .. fnameescape(glob("]] .. sessions .. [[/caf*.straps")))]])
    pass()
    assert.are.equal(text, get(path))
    assert.are.equal(nil, migrations.status().waiting)
  end)

  it("that has ended and left its socket does not stop the pass", function()
    local path = put("g.straps", session({}))
    peer:kill(9)
    peer:wait()
    assert(uv.fs_stat(address), "the socket is gone")
    pass()
    assert(has(get(path), "org_read"), tostring(migrations.status().waiting))
  end)

  it("cannot be asked: the pass ends and frees the lock", function()
    local path = put("v.straps", session({}))
    local system = vim.system
    vim.system = function() error("ENOENT: no such file or directory (cmd): 'nvim'") end
    pass()
    vim.system = system
    assert(has(tostring(migrations.status().waiting), "ENOENT"), migrations.status().waiting)
    pass()
    assert(has(get(path), "org_read"))
  end)
end)

describe("restoring", function()
  before_each(reset)

  it("puts the old bytes back and does not change them again", function()
    local text = session({})
    local path, used = put("1.straps", text), put("2.straps", text)
    pass()
    local file = assert(io.open(used, "a"))
    file:write("more\n")
    file:close()
    local count, left, used_since = migrations.restore(migrations.backups()[1].name)
    assert.are.equal(1, count)
    assert(#left == 0 and used_since[uv.fs_realpath(used)], vim.inspect({ left, used_since }))
    assert.are.equal(text, get(path))
    assert(has(get(used), "more"))
    pass()
    migrations.check(state.open_session_file(path))
    assert.are.equal(text, get(path))
    assert(has(table.concat(vim.api.nvim_buf_get_lines(vim.fn.bufnr("1.straps"), 0, -1, false), "\n"), '"name":"collab_read"'))
  end)

  it("asks before it replaces a file that changed since then or was cut off, and keeps a copy", function()
    local text = session({})
    local path = put("1.straps", text)
    pass()
    local name, cut = migrations.backups()[1].name, get(path):sub(1, 100)
    put("1.straps", cut)
    local confirm, asked, answer = vim.fn.confirm, {}, 2
    vim.fn.confirm = function(question, _, default)
      asked[#asked + 1] = question
      assert(default == 2, "Yes is the default")
      return answer
    end
    notes = {}
    migrations.restore_command(name)
    local kept_file, kept_note = get(path), notes[1]
    answer = 1
    migrations.restore_command(name)
    vim.fn.confirm = confirm
    assert.are.equal(cut, kept_file)
    assert(has(kept_note, "restored 0 sessions") and has(kept_note, "changed since then: 1.straps"), kept_note)
    assert(#asked == 2 and has(asked[1], "1.straps"), vim.inspect(asked))
    assert.are.equal(text, get(path))
    assert(has(notes[2], "restored 1 session"), notes[2])
    local copies = vim.tbl_map(function(one) return get(one.dir .. "/" .. one.entries[1].file) end, migrations.backups())
    assert(#copies == 2 and vim.list_contains(copies, cut), vim.inspect(copies))
  end)

  it("refuses a read-only file and a file with a second name", function()
    local locked, linked = put("1.straps", session({})), put("2.straps", session({}))
    pass()
    assert(uv.fs_chmod(locked, 256) and uv.fs_link(linked, sessions .. "/2.txt"))
    local count, left = migrations.restore(migrations.backups()[1].name)
    local text = table.concat(left, "\n")
    assert.are.equal(0, count)
    assert(has(text, "1.straps: it is read-only") and has(text, "2.straps: it has a second name on disk"), text)
    assert(has(get(locked), "org_read") and has(get(linked), "org_read"))
  end)

  local first = { id = "r/1", tools = { collab_read = { to = "org_read" } }, paragraphs = { { old = "# N\none", new = "# N\ntwo" } } }
  local second = { id = "r/2", tools = { org_read = { to = "book_read" } },
    paragraphs = { { old = "# N\none", new = "# N\nthree" }, { old = "# N\ntwo", new = "# N\nthree" } } }

  local function with_answer(answer, action)
    local confirm, asked = vim.fn.confirm, {}
    vim.fn.confirm = function(question)
      asked[#asked + 1] = question
      return answer
    end
    action()
    vim.fn.confirm = confirm
    return asked
  end

  it("asks when work lies between two steps in one folder, and names the backup that holds it", function()
    local text = session({ system = "# N\none" })
    local path, one = put("1.straps", text), fresh(first)
    pass_of(one)
    local work = get(path) .. "work between the steps\n"
    put("1.straps", work)
    one.register(second)
    pass_of(one)
    local folder, present = one.backups()[2].name, get(path)
    assert.are.equal(folder .. "/2", one.backups()[1].name)
    local asked = with_answer(2, function() one.restore_command(folder) end)
    assert(#asked == 1 and has(asked[1], "1.straps: later work is in the backup " .. folder .. "/2"), vim.inspect(asked))
    assert(has(notes[#notes], "changed since then: 1.straps: later work is in the backup " .. folder .. "/2"), notes[#notes])
    assert.are.equal(present, get(path))
    asked = with_answer(1, function() one.restore_command(folder .. "/2") end)
    assert.are.same({}, asked)
    assert.are.equal(work, get(path))
    asked = with_answer(1, function() one.restore_command(folder) end)
    assert.are.equal(1, #asked)
    assert.are.equal(text, get(path))
  end)

  it("does not ask when two steps follow each other without work", function()
    local text = session({ system = "# N\none" })
    local path, one = put("1.straps", text), fresh(first)
    pass_of(one)
    one.register(second)
    pass_of(one)
    assert.are.equal(1, #one.backups())
    assert.are.same({}, with_answer(2, function() one.restore_command(one.backups()[1].name) end))
    assert.are.equal(text, get(path))
  end)

  it("marks the steps of later backups too, and names only backups with work", function()
    local text = session({ system = "# N\none" })
    local path = put("1.straps", text)
    pass_of(fresh(first))
    vim.wait(1100)
    local two = fresh(first, second)
    pass_of(two)
    local older = two.backups()[2].name
    local asked = with_answer(1, function() two.restore_command(older) end)
    assert(#asked == 1 and has(asked[1], "\n1.straps\n"), vim.inspect(asked))
    assert.are.equal(text, get(path))
    pass_of(fresh(first, second))
    assert.are.equal(text, get(path))
  end)

  it("skips and names damaged entries of the list, and restores the others", function()
    local text = session({})
    for i = 1, 11 do put(i .. ".straps", text) end
    pass()
    local one = migrations.backups()[1]
    local lines = {}
    for line in get(one.dir .. "/manifest.jsonl"):gmatch("[^\n]+") do lines[#lines + 1] = vim.json.decode(line) end
    table.sort(lines, function(a, b) return #a.path < #b.path or #a.path == #b.path and a.path < b.path end)
    lines[1].before = nil
    lines[2].steps = 7
    lines[3].file = "9-missing.straps"
    lines[4].time = { sec = 1 }
    lines[5].path = nil
    lines[6].file = "../" .. one.name .. "/" .. lines[6].file
    lines[7].made = "now"
    lines[9].file, lines[10].file = "", ".."
    local file = assert(io.open(one.dir .. "/manifest.jsonl", "w"))
    for i, line in ipairs(lines) do
      file:write("\n", (vim.json.encode(line):gsub('"made":[%d.e+]+', i == 11 and '"made":NaN' or "%0")), "\n")
    end
    file:write('{"path": "/x')
    file:close()
    local count, left = migrations.restore(one.name)
    assert.are.equal(1, count)
    assert.are.equal(text, get(sessions .. "/8.straps"))
    local function damaged(number, what) return ("line %d of manifest.jsonl is damaged (%s)"):format(2 * number, what) end
    local expected = { damaged(1, "1.straps"), damaged(2, "2.straps"), damaged(3, "3.straps, its copy is missing"), damaged(4, "4.straps"),
      damaged(5, "no path"), damaged(6, "6.straps"), damaged(7, "7.straps"), damaged(9, "9.straps, its copy is missing"),
      damaged(10, "10.straps, its copy is missing"), damaged(11, "11.straps"), "line 23 of manifest.jsonl is damaged (no JSON)" }
    assert.are.same(expected, left)
    local report = health_report()
    for _, part in ipairs(expected) do assert(has(report, "backup " .. one.name .. ": " .. part), report) end
  end)

  it("skips and names damaged entries of the record, and drops them", function()
    local text = session({})
    local path, restored = put("1.straps", text), put("2.straps", text)
    local record = vim.fn.stdpath("data") .. "/straps/migrations/record.json"
    vim.fn.mkdir(vim.fs.dirname(record), "p")
    local stat = uv.fs_stat(path)
    local known = { size = stat.size, sec = stat.mtime.sec, nsec = stat.mtime.nsec }
    local good = { files = {}, restored = { [restored] = { STEP.id } }, named = {} }
    for _, case in ipairs({
      { { files = { [path] = known } }, "1.straps" }, { { files = { [path] = 3 } }, "1.straps" }, { { files = 5 }, "files" },
      { { files = { [path] = vim.tbl_extend("force", known, { steps = { 1 } }) } }, "1.straps" },
      { { restored = { [path] = 5, [restored] = { STEP.id } } }, "1.straps" }, { { named = { [path] = {} } }, "1.straps" },
      { { unreported = 5 }, "unreported" }, { { unreported = { changed = 1, failed = "2", kept = 0 } }, "unreported" },
    }) do
      put("1.straps", text)
      notes = {}
      vim.fn.writefile({ vim.json.encode(vim.tbl_extend("force", good, case[1])) }, record)
      local report = health_report()
      assert(has(report, "damaged entries of the migration record: " .. case[2]), report)
      pass()
      assert(has(get(path), "org_read"), vim.inspect(case))
      assert.are.equal(text, get(restored))
      assert(has(notes[1], "skipped damaged entries of the migration record: " .. case[2]), vim.inspect(notes))
      assert.are.same({}, migrations.status().damaged)
    end
    for _, number in ipairs({ "NaN", "Infinity", "-Infinity" }) do
      vim.fn.writefile({ ('{"unreported": {"changed": %s, "failed": 0, "kept": 0}, "files": {"/x/1.straps": '
        .. '{"size": %s, "sec": 1, "nsec": 1, "steps": []}, "/x/2.straps": {"size": 1, "sec": 1, "nsec": %s, "steps": []}, '
        .. '"/x/3.straps": {"size": 1, "sec": %s, "nsec": 1, "steps": []}}}'):format(number, number, number, number) }, record)
      local damaged = migrations.status().damaged
      table.sort(damaged)
      assert.are.same({ "1.straps", "2.straps", "3.straps", "unreported" }, damaged)
    end
    assert(uv.fs_chmod(record, 0))
    assert.are.same({ "record.json" }, migrations.status().damaged)
    assert(uv.fs_chmod(record, 384))
    vim.fn.writefile({ "garbage" }, record)
    assert.are.same({ "record.json" }, migrations.status().damaged)
  end)

  it("loses no work in random sequences of passes, work, restarts, runs, restores and failed file calls", function()
    local calls = { "fs_open", "fs_write", "fs_fsync", "fs_mkstemp", "fs_fchmod", "fs_utime", "fs_rename", "fs_mkdir" }
    local real, random = {}, math.random
    for _, name in ipairs(calls) do real[name] = uv[name] end
    local function failing(at, action)
      for _, name in ipairs(calls) do
        uv[name] = function(...)
          at = at - 1
          if at ~= 0 then return real[name](...) end
          local fd, bytes, offset = ...
          if name == "fs_write" then real.fs_write(fd, bytes:sub(1, math.floor(#bytes / 2)), offset) end
          return nil, "ENOSPC: " .. name
        end
      end
      local ok, one, two, three = pcall(action)
      for _, name in ipairs(calls) do uv[name] = real[name] end
      return ok, one, two, three
    end
    math.randomseed(20261226)
    for sequence = 1, 60 do
      reset()
      local path, work, log = put("1.straps", session({ system = "# N\none" })), 0, {}
      local steps = { first }
      local one = fresh(first)
      local function works_in(text) return tonumber(text:match(".*work (%d+)\n") or 0) end
      for turn = 1, random(4, 12) do
        local choice, fault = random(9), random(3) == 1 and random(1, 40) or 0
        log[#log + 1] = choice .. (fault > 0 and " fault " .. fault or "")
        if choice <= 3 then
          if choice == 1 and #steps == 1 then
            steps[2] = second
            one.register(second)
          end
          failing(fault, function() pass_of(one) end)
        elseif choice <= 5 then
          work = work + 1
          put("1.straps", get(path) .. "work " .. work .. "\n", 2 * 86400 - turn)
        elseif choice == 6 then
          one = fresh(unpack(steps))
        elseif choice == 7 then
          vim.cmd.edit(path)
          failing(fault, function() one.check(vim.api.nvim_get_current_buf()) end)
          vim.cmd("silent noautocmd write")
          vim.cmd("bwipeout!")
          local time = os.time() - 2 * 86400 - turn
          uv.fs_utime(path, time, time)
        else
          local list = one.backups()
          if #list > 0 then
            local name = list[random(#list)].name
            local ok, _, _, used = failing(fault, function() return one.restore(name) end)
            if ok and used and next(used) and choice == 9 then failing(fault, function() one.restore(name, used) end) end
          end
        end
        local newest = works_in(get(path))
        for _, item in ipairs(one.backups()) do
          for _, entry in ipairs(item.entries) do newest = math.max(newest, works_in(get(item.dir .. "/" .. entry.file))) end
        end
        assert(newest == work, ("sequence %d lost work %d: %s"):format(sequence, work, table.concat(log, ", ")))
      end
    end
  end)

  it("leaves a session that is open", function()
    local path = put("1.straps", session({}))
    pass()
    vim.cmd.edit(vim.fn.fnameescape(path))
    local count, left = migrations.restore(migrations.backups()[1].name)
    vim.cmd.enew()
    assert.are.equal(0, count)
    assert(has(left[1], "it is open"), vim.inspect(left))
    assert(has(get(path), "org_read"))
  end)

  it("still applies a later step to a restored session", function()
    local path = put("1.straps", session({ calls = { { "collab_read", "{}" }, { "later_old", "{}" } } }))
    pass()
    migrations.restore(migrations.backups()[1].name)
    migrations.register({ id = "test/later-1", tools = { later_old = { to = "later_new" } } })
    pass()
    local text = get(path)
    assert(has(text, '"name":"collab_read"') and has(text, '"name":"later_new"'), text)
  end)

  it("frees the lock when there is no such backup", function()
    local path = put("1.straps", session({}))
    assert(not pcall(migrations.restore, "none"))
    pass()
    assert(has(get(path), "org_read"))
  end)

  it("leaves a file whose backup is damaged", function()
    local path = put("1.straps", session({}))
    pass()
    local one = migrations.backups()[1]
    local file = assert(io.open(one.dir .. "/" .. one.entries[1].file, "a"))
    file:write("x")
    file:close()
    local count, left = migrations.restore(one.name)
    assert(count == 0 and has(left[1], "its backup is damaged"), vim.inspect(left))
    assert(has(get(path), "org_read"))
  end)

  it("has a command and a health report", function()
    local text = session({})
    local path = put("1.straps", text)
    put("2.straps", (session({}):gsub("go on", "go \255 on")))
    pass()
    local record = vim.fn.stdpath("data") .. "/straps/migrations/record.json"
    local data = vim.json.decode(get(record))
    data.waiting = "/run/nvim.9: no answer"
    vim.fn.writefile({ vim.json.encode(data) }, record)
    registry.define({ name = "tool.collab_edit", kind = "tool", doc = "old", capability = "read", input_schema = { type = "object" },
      source = "return function() return '' end" })
    vim.fn.mkdir(vim.fn.stdpath("config") .. "/straps", "p")
    vim.fn.writefile({ "-- use collab_read" }, vim.fn.stdpath("config") .. "/straps/init.lua")
    vim.cmd("runtime plugin/straps.lua")
    local name = migrations.backups()[1].name
    assert.are.same({ name }, vim.fn.getcompletion("StrapsRestoreTranscripts " .. name:sub(1, 4), "cmdline"))
    assert.are.same({}, vim.fn.getcompletion("StrapsRestoreTranscripts x", "cmdline"))
    local project, cwd = scratch .. "/project", vim.fn.getcwd()
    vim.fn.mkdir(project, "p")
    vim.fn.writefile({ "-- use collab_edit" }, project .. "/.straps.lua")
    vim.fn.writefile({ '{"tools": [], "note": "collab_read"}' }, sessions .. "/3.straps.tools.json")
    registry.define({ name = "skill.notebooks", kind = "skill", doc = "notebooks", source = "Call collab_read." })
    vim.fn.writefile({ ("x"):rep(2e6) }, migrations.backups()[1].dir .. "/large")
    vim.cmd.cd(project)
    local report = health_report()
    vim.cmd.cd(cwd)
    registry.remove("tool.collab_edit")
    registry.remove("skill.notebooks")
    for _, part in ipairs({ "registered: test/notebooks-1", "names collab_read", "1 backup of changed sessions, 2.0 MB",
      project .. "/.straps.lua names collab_edit", "3.straps.tools.json names collab_read", "skill.notebooks names collab_read",
      "not every other Neovim answered: /run/nvim.9: no answer", "the tool collab_edit is still defined",
      "2.straps keeps old tool names: it holds bytes that are not UTF-8" }) do
      assert(has(report, part), report)
    end
    vim.cmd("StrapsRestoreTranscripts " .. migrations.backups()[1].name)
    assert.are.equal(text, get(path))
  end)
end)

describe("migrating a session on request", function()
  local confirm, asked, answer = vim.fn.confirm, nil, 1
  setup(function() vim.cmd("runtime plugin/straps.lua") end)
  before_each(function()
    reset()
    asked, answer = nil, 1
    vim.fn.confirm = function(question)
      asked = question
      return answer
    end
  end)
  after_each(function()
    vim.fn.confirm = confirm
    registry.remove("tool.collab_read")
    vim.cmd.enew()
  end)

  local function migrate(args)
    notes = {}
    vim.cmd("StrapsMigrateTranscripts" .. (args or ""))
    assert(vim.wait(9000, function() return #notes > 0 end, 5), "no message")
    return table.concat(notes, "\n")
  end
  local function marks(path)
    local file = io.open(vim.fn.stdpath("data") .. "/straps/migrations/record.json")
    if not file then return nil end
    local data = vim.json.decode(file:read("*a"))
    file:close()
    return data.restored[path]
  end
  local function restored(name, text)
    local path = put(name, text or session({}))
    pass()
    local count = migrations.restore(migrations.backups()[1].name)
    assert(count == 1 and marks(path), "the session was not restored")
    return path
  end
  local function open(path)
    vim.api.nvim_set_current_buf(state.open_session_file(path))
    vim.wait(100, function() return has(table.concat(notes, "\n"), "no saved provider") end, 5)
    return vim.api.nvim_get_current_buf()
  end
  local function shown(buf) return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end
  local function define_old()
    registry.define({ name = "tool.collab_read", kind = "tool", doc = "old", capability = "read", input_schema = { type = "object" },
      source = "return function() return '' end" })
  end

  it("changes a restored session by its name, and a restore puts it back", function()
    local text = session({})
    local path, other = restored("1.straps", text), put("2.straps", text, 5)
    assert(uv.fs_chmod(path, 416))
    local before = uv.fs_stat(path)
    assert.are.equal("straps: 1.straps has new tool names", migrate(" 1.straps"))
    assert(has(get(path), '"name":"org_read"') and marks(path) == nil, get(path))
    assert.are.equal(text, get(other))
    local now = uv.fs_stat(path)
    assert.are.same({ before.mode, before.mtime.sec }, { now.mode, now.mtime.sec })
    assert.are.equal(2, #migrations.backups())
    local one = migrations.backups()[1]
    assert.are.equal(text, get(one.dir .. "/" .. one.entries[1].file))
    local count, left, used = migrations.restore(one.name)
    assert(count == 1 and #left == 0 and not next(used), vim.inspect({ count, left, used }))
    assert(get(path) == text and marks(path))
  end)

  it("changes a session of the last day by its path, which the pass leaves", function()
    local path = put("1.straps", session({}), 5)
    pass()
    assert(has(get(path), '"name":"collab_read"'))
    migrate(" " .. path)
    assert(has(get(path), '"name":"org_read"') and #migrations.backups() == 1, get(path))
  end)

  it("changes the session of this buffer, keeps typed text and can be undone", function()
    local path = restored("1.straps")
    local buf = open(path)
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "typed before" })
    local old = shown(buf)
    assert(has(migrate(), "1.straps has new tool names"))
    assert(has(shown(buf), '"name":"org_read"') and has(shown(buf), "typed before") and marks(path) == nil, shown(buf))
    assert(not vim.bo[buf].modified and get(path) == shown(buf) .. "\n", get(path))
    vim.cmd("silent undo")
    assert.are.equal(old, shown(buf))
  end)

  it("changes the buffer when the file argument names a session that is open here", function()
    local path = restored("1.straps")
    local buf = open(path)
    vim.cmd.enew()
    migrate(" 1.straps")
    assert(has(shown(buf), '"name":"org_read"') and not vim.bo[buf].modified and has(get(path), "org_read"), shown(buf))
  end)

  it("refuses while a run is active, also one that starts during the question to other Neovims", function()
    local text = session({})
    local path = restored("1.straps", text)
    local buf, can_start, ask = open(path), loop.can_start, migrations.ask_peers
    for state_name, part in pairs({ running = "a run is active", context = "a context operation is active",
      fault = "a context transaction requires reconciliation" }) do
      for _, is_early in ipairs({ true, false }) do
        local is_active, is_asked = is_early, false
        loop.can_start = function(one)
          if one == buf and is_active then return false, state_name end
          return can_start(one)
        end
        migrations.ask_peers = function(done)
          is_active, is_asked = true, true
          done({})
        end
        local ok, message = pcall(migrate)
        loop.can_start, migrations.ask_peers = can_start, ask
        assert(ok and has(message, "1.straps was not migrated: " .. part), message)
        assert(is_asked ~= is_early, "the other Neovims were asked at the wrong time")
        assert(get(path) == text and has(shown(buf), '"name":"collab_read"') and marks(path), get(path))
      end
    end
  end)

  it("follows the buffer to the name that :saveas gives it during the question to other Neovims", function()
    local text = session({})
    local path, ask = restored("1.straps", text), migrations.ask_peers
    local buf, moved = open(path), sessions .. "/moved.straps"
    migrations.ask_peers = function(done)
      vim.cmd("silent saveas " .. vim.fn.fnameescape(moved))
      done({})
    end
    local ok, message = pcall(migrate)
    migrations.ask_peers = ask
    assert(ok and has(message, "moved.straps has new tool names"), message)
    assert(get(path) == text and marks(path) and has(get(moved), '"name":"org_read"') and has(shown(buf), "org_read"))
    assert.are.equal(moved, migrations.backups()[1].entries[1].path)
  end)

  it("says that a folder is no session file", function()
    vim.fn.mkdir(sessions .. "/d.straps")
    assert.are.equal("straps: d.straps was not migrated: it is not a session file", migrate(" d.straps"))
  end)

  it("treats a session with its own old tool that only a message names alike when open and closed", function()
    local text = session({ system = "Hi.", calls = {}, user = "say collab_read" })
    local path = put("1.straps", text)
    vim.fn.writefile({ '{"tools": [{"name": "collab_read"}]}' }, path .. ".tools.json")
    assert.are.equal("straps: 1.straps has nothing to migrate", migrate(" 1.straps"))
    open(path)
    assert.are.equal("straps: 1.straps has nothing to migrate", migrate())
    assert.are.equal(text, get(path))
  end)

  it("removes the mark and leaves the text when nothing is to be done", function()
    local text = session({ system = "Hi.", calls = {}, user = "hi" })
    local path = restored("1.straps")
    put("1.straps", text)
    assert.are.equal("straps: 1.straps has nothing to migrate", migrate(" 1.straps"))
    assert(get(path) == text and marks(path) == nil)
    local buf = open(path)
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "typed" })
    assert(has(migrate(), "has nothing to migrate") and vim.bo[buf].modified and get(path) == text)
  end)

  it("removes the mark when a step waits, so that the pass changes the session later", function()
    local text = session({})
    for _, is_open in ipairs({ false, true }) do
      reset()
      local path = restored("1.straps", text)
      pass()
      define_old()
      local buf = is_open and open(path)
      assert.are.equal("straps: 1.straps was not changed: the step test/notebooks-1 waits, because the tool collab_read is still defined",
        migrate(" 1.straps"))
      assert(get(path) == text and marks(path) == nil)
      if buf then vim.cmd("enew | bwipeout! " .. buf) end
      registry.remove("tool.collab_read")
      pass()
      assert(has(get(path), '"name":"org_read"'), "the file counts as done")
    end
  end)

  it("applies the ready step while another one waits", function()
    migrations.register({ id = "test/ready-1", tools = { ready_old = { to = "ready_new" } } })
    local path = put("1.straps", session({ calls = { { "collab_read", "{}" }, { "ready_old", "{}" } } }))
    define_old()
    assert(has(migrate(" 1.straps"), "1.straps has new tool names: the step test/notebooks-1 waits"))
    assert(has(get(path), '"name":"ready_new"') and has(get(path), '"name":"collab_read"'), get(path))
  end)

  it("keeps the mark and the file when the session cannot be changed, and says why", function()
    for reason, damage in pairs({
      ["it is read-only"] = function(path) uv.fs_chmod(path, 256) end,
      ["a second name on disk"] = function(path) uv.fs_link(path, scratch .. "/second") end,
      ["not UTF-8"] = function(path) put(vim.fs.basename(path), (session({}):gsub("go on", "go \255 on"))) end,
      ["its own tool collab_read"] = function(path) vim.fn.writefile({ '{"tools": [{"name": "collab_read"}]}' }, path .. ".tools.json") end,
    }) do
      reset()
      os.remove(scratch .. "/second")
      local path = restored("1.straps")
      damage(path)
      local text, copies = get(path), #migrations.backups()
      local message = migrate(" 1.straps")
      assert(has(message, "1.straps was not migrated: ") and has(message, reason), message)
      assert(get(path) == text and marks(path) and #migrations.backups() == copies, reason)
    end
  end)

  it("leaves a buffer whose file another program changed", function()
    local path = restored("1.straps")
    local buf = open(path)
    put("1.straps", "text of another process\n", 5)
    assert(has(migrate(), "1.straps was not migrated: the file changed in another process"))
    assert(has(shown(buf), '"name":"collab_read"') and get(path) == "text of another process\n" and marks(path), shown(buf))
    vim.cmd("enew | bwipeout! " .. buf)
  end)

  it("says that only the buffer has the change when the save fails", function()
    local path = restored("1.straps")
    local buf, write = open(path), state.write_transcript
    state.write_transcript = function() error("E514: write error", 0) end
    local ok, message = pcall(migrate)
    state.write_transcript = write
    assert(ok and has(message, "only the buffer has the change"), message)
    assert(has(shown(buf), '"name":"org_read"') and has(get(path), '"name":"collab_read"'))
  end)

  it("counts the calls that stay unchanged", function()
    local call = { "collab_edit", '{"old_text": "a", "n": 12345678901234567890}' }
    put("1.straps", session({ system = "Hi.", calls = { call }, user = "hi" }))
    assert(has(migrate(" 1.straps"), "1.straps has new tool names: 1 old tool call stays unchanged"), notes[1])
    for _, is_open in ipairs({ false, true }) do
      if is_open then open(sessions .. "/1.straps") end
      assert(has(migrate(" 1.straps"), "1.straps was not changed: 1 old tool call stays unchanged"), notes[1])
    end
  end)

  it("keeps the mark of a step that no loaded plugin registers", function()
    local path = restored("1.straps")
    local record = vim.fn.stdpath("data") .. "/straps/migrations/record.json"
    local data = vim.json.decode(get(record))
    data.restored[path] = { STEP.id, "gone/1" }
    vim.fn.writefile({ vim.json.encode(data) }, record)
    assert(has(migrate(" 1.straps"), "has new tool names: no loaded plugin registers the restored step gone/1"), notes[1])
    assert.are.same({ "gone/1" }, marks(path))
    assert(has(migrate("!"), "no restored session waits"), notes[1])
  end)

  it("changes all restored sessions after a question with their number, and no other", function()
    local text = session({})
    local one, two = put("1.straps", text), put("2.straps", text)
    pass()
    migrations.restore(migrations.backups()[1].name)
    local other = put("3.straps", text)
    answer = 2
    notes = {}
    vim.cmd("StrapsMigrateTranscripts!")
    vim.wait(300)
    assert(has(asked, "2 restored sessions") and #notes == 0 and get(one) == text and marks(one), asked)
    answer = 1
    local buf = open(two)
    assert.are.equal("straps: new tool names in 2 of 2 restored sessions", migrate("!"))
    assert(has(get(one), "org_read") and has(get(two), "org_read") and has(shown(buf), "org_read") and get(other) == text)
    assert(marks(one) == nil and marks(two) == nil)
    asked = nil
    assert(has(migrate("!"), "no restored session waits") and asked == nil)
  end)

  it("names the restored session that it cannot change and changes the others", function()
    local text = session({})
    local one, two = put("1.straps", text), put("2.straps", text)
    pass()
    migrations.restore(migrations.backups()[1].name)
    assert(uv.fs_chmod(one, 256))
    assert.are.equal("straps: new tool names in 1 of 2 restored sessions. See :messages", migrate("!"))
    assert(has(vim.fn.execute("messages"), "in 1 of 2 restored sessions\n1.straps was not migrated: it is read-only"))
    assert(get(one) == text and marks(one) and has(get(two), "org_read") and marks(two) == nil)
  end)

  it("leaves a session that another Neovim has open, and all when one does not answer", function()
    local text, ask = session({}), migrations.ask_peers
    local path = restored("1.straps", text)
    local replies = { ["another Neovim has it open"] = { { [path] = true } }, ["/run/nvim.9: no answer"] = { nil, "/run/nvim.9: no answer" } }
    for reason, reply in pairs(replies) do
      migrations.ask_peers = function(done) done(reply[1], reply[2]) end
      local ok, message = pcall(migrate, " 1.straps")
      migrations.ask_peers = ask
      assert(ok and has(message, reason), message)
      assert(get(path) == text and marks(path), reason)
    end
  end)

  it("does nothing while the pass runs or another process holds the lock", function()
    local text = session({})
    local path = restored("1.straps", text)
    put("2.straps", text)
    vim.api.nvim_list_uis = function() return { {} } end
    migrations.run()
    assert(migrations.running())
    local message = migrate(" 1.straps")
    assert(vim.wait(9000, function() return not migrations.running() end, 5))
    vim.api.nvim_list_uis = uis
    assert(has(message, "sessions are being changed at the moment") and get(path) == text and marks(path), message)
    local ffi = require("ffi")
    local fd = assert(uv.fs_open(vim.fn.stdpath("data") .. "/straps/migrations/lock", "a", 384))
    assert.are.equal(0, ffi.C.flock(fd, 6))
    message = migrate(" 1.straps")
    uv.fs_close(fd)
    assert(has(message, "sessions are being changed at the moment") and get(path) == text and marks(path), message)
    assert(has(migrate(" 1.straps"), "has new tool names"), "the lock was not freed")
    assert(has(migrate(" 1.straps"), "has nothing to migrate"), "the command kept its own lock")
  end)

  it("completes session names and refuses what is no session", function()
    local text = session({})
    put("1.straps", text)
    assert.are.same({ "1.straps" }, vim.fn.getcompletion("StrapsMigrateTranscripts 1", "cmdline"))
    vim.fn.writefile(vim.split(text, "\n"), scratch .. "/letter.txt")
    assert(has(migrate(" none"), "no such session: none (try :StrapsMigrateTranscripts<Tab>)"))
    assert(has(migrate(" " .. scratch .. "/letter.txt"), "not a .straps file"))
    assert(has(migrate("! 1.straps"), "a session or !, not both"))
    assert(has(migrate(), "not in a straps session"))
    assert(has(get(scratch .. "/letter.txt"), "collab_read") and has(get(sessions .. "/1.straps"), '"name":"collab_read"'))
  end)
end)

describe("a session whose buffer is unloaded during a run", function()
  local provider = registry.get("fn.provider")
  local buf, release
  before_each(function()
    reset()
    vim.cmd("runtime plugin/straps.lua")
    registry.define({ name = "fn.provider", kind = "fn", doc = "waits", source = "return function(_, ctx) return _G.migration_wait(ctx) end" })
    _G.migration_wait = function(ctx)
      ctx.await(function(done) release = done end)
      return { content = { { type = "text", text = "THE ANSWER" } }, stop_reason = "end_turn", complete = true }
    end
  end)
  after_each(function() registry.define(provider) end)

  local function start(path, how)
    release = nil
    buf = state.open_session_file(path)
    local check = migrations.check
    migrations.check = function() end
    loop.start(buf)
    migrations.check = check
    assert(vim.wait(3000, function() return release ~= nil end, 5), "the run did not start")
    state.open_draft(buf)
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "TYPED DRAFT" })
    vim.cmd("enew | " .. how .. " " .. buf)
    vim.wait(50)
    assert(not vim.api.nvim_buf_is_loaded(buf) and loop.running(buf))
    local time = os.time() - 3 * 86400
    assert(uv.fs_utime(path, time, time))
  end
  local function finish(path)
    release()
    assert(vim.wait(5000, function() return not loop.running(buf) end, 5), "the run did not end")
    vim.wait(50)
    local text = get(path)
    assert(has(text, "THE ANSWER") and has(text, "TYPED DRAFT") and not vim.bo[buf].modified, text)
    return text
  end

  for _, how in ipairs({ "bunload!", "bdelete!" }) do
    it("is not changed by the command after " .. how, function()
      local path = put("1.straps", session({}))
      start(path, how)
      local before = get(path)
      notes = {}
      vim.cmd("StrapsMigrateTranscripts 1.straps")
      assert(vim.wait(3000, function() return #notes > 0 end, 5) and has(notes[1], "a run is active"), notes[1])
      assert.are.equal(before, get(path))
      assert(has(finish(path), '"name":"collab_read"'))
    end)

    it("is not changed by the pass after " .. how, function()
      local path = put("1.straps", session({}))
      start(path, how)
      local before = get(path)
      pass()
      assert.are.equal(before, get(path))
      finish(path)
    end)

    it("is not put back after " .. how, function()
      local path = put("1.straps", session({}))
      pass()
      start(path, how)
      local before = get(path)
      local count, left = migrations.restore(migrations.backups()[1].name, { [path] = true })
      assert(count == 0 and has(left[1] or "", "it is open"), vim.inspect(left))
      assert.are.equal(before, get(path))
      finish(path)
    end)
  end
end)

describe("a start with a UI", function()
  it("shows the result of a command without a prompt and keeps the full text in the messages", function()
    reset()
    local name = "2026-12-20-101010-a-title-of-a-session.straps"
    local marked = {}
    for i = 1, 40 do
      marked[put(i .. "-" .. name, session({}))] = { "child/1" }
      assert(uv.fs_chmod(sessions .. "/" .. i .. "-" .. name, 256))
    end
    local folder = scratch .. "/command-data/nvim/straps/migrations"
    vim.fn.mkdir(folder, "p")
    vim.fn.writefile({ vim.json.encode({ version = 1, files = vim.empty_dict(), named = vim.empty_dict(), restored = marked }) },
      folder .. "/record.json")
    local script = scratch .. "/command.lua"
    vim.fn.writefile(vim.split(([[
      vim.opt.rtp:prepend(%q)
      require("straps").setup({ session_dir = %q })
      require("straps.migrations").register({ id = "child/1", tools = { collab_read = { to = "org_read" } } })
      vim.fn.confirm = function() return 1 end
    ]]):format(root, sessions), "\n"), script)
    local job = vim.fn.jobstart({ vim.v.progpath, "--embed", "-n", "-u", script },
      { rpc = true, env = { XDG_DATA_HOME = scratch .. "/command-data" } })
    vim.rpcrequest(job, "nvim_ui_attach", 80, 24, {})
    vim.wait(2000)
    for command, parts in pairs({
      [" 1-" .. name] = { "straps: 1-" .. name .. " was not migrated: it is read-only", "straps: the session was not changed. See :messages" },
      ["!"] = { "\n1-" .. name .. " was not migrated: it is read-only", "\n40-" .. name .. " was not migrated: it is read-only",
        "straps: new tool names in 0 of 40 restored sessions. See :messages" },
    }) do
      vim.rpcrequest(job, "nvim_command", "messages clear")
      vim.rpcrequest(job, "nvim_input", ":StrapsMigrateTranscripts" .. command .. "<CR>")
      local mode, shown = nil, ""
      vim.wait(6000, function()
        mode = vim.rpcrequest(job, "nvim_get_mode")
        if not mode.blocking and not mode.mode:find("^r") then shown = vim.rpcrequest(job, "nvim_exec2", "messages", { output = true }).output end
        return mode.blocking or mode.mode:find("^r") or has(shown, "See :messages")
      end, 20)
      vim.wait(200)
      mode = vim.rpcrequest(job, "nvim_get_mode")
      assert(not mode.blocking and not mode.mode:find("^r"), "the message waits for a key")
      for _, part in ipairs(parts) do assert(has(shown, part), shown) end
      local options = vim.rpcrequest(job, "nvim_eval", "[&more, &messagesopt]")
      assert(options[1] ~= 0 and has(options[2], "hit-enter"), vim.inspect(options))
      local last = vim.rpcrequest(job, "nvim_eval", "join(map(range(1, 80), 'screenstring(24, v:val)'), '')")
      assert.are.equal(parts[#parts], vim.trim(last))
    end
    vim.fn.jobstop(job)
  end)


  it("changes saved sessions, and a headless start does not", function()
    reset()
    local text = session({})
    local path = put("1.straps", text)
    local script = scratch .. "/start.lua"
    vim.fn.writefile(vim.split(([[
      vim.opt.rtp:prepend(%q)
      local migrations = require("straps.migrations")
      require("straps").setup({ session_dir = %q })
      migrations.register({ id = "child/1", tools = { collab_read = { to = "org_read" } } })
    ]]):format(root, sessions), "\n"), script)
    local function start(with_ui)
      local job = vim.fn.jobstart({ vim.v.progpath, "--embed", with_ui and "-n" or "--headless", "-u", script }, { rpc = true })
      if with_ui then vim.rpcrequest(job, "nvim_ui_attach", 80, 24, {}) end
      local changed = vim.wait(with_ui and 6000 or 2500, function() return get(path) ~= text end, 20)
      return changed, job
    end
    local changed, job = start(false)
    assert(not changed, "a headless start changed a session")
    vim.rpcrequest(job, "nvim_ui_attach", 80, 24, {})
    assert(vim.wait(6000, function() return get(path) ~= text end, 20), "a UI that comes later changed nothing")
    assert(vim.wait(6000, function()
      return has(vim.rpcrequest(job, "nvim_exec2", "messages", { output = true }).output, "migrated 1")
    end, 20), "a UI that comes later gets no message")
    vim.fn.jobstop(job)
    put("1.straps", text)
    put("2.straps", (text:gsub("go on", "go \255 on")))
    changed, job = start(true)
    local blocked, shown = false, ""
    vim.wait(6000, function()
      local mode = vim.rpcrequest(job, "nvim_get_mode")
      blocked = mode.blocking or mode.mode:find("^r") ~= nil
      if not blocked then shown = vim.rpcrequest(job, "nvim_exec2", "messages", { output = true }).output end
      return blocked or has(shown, "checkhealth straps")
    end, 20)
    vim.fn.jobstop(job)
    assert(changed, "a start with a UI changed nothing: " .. vim.inspect(migrations.status()) .. shown)
    assert(not blocked, "the message waits for a key")
    assert(has(shown, "migrated 1, failed 1, calls left 0. :checkhealth straps"), shown)
    assert(has(get(path), '"name":"org_read"'))
  end)
end)
