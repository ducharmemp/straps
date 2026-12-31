local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
dofile(root .. "/tests/helpers/route_stub.lua").install()
local straps = require("straps").setup({ session_dir = vim.fn.tempname(), render = false, stop_backstop_ms = 400 })
local state, loop, registry = require("straps.state"), require("straps.loop"), require("straps.registry")
local attention, delivery = require("straps.attention"), require("straps.delivery")

local function define(name, source, extra)
  registry.define(vim.tbl_extend("force", { name = name, kind = name:match("^[^.]+"), doc = "test", source = source }, extra or {}),
    { scope = "global" })
end
define("hook.confirm", "return function(...) if _G.confirm then return _G.confirm(...) end return true end")
define("fn.provider", "return function(req, ctx) return _G.answer(req, ctx) end")
define("tool.probe", "return function(input, ctx) return _G.probe(input, ctx) end", { capability = "agent_tool" })

local requests, notices, notify, confirm, input
local function text_of(buf) return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end
local function last_text(req)
  local parts = {}
  for _, part in ipairs(req.messages[#req.messages].content) do parts[#parts + 1] = part.text or part.content end
  return table.concat(parts, "\n")
end
local function say(text) return { stop_reason = "end_turn", content = { { type = "text", text = text or "ok" } } } end
local function call(name, args, id)
  return { stop_reason = "tool_use", content = { { type = "tool_use", id = id or "c1", name = name, input = args or vim.empty_dict() } } }
end
local function pause(ctx, ms) ctx.await(function(resolve) ctx.on_cancel(resolve) vim.defer_fn(resolve, ms) end) end
local function count(buf)
  local n = 0
  for _, each in ipairs(requests) do if each.buf == buf then n = n + 1 end end
  return n
end
local function occurrences(text, part) return select(2, text:gsub(vim.pesc(part), "")) end
local function eventually(fn, message) assert(vim.wait(6000, fn, 5), message or "condition not reached") end
local function settle(buf)
  eventually(function() return not loop.running(buf) and not delivery.pending(buf) end, "session did not settle")
end
local function send(buf, text, opts) return registry.call("fn.session_notify", buf, text, opts) end
local function noticed(part) return vim.iter(notices):any(function(m) return m:find(part, 1, true) ~= nil end) end
local function child_of(parent)
  local child = state.new_session()
  vim.b[child].straps_parent = parent
  return child
end
local function context_operation()
  local i = 1
  while true do
    local name, value = debug.getupvalue(loop.install_context_operations, i)
    if name == "operation" then return value end
    assert(name, "operation not found")
    i = i + 1
  end
end
local function start(buf, text)
  state.append_text(buf, text)
  assert(loop.start(buf))
end

before_each(function()
  requests, notices, _G.confirm = {}, {}, nil
  notify, confirm, input = vim.notify, vim.fn.confirm, vim.ui.input
  vim.notify = function(message) notices[#notices + 1] = tostring(message) end
  _G.replies, _G.tasks = {}, {}
  _G.answer = function(req, ctx)
    requests[#requests + 1] = { buf = ctx.bufnr, text = last_text(req) }
    local reply = _G.replies[ctx.bufnr]
    for task, list in pairs(_G.tasks) do
      if not reply and req.messages[1].content[1].text:find(task, 1, true) then reply = list end
    end
    if type(reply) == "table" and vim.islist(reply) then reply = table.remove(reply, 1) end
    if type(reply) == "function" then return reply(ctx, req) end
    return reply or say()
  end
end)
after_each(function()
  for _, buf in ipairs(loop.running_sessions()) do loop.stop(buf) end
  eventually(function() return #loop.running_sessions() == 0 end)
  vim.notify, vim.fn.confirm, vim.ui.input = notify, confirm, input
end)

describe("an idle session", function()
  for _, source in ipairs({ "agent", "harness" }) do
    it("is started once by a message from the " .. source, function()
      local buf = state.new_session()
      assert.equals("wake", send(buf, "[straps] hello", { source = source }))
      assert.is_true(delivery.pending(buf))
      settle(buf)
      assert.equals(1, count(buf))
      assert.is_truthy(requests[1].text:find("[straps] hello", 1, true))
      assert.equals(1, occurrences(text_of(buf), "[straps] hello"))
    end)
  end

  it("is not started by a user message without wake, and is with it", function()
    local buf = state.new_session()
    assert.equals("append", send(buf, "one", { source = "user" }))
    vim.wait(50)
    assert.equals(0, count(buf))
    assert.equals("wake", send(buf, "two", { source = "user", wake = true }))
    settle(buf)
    assert.equals(1, count(buf))
    assert.equals("two", require("straps.provenance").get(buf).latest)
  end)

  it("is started by a user message with wake = true after a user stop", function()
    local buf = state.new_session()
    loop.user_stop(buf)
    assert.equals("wake", send(buf, "from the dashboard", { source = "user", wake = true }))
    settle(buf)
    assert.equals(1, count(buf))
    assert.is_nil(vim.b[buf].straps_watch_paused)
  end)

  it("runs once or twice for three children that end together", function()
    local parent = state.new_session()
    _G.replies[parent] = function(ctx) pause(ctx, 20) return say() end
    for _ = 1, 3 do start(child_of(parent), "work") end
    eventually(function() return occurrences(text_of(parent), "[straps] subagent buffer") == 3 end)
    settle(parent)
    assert.is_true(count(parent) >= 1 and count(parent) <= 2, "runs: " .. count(parent))
  end)

  it("gets the message in its transcript once when the run cannot start", function()
    local buf = state.new_session()
    local check = require("straps.migrations").check
    require("straps.migrations").check = function() error("migration refused", 0) end
    assert.equals("wake", send(buf, "[straps] kept"))
    vim.wait(100)
    require("straps.migrations").check = check
    assert.equals(1, occurrences(text_of(buf), "[straps] kept"))
    assert.is_nil(vim.b[buf].straps_steering)
    assert.is_false(delivery.pending(buf))
  end)

  it("is not started while an image waits for approval", function()
    local buf = state.new_session()
    local commands = require("straps.image_commands")
    local pending = commands.pending
    commands.pending = function(b) return b == buf or pending(b) end
    assert.same({ false, "image" }, { loop.can_start(buf) })
    assert.equals("append", send(buf, "[straps] image"))
    vim.wait(50)
    commands.pending = pending
    assert.equals(0, count(buf))
    assert.equals(1, occurrences(text_of(buf), "[straps] image"))
  end)
end)

describe("unsent text", function()
  it("stays last, unsent and blocking across messages from agents and from the user", function()
    local buf = state.new_session()
    state.append_text(buf, "half typed")
    assert.equals("append", send(buf, "[straps] first"))
    vim.wait(50)
    assert.equals("append", send(buf, "[straps] second", { source = "agent" }))
    vim.wait(50)
    assert.equals("append", send(buf, "from the user", { source = "user", wake = true }))
    vim.wait(50)
    assert.equals(0, count(buf))
    assert.equals("half typed", state.last_user_text(buf))
    local text = text_of(buf)
    assert.is_true(text:find("first", 1, true) < text:find("second", 1, true))
    assert.is_true(text:find("second", 1, true) < text:find("half typed", 1, true))
    assert.equals("from the user", require("straps.provenance").get(buf).latest)
    assert.is_true(noticed("text that was not sent"))
  end)

  it("of a first request keeps one original marker when a user message goes above it", function()
    local buf = state.new_session()
    state.append_text(buf, "first request")
    require("straps.provenance").mark(buf)
    assert.equals("append", send(buf, "from the dashboard", { source = "user", wake = true }))
    vim.wait(50)
    local found, err = require("straps.provenance").get(buf)
    assert.is_nil(err)
    assert.equals("from the dashboard", found.original)
    assert.equals("first request", found.latest)
  end)

  it("typed between the delivery and the start keeps the session idle", function()
    local buf = state.new_session()
    assert.equals("wake", send(buf, "[straps] late"))
    state.append_text(buf, "half typed")
    settle(buf)
    assert.equals(0, count(buf))
    assert.equals("half typed", state.last_user_text(buf))
    assert.equals(1, occurrences(text_of(buf), "[straps] late"))
  end)

  it("in the draft does not block a start and is not sent", function()
    local buf = state.new_session()
    state.open_draft(buf)
    vim.api.nvim_buf_set_lines(buf, state.draft_row(buf) + 1, -1, false, { "draft text" })
    assert.equals("wake", send(buf, "[straps] go"))
    settle(buf)
    assert.equals(1, count(buf))
    assert.is_nil(requests[1].text:find("draft text", 1, true))
    assert.equals("draft text", vim.trim(state.draft_text(buf)))
  end)
end)

describe("a stop", function()
  it("by the user stops running descendants below idle sessions and keeps messages from starting the tree", function()
    local top, stranger = state.new_session(), state.new_session()
    local middle = child_of(top)
    local low = child_of(middle)
    _G.replies[low] = function(ctx) pause(ctx, 5000) return say() end
    start(low, "work")
    loop.user_stop(top)
    settle(low)
    assert.equals("cancelled", vim.b[low].straps_run_reason)
    assert.is_false(noticed("no active run"))
    for _, buf in ipairs({ top, middle, low }) do assert.equals("append", send(buf, "[straps] x", { source = "agent" })) end
    vim.wait(50)
    assert.equals(1, #requests)
    assert.equals("wake", send(stranger, "[straps] x"))
    settle(stranger)
    loop.note_user_activity(top)
    assert.is_nil(vim.b[middle].straps_watch_paused)
    assert.is_nil(vim.b[low].straps_watch_paused)
  end)

  it("of a descendant outlasts activity above it", function()
    local top = state.new_session()
    local middle = child_of(top)
    local low = child_of(middle)
    loop.user_stop(middle)
    loop.user_stop(top)
    loop.note_user_activity(top)
    assert.same({ vim.NIL, true, true },
      vim.tbl_map(function(b) return vim.b[b].straps_watch_paused or vim.NIL end, { top, middle, low }))
    loop.note_user_activity(middle)
    assert.is_nil(vim.b[low].straps_watch_paused)
  end)

  it("of a parent made by the harness cancels the pending start of its idle child", function()
    local parent = state.new_session()
    local child = child_of(parent)
    _G.replies[parent] = function(ctx) pause(ctx, 5000) return say() end
    start(parent, "go")
    eventually(function() return count(parent) == 1 end)
    assert.equals("wake", send(child, "[straps] late"))
    loop.stop(parent)
    settle(parent)
    settle(child)
    assert.equals(0, count(child))
    assert.equals(1, occurrences(text_of(child), "[straps] late"))
  end)

  it("made by the harness, without a pause, cancels a pending start", function()
    local buf = state.new_session()
    assert.equals("wake", send(buf, "[straps] late"))
    loop.stop(buf, { quiet = true })
    vim.wait(50)
    assert.equals(0, count(buf))
    assert.equals(1, occurrences(text_of(buf), "[straps] late"))
  end)

  it("between the delivery and the start leaves the message in the transcript", function()
    local buf = state.new_session()
    assert.equals("wake", send(buf, "[straps] late"))
    loop.user_stop(buf)
    vim.wait(50)
    assert.equals(0, count(buf))
    assert.equals(1, occurrences(text_of(buf), "[straps] late"))
  end)
end)

describe("a message that arrives during a run", function()
  local function late(ending, opts)
    local buf = state.new_session()
    local first = true
    _G.replies[buf] = function()
      if not first then return say("second run") end
      first = false
      assert.equals("steer", send(buf, "[straps] late", opts))
      return ending()
    end
    start(buf, "go")
    settle(buf)
    vim.wait(50)
    return buf
  end

  for name, ending in pairs({
    ["an answer at the turn limit"] = function() return say() end,
    ["a tool call at the turn limit"] = function() return call("probe") end,
    ["a provider error"] = function() error("HTTP 529", 0) end,
  }) do
    it("is read by one more run after " .. name, function()
      _G.probe = function() return "ok" end
      straps.config.max_turns = 1
      local buf = late(ending)
      straps.config.max_turns = nil
      assert.equals(2, count(buf))
      assert.is_truthy(requests[2].text:find("[straps] late", 1, true))
      assert.equals(1, occurrences(text_of(buf), "[straps] late"))
    end)
  end

  describe("and is not read", function()
    local seen
    local function redefine(source)
      assert(registry.define({ name = "fn.start_for_unread", kind = "fn", doc = "test", source = source }, { scope = "global" }))
    end
    before_each(function()
      seen, straps.config.max_turns = {}, 1
      _G.unread = function(buf, info) seen[#seen + 1] = { buf = buf, info = info } end
    end)
    after_each(function()
      registry.remove("fn.start_for_unread", { scope = "global" })
      straps.config.max_turns, _G.unread = nil, nil
      require("straps.layers.agents").register_hooks()
    end)

    it("goes to the transcript without a run when fn.start_for_unread returns false", function()
      redefine("return function(bufnr, info) _G.unread(bufnr, info) return false end")
      local buf = late(function() return say() end, { source = "agent" })
      assert.equals(1, count(buf))
      assert.equals(1, occurrences(text_of(buf), "[straps] late"))
      assert.is_nil(vim.b[buf].straps_steering)
      assert.same({ { buf = buf, info = { read = true, stopped = false,
        messages = { { text = "[straps] late", source = "agent", wake = true, late = false } } } } }, seen)
    end)

    it("starts a run for a wake = false message when fn.start_for_unread returns true", function()
      redefine("return function() return true end")
      local buf = late(function() return say() end, { wake = false })
      assert.equals(2, count(buf))
      assert.equals(1, occurrences(text_of(buf), "[straps] late"))
    end)

    it("goes to the transcript without a run when fn.start_for_unread raises", function()
      redefine("return function() error('broken policy', 0) end")
      local buf = late(function() return say() end)
      assert.equals(1, count(buf))
      assert.equals(1, occurrences(text_of(buf), "[straps] late"))
      assert.is_true(noticed("fn.start_for_unread failed: broken policy"))
    end)

    for name, source in pairs({
      ["returns a result other than true"] = "return function() return 1 end",
      ["yields"] = "return function() coroutine.yield() return true end",
    }) do
      it("goes to the transcript without a run when fn.start_for_unread " .. name, function()
        redefine(source)
        local buf = late(function() return say() end)
        assert.equals(1, count(buf))
        assert.equals(1, occurrences(text_of(buf), "[straps] late"))
        assert.is_nil(vim.b[buf].straps_steering)
        assert.equals(name == "yields", noticed("fn.start_for_unread failed: it yielded"))
      end)
    end

    it("goes to the transcript without a run when fn.start_for_unread is removed", function()
      registry.remove("fn.start_for_unread", { scope = "global" })
      local buf = late(function() return say() end)
      assert.equals(1, count(buf))
      assert.equals(1, occurrences(text_of(buf), "[straps] late"))
    end)

    it("causes no error when fn.start_for_unread deletes the session and returns true", function()
      redefine("return function(bufnr) vim.api.nvim_buf_delete(bufnr, { force = true }) return true end")
      local buf = state.new_session()
      _G.replies[buf] = function() send(buf, "[straps] late") return say() end
      start(buf, "go")
      eventually(function() return not vim.api.nvim_buf_is_valid(buf) end)
      vim.wait(50)
      assert.is_false(delivery.pending(buf))
      assert.is_false(noticed("crashed"))
    end)

    it("after a failed stop-and-send is reported with whether the stopped run read its queue", function()
      redefine("return function(bufnr, info) _G.unread(bufnr, info) return false end")
      local buf = state.new_session()
      _G.replies[buf] = function(ctx) pause(ctx, 5000) return say() end
      start(buf, "go")
      eventually(function() return count(buf) == 1 end)
      send(buf, "[straps] late")
      state.open_draft(buf)
      vim.api.nvim_buf_set_lines(buf, state.draft_row(buf) + 1, -1, false, { "my draft" })
      local real = loop.start
      loop.start = function() error("cannot start", 0) end
      require("straps.steering").send(buf, true)
      eventually(function() return #seen == 1 end)
      loop.start = real
      assert.is_true(seen[1].info.read and seen[1].info.stopped)
      assert.is_nil(registry.active_scope())
      vim.wait(50)
      assert.equals(1, occurrences(text_of(buf), "[straps] late"))
    end)

    it("after an aborted stop-and-send is reported with whether the stopped run read its queue", function()
      redefine("return function(bufnr, info) _G.unread(bufnr, info) return false end")
      local buf = state.new_session()
      _G.replies[buf] = function(ctx) pause(ctx, 5000) return say() end
      start(buf, "go")
      eventually(function() return count(buf) == 1 end)
      send(buf, "[straps] late")
      state.open_draft(buf)
      vim.api.nvim_buf_set_lines(buf, state.draft_row(buf) + 1, -1, false, { "my draft" })
      local stop_then = loop.stop_then
      loop.stop_then = function(bufnr, _, abort) return stop_then(bufnr, abort, abort) end
      require("straps.steering").send(buf, true)
      loop.stop_then = stop_then
      eventually(function() return #seen == 1 end)
      assert.is_true(seen[1].info.read and seen[1].info.stopped)
      assert.equals("my draft", vim.trim(state.draft_text(buf)))
    end)

    it("starts no session that the user stopped when fn.start_for_unread returns true", function()
      redefine("return function() return true end")
      local buf = late(function() return say() end)
      local before = count(buf)
      _G.replies[buf] = { function(ctx) send(buf, "[straps] after") pause(ctx, 5000) return say() end }
      start(buf, "again")
      eventually(function() return count(buf) == before + 1 end)
      loop.user_stop(buf)
      settle(buf)
      vim.wait(50)
      assert.equals(before + 1, count(buf))
      assert.equals(1, occurrences(text_of(buf), "[straps] after"))
    end)

    it("uses a definition of fn.start_for_unread for that session only", function()
      local buf, other = state.new_session(), state.new_session()
      assert(registry.define({ name = "fn.start_for_unread", kind = "fn", doc = "test", source = "return function() return false end" },
        { scope = buf }))
      for _, each in ipairs({ buf, other }) do
        _G.replies[each] = { function() send(each, "[straps] late") return say() end, say() }
        start(each, "go")
        settle(each)
        vim.wait(50)
      end
      assert.same({ 1, 2 }, { count(buf), count(other) })
    end)
  end)

  it("starts no run with wake = false", function()
    straps.config.max_turns = 1
    local buf = late(function() return say() end, { wake = false })
    straps.config.max_turns = nil
    assert.equals(1, count(buf))
    assert.equals(1, occurrences(text_of(buf), "[straps] late"))
    assert.is_nil(vim.b[buf].straps_steering)
  end)

  it("after a stop starts one run when that run ends before its first turn", function()
    local buf = state.new_session()
    _G.replies[buf] = function(ctx) pause(ctx, 5000) return say() end
    start(buf, "go")
    eventually(function() return count(buf) == 1 end)
    loop.stop(buf)
    assert.equals("steer", send(buf, "[straps] late"))
    vim.b[buf].straps_max_turns = 0
    local starts = 0
    local id = vim.api.nvim_create_autocmd("User", { pattern = "StrapsRunStart", callback = function(event)
      if event.data.bufnr ~= buf then return end
      starts = starts + 1
      if starts > 20 then vim.b[buf].straps_watch_paused = true end
    end })
    settle(buf)
    vim.wait(100)
    vim.api.nvim_del_autocmd(id)
    assert.equals(1, starts)
    assert.equals(1, occurrences(text_of(buf), "[straps] late"))
    assert.is_nil(vim.b[buf].straps_steering)
  end)

  it("stays queued when Straps cannot write to the transcript", function()
    local buf = state.new_session()
    _G.replies[buf] = function(ctx) pause(ctx, 5000) return say() end
    start(buf, "go")
    eventually(function() return count(buf) == 1 end)
    send(buf, "[straps] one")
    send(buf, "[straps] two")
    loop.stop(buf)
    vim.bo[buf].modifiable = false
    eventually(function() return noticed("message delivery failed") end)
    vim.bo[buf].modifiable = true
    local texts = vim.tbl_map(function(entry) return entry.text end, vim.b[buf].straps_steering or {})
    assert.same({ "[straps] one", "[straps] two" }, texts)
  end)

  it("goes to the transcript without a run when the run is stopped", function()
    local buf = state.new_session()
    _G.replies[buf] = function(ctx) send(buf, "[straps] late") pause(ctx, 5000) return say() end
    start(buf, "go")
    eventually(function() return vim.b[buf].straps_steering ~= nil end)
    loop.stop(buf)
    settle(buf)
    vim.wait(50)
    assert.equals(1, count(buf))
    assert.equals(1, occurrences(text_of(buf), "[straps] late"))
  end)

  it("starts one more run when it comes after a stop that the user did not ask for", function()
    local buf = state.new_session()
    _G.replies[buf] = { function(ctx)
      ctx.await(function(resolve) vim.defer_fn(resolve, 200) end)
      return say()
    end, say("second run") }
    start(buf, "go")
    eventually(function() return count(buf) == 1 end)
    loop.stop(buf)
    assert.is_true(loop.running(buf))
    assert.equals("steer", send(buf, "[straps] after the stop", { source = "agent" }))
    eventually(function() return count(buf) == 2 end)
    settle(buf)
    assert.equals(1, occurrences(text_of(buf), "[straps] after the stop"))
  end)

  it("goes to the transcript when stop and send cannot start a run", function()
    local buf = state.new_session()
    _G.replies[buf] = function(ctx) pause(ctx, 5000) return say() end
    start(buf, "go")
    eventually(function() return count(buf) == 1 end)
    send(buf, "[straps] queued")
    state.open_draft(buf)
    vim.api.nvim_buf_set_lines(buf, state.draft_row(buf) + 1, -1, false, { "typed" })
    local migrations = require("straps.migrations")
    local check = migrations.check
    migrations.check = function() error("migration refused", 0) end
    pcall(require("straps.steering").send, buf, true)
    pcall(vim.wait, 1500, function() return occurrences(text_of(buf), "[straps] queued") == 1 end, 5)
    migrations.check = check
    assert.equals(1, occurrences(text_of(buf), "[straps] queued"))
    assert.is_nil(vim.b[buf].straps_steering)
  end)

  it("takes a queued phone message into the extra run without a notice that it waits", function()
    local buf = state.new_session()
    vim.b[buf].straps_max_turns = 1
    _G.replies[buf] = { function()
      loop.steer(buf, "from the phone", { source = "user", phone = true, quiet = true })
      send(buf, "[straps] late")
      return say()
    end, say() }
    start(buf, "go")
    eventually(function() return count(buf) == 2 end)
    settle(buf)
    assert.is_truthy(requests[2].text:find("from the phone", 1, true))
    assert.is_truthy(requests[2].text:find("[straps] late", 1, true))
    assert.is_false(noticed("a phone message is queued"))
  end)

  it("typed by the user on the last turn returns to the draft", function()
    straps.config.max_turns = 1
    local buf = state.new_session()
    _G.replies[buf] = function() loop.steer(buf, "typed late") return say() end
    start(buf, "go")
    settle(buf)
    straps.config.max_turns = nil
    assert.equals(1, count(buf))
    assert.equals("typed late", vim.trim(state.draft_text(buf)))
  end)

  it("does not restart a session whose run ends before it reads the message", function()
    local buf = state.new_session()
    vim.b[buf].straps_max_turns = 0
    local starts = 0
    local id = vim.api.nvim_create_autocmd("User", { pattern = "StrapsRunStart", callback = function(ev)
      if ev.data.bufnr == buf then starts = starts + 1 end
      if starts > 3 then vim.b[buf].straps_max_turns = 1 end
    end })
    send(buf, "[straps] wake")
    vim.wait(200)
    vim.api.nvim_del_autocmd(id)
    assert.equals(1, starts)
    assert.equals(1, occurrences(text_of(buf), "[straps] wake"))
  end)
end)

it("a context operation that begins between the delivery and the start delays the start", function()
  local operation, finish = context_operation(), nil
  local buf = state.new_session()
  assert.equals("wake", send(buf, "[straps] during"))
  operation(buf, function(ctx) ctx.await(function(resolve) finish = resolve end) end)
  vim.wait(50)
  assert.equals(0, occurrences(text_of(buf), "[straps] during"))
  assert.is_true(delivery.pending(buf))
  finish()
  eventually(function() return count(buf) == 1 end)
  settle(buf)
end)

it("a context operation that begins at a run end delays the run for a message left over", function()
  local operation, finish = context_operation(), nil
  local buf = state.new_session()
  vim.b[buf].straps_max_turns = 1
  _G.replies[buf] = { function() send(buf, "[straps] late") return say() end, say() }
  vim.api.nvim_create_autocmd("User", { pattern = "StrapsRunEnd", once = true, callback = function()
    operation(buf, function(ctx) ctx.await(function(resolve) finish = resolve end) end)
  end })
  start(buf, "go")
  eventually(function() return finish end)
  vim.wait(50)
  assert.equals(1, count(buf))
  finish()
  eventually(function() return count(buf) == 2 end)
  settle(buf)
  assert.is_truthy(requests[2].text:find("[straps] late", 1, true))
end)

it("a queued message stays in the queue when a context transaction fails", function()
  local management = require("straps.context_management")
  local has_pending, snapshot_pending = management.has_pending, management.snapshot_pending
  local buf = state.new_session()
  management.has_pending = function(b) return b == buf or has_pending(b) end
  management.snapshot_pending = function() send(buf, "[straps] late") error("ambiguous", 0) end
  state.append_text(buf, "go")
  pcall(loop.start, buf)
  management.has_pending, management.snapshot_pending = has_pending, snapshot_pending
  assert.equals("fault", select(2, loop.can_start(buf)))
  local before = text_of(buf)
  vim.wait(100)
  assert.equals(before, text_of(buf))
  assert.equals("[straps] late", vim.b[buf].straps_steering[1].text)
end)

it("a stop of a wiped session does nothing", function()
  local buf = state.new_session()
  vim.api.nvim_buf_delete(buf, { force = true })
  assert.has_no.errors(function() loop.user_stop(buf) end)
end)

it("a bridge does not reopen a deleted session", function()
  local buf = state.new_session()
  define("hook.bridge_deleted", "return function() return '[straps] bridged' end")
  local kept = state.new_session()
  local function bridge(session)
    return registry.call("fn.autocmd_bridge", { event = "User", pattern = "BridgeDeleted", entry = "hook.bridge_deleted", bufnr = session })
  end
  local id, other = bridge(buf), bridge(kept)
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.cmd("bdelete! " .. kept)
  vim.api.nvim_exec_autocmds("User", { pattern = "BridgeDeleted" })
  vim.wait(50)
  pcall(vim.api.nvim_del_autocmd, id)
  pcall(vim.api.nvim_del_autocmd, other)
  assert.is_false(vim.api.nvim_buf_is_loaded(kept))
end)

it("a message during a context operation starts the session when the operation ends", function()
  local operation = context_operation()
  local buf, quiet = state.new_session(), state.new_session()
  local finish, finish_quiet
  operation(buf, function(ctx) ctx.await(function(resolve) finish = resolve end) end)
  operation(quiet, function(ctx) ctx.await(function(resolve) finish_quiet = resolve end) end)
  assert.equals("wake", send(buf, "[straps] during"))
  assert.equals("append", send(quiet, "[straps] during", { wake = false }))
  vim.wait(50)
  assert.equals(0, #requests)
  assert.is_true(delivery.pending(buf))
  finish()
  finish_quiet()
  eventually(function() return count(buf) == 1 end)
  settle(buf)
  assert.equals(0, count(quiet))
  assert.equals(1, occurrences(text_of(quiet), "[straps] during"))
end)

describe("spawn_wait", function()
  local function in_parent(fn)
    local parent = state.new_session()
    local result
    _G.probe = function(_, ctx) result = fn(ctx, parent) return "done" end
    _G.replies[parent] = { call("probe"), say() }
    start(parent, "go")
    settle(parent)
    assert(result, text_of(parent))
    return result, parent
  end
  local function spawn(ctx, extra)
    local out = tostring(registry.call("tool.spawn", vim.tbl_extend("force", { task = "work", readonly = true }, extra or {}), ctx))
    return assert(tonumber(out:match("buffer (%d+)")), out)
  end
  local function answers(task, list, ms)
    _G.tasks[task] = vim.tbl_map(function(text)
      return function(ctx)
        pause(ctx, ms or 40)
        if text == "FAIL" then error("HTTP 500", 0) end
        ctx.emit({ type = "text_delta", text = text })
        return say(text)
      end
    end, list)
  end
  local function wait_for(ctx, children) return registry.call("tool.spawn_wait", { buffers = children }, ctx) end

  for _, reported in ipairs({ false, true }) do
    it("waits for the run that a message starts" .. (reported and " in a report_calls child" or ""), function()
      local out, parent = in_parent(function(ctx)
        answers("work", { "FIRST", "SECOND" })
        local child = spawn(ctx, reported and { report_calls = { "read_file" } } or nil)
        assert(wait_for(ctx, { child }):find("FIRST", 1, true))
        vim.b[child].straps_spawn_started_ms = vim.uv.now() - 700000
        registry.call("tool.send_message", { to = tostring(child), text = "again" }, ctx)
        return wait_for(ctx, { child })
      end)
      assert.is_truthy(out:find("SECOND", 1, true), out)
      assert.is_nil(out:find("timed out", 1, true))
      vim.wait(50)
      assert.is_nil(text_of(parent):find("[straps] subagent buffer", 1, true))
    end)
  end

  it("reports how each report_calls child's later run ended", function()
    local out, parent = in_parent(function(ctx)
      answers("job-a", { "FIRST", "FAIL" })
      answers("job-b", { "FIRST", "LATER" })
      local one = spawn(ctx, { task = "job-a", report_calls = { "read_file" } })
      local two = spawn(ctx, { task = "job-b", report_calls = { "read_file" } })
      wait_for(ctx, { one, two })
      for _, child in ipairs({ one, two }) do registry.call("tool.send_message", { to = tostring(child), text = "again" }, ctx) end
      return wait_for(ctx, { one, two })
    end)
    assert.is_truthy(out:find("crashed", 1, true), out)
    assert.is_truthy(out:find("LATER", 1, true), out)
    assert.is_nil(out:find("still running", 1, true), out)
    assert.is_nil(text_of(parent):find("[straps] subagent buffer", 1, true))
  end)

  it("waits for a child whose start waits for a context operation", function()
    local out = in_parent(function(ctx)
      answers("work", { "FIRST", "SECOND" })
      local child = spawn(ctx)
      wait_for(ctx, { child })
      context_operation()(child, function(c) c.await(function(resolve) vim.defer_fn(resolve, 700) end) end)
      registry.call("tool.send_message", { to = tostring(child), text = "again" }, ctx)
      return wait_for(ctx, { child })
    end)
    assert.is_truthy(out:find("SECOND", 1, true), out)
  end)

  it("waits for a child that a message restarts just after it ended", function()
    local out = in_parent(function(ctx)
      answers("work", { "FIRST", "SECOND" }, 400)
      local child = spawn(ctx)
      local id
      id = vim.api.nvim_create_autocmd("User", { pattern = "StrapsRunEnd", callback = function(ev)
        if ev.data.bufnr ~= child then return end
        vim.api.nvim_del_autocmd(id)
        vim.defer_fn(function() send(child, "[straps] more", { source = "agent" }) end, 150)
      end })
      return wait_for(ctx, { child })
    end)
    assert.is_truthy(out:find("SECOND", 1, true), out)
  end)

  local function follow_up(ctx, child) return registry.call("tool.send_message", { to = tostring(child), text = "again" }, ctx) end

  it("returns the answer to a message after the user ran the child again", function()
    local out = in_parent(function(ctx)
      answers("work", { "FIRST", "SECOND", "USER RUN" })
      local child = spawn(ctx, { report_calls = { "read_file" } })
      wait_for(ctx, { child })
      follow_up(ctx, child)
      while occurrences(text_of(child), "SECOND") == 0 or loop.running(child) do pause(ctx, 20) end
      send(child, "mine", { source = "user", wake = true })
      pause(ctx, 200)
      return wait_for(ctx, { child })
    end)
    assert.is_truthy(out:find("SECOND", 1, true), out)
  end)

  it("reports a child that a message restarted after its timeout as finished", function()
    local out = in_parent(function(ctx)
      _G.tasks["job-a"] = { function(c) pause(c, 5000) return say() end, function(c)
        pause(c, 40)
        c.emit({ type = "text_delta", text = "SECOND" })
        return say("SECOND")
      end }
      answers("job-b", { "SIBLING" }, 1500)
      local one, two = spawn(ctx, { task = "job-a" }), spawn(ctx, { task = "job-b" })
      vim.b[one].straps_spawn_timeout_ms = 300
      vim.defer_fn(function() send(one, "[straps] more", { source = "agent" }) end, 900)
      return wait_for(ctx, { one, two })
    end)
    assert.is_truthy(out:find("SECOND", 1, true), out)
    assert.is_nil(out:find("timed out", 1, true), out)
  end)

  it("sends the notice of a user run that ends while the parent waits for a sibling", function()
    local _, parent = in_parent(function(ctx)
      answers("job-a", { "FIRST", "SECOND", "USER RUN" })
      answers("job-b", { "SIBLING" }, 1500)
      local one = spawn(ctx, { task = "job-a", report_calls = { "read_file" } })
      local two = spawn(ctx, { task = "job-b" })
      vim.defer_fn(function() send(one, "[straps] more", { source = "agent" }) end, 300)
      vim.defer_fn(function() send(one, "mine", { source = "user", wake = true }) end, 800)
      return wait_for(ctx, { one, two })
    end)
    vim.wait(100)
    assert.equals(1, occurrences(text_of(parent), "[straps] subagent buffer"))
  end)

  it("sends no notice for a report_calls child that a message restarts at its run end", function()
    local out, parent = in_parent(function(ctx)
      _G.tasks["job-a"] = { function(c) pause(c, 230) return say("FIRST") end, say("SECOND") }
      answers("job-b", { "SIBLING" }, 800)
      local one = spawn(ctx, { task = "job-a", report_calls = { "read_file" } })
      local two = spawn(ctx, { task = "job-b" })
      local id
      id = vim.api.nvim_create_autocmd("User", { pattern = "StrapsRunEnd", callback = function(ev)
        if ev.data.bufnr ~= one then return end
        vim.api.nvim_del_autocmd(id)
        send(one, "[straps] more", { source = "agent" })
      end })
      return wait_for(ctx, { one, two })
    end)
    vim.wait(100)
    assert.is_nil(out:find("still running", 1, true), out)
    assert.equals(0, occurrences(text_of(parent), "[straps] subagent buffer"))
  end)

  it("does not wait for or stop a report_calls child the user restarted", function()
    local child
    local out = in_parent(function(ctx)
      answers("work", { "FIRST" })
      child = spawn(ctx, { report_calls = { "read_file" } })
      wait_for(ctx, { child })
      _G.replies[child] = function(c) pause(c, 5000) return say("USER RUN") end
      vim.b[child].straps_spawn_started_ms = vim.uv.now() - 700000
      send(child, "mine", { source = "user", wake = true })
      eventually(function() return loop.running(child) end)
      return wait_for(ctx, { child })
    end)
    assert.is_truthy(out:find("FIRST", 1, true), out)
    assert.is_true(loop.running(child))
    assert.is_false(loop.stopping(child))
  end)
end)

describe("a stop of the parent", function()
  for source, stops in pairs({ agent = true, user = false }) do
    it((stops and "stops" or "keeps") .. " a report_calls child's later run started by the " .. source, function()
      local parent, child = state.new_session(), nil
      _G.probe = function(_, ctx)
        local out = registry.call("tool.spawn", { task = "work", readonly = true, report_calls = { "read_file" } }, ctx)
        child = tonumber(tostring(out):match("buffer (%d+)"))
        registry.call("tool.spawn_wait", { buffers = { child } }, ctx)
        _G.replies[child] = function(c) pause(c, 5000) return say() end
        send(child, "more", { source = source, wake = true })
        pause(ctx, 5000)
        return "done"
      end
      _G.replies[parent] = { call("probe"), say() }
      start(parent, "go")
      eventually(function() return child and count(child) == 2 end)
      loop.user_stop(parent)
      settle(parent)
      assert.equals(stops, not loop.running(child) or loop.stopping(child))
    end)
  end
end)

describe("prompts of two sessions", function()
  local open, deepest, shown, keys
  local function modal(text)
    open = open + 1
    deepest = math.max(deepest, open)
    shown[#shown + 1] = text
    vim.wait(150, function() return false end, 5)
    open = open - 1
    return keys and keys(text) or 1
  end
  local function ask_permission(name, args, ctx)
    if name ~= "probe" then return true end
    return attention.prompt(ctx, "permission", vim.fn.confirm, "allow " .. args.who, "&Yes", 1) == 1, "denied"
  end
  before_each(function()
    open, deepest, shown, keys = 0, 0, {}, nil
    vim.fn.confirm = modal
    _G.confirm = ask_permission
    _G.probe = function(args) return "ran " .. args.who end
  end)
  local function requesting(who)
    local buf = state.new_session()
    _G.replies[buf] = { call("probe", { who = who }), say() }
    return buf
  end

  it("open one after the other, and each answer reaches its own session", function()
    keys = function(text) return text == "allow one" and 1 or 2 end
    local one, two, three = requesting("one"), requesting("two"), requesting("three")
    for _, buf in ipairs({ one, two, three }) do vim.schedule(function() start(buf, "go") end) end
    eventually(function() return #shown == 3 end)
    for _, buf in ipairs({ one, two, three }) do settle(buf) end
    assert.equals(1, deepest)
    assert.is_truthy(text_of(one):find("ran one", 1, true))
    assert.is_nil(text_of(two):find("ran two", 1, true))
    assert.is_false(attention.modal_open())
  end)

  it("skip a waiting session that is stopped, before and after its turn comes", function()
    local release = attention.hold_modal(nil)
    local one, two, three = requesting("one"), requesting("two"), requesting("three")
    for _, buf in ipairs({ one, two, three }) do start(buf, "go") end
    eventually(function() return attention.permission_wait(three) end)
    vim.wait(30)
    loop.stop(one)
    release()
    loop.stop(two)
    for _, buf in ipairs({ one, two, three }) do settle(buf) end
    assert.same({ "allow three" }, shown)
    assert.is_false(attention.modal_open())
  end)

  it("count no wait after a stopped parallel body waited for its turn", function()
    local release = attention.hold_modal(nil)
    local buf = state.new_session()
    _G.probe = function(_, ctx)
      ctx.run_parallel({
        function(c) return attention.prompt(c, "permission", vim.fn.confirm, "x", "&Yes") end,
        function(c) pause(c, 3000) end,
      })
      return "done"
    end
    _G.confirm = nil
    _G.replies[buf] = { call("probe"), say() }
    start(buf, "go")
    vim.wait(100)
    loop.stop(buf)
    settle(buf)
    release()
    assert.is_false(attention.modal_open())
    local before = attention.wait_ms(buf)
    vim.wait(50)
    assert.equals(before, attention.wait_ms(buf))
    assert.same({}, shown)
  end)

  for _, case in ipairs({ "with options", "with free text" }) do
    it("count no wait after a stopped parallel body waited to ask a question " .. case, function()
      local release = attention.hold_modal(nil)
      local buf = state.new_session()
      _G.probe = function(_, ctx)
        ctx.run_parallel({
          function(c)
            local options = case == "with options" and { "A", "B" } or nil
            return registry.call("tool.ask_user", { question = "Which?", options = options }, c)
          end,
          function(c) pause(c, 3000) end,
        })
        return "done"
      end
      _G.confirm = nil
      _G.replies[buf] = { call("probe"), say() }
      start(buf, "go")
      vim.wait(100)
      assert.is_true(attention.waiting(buf))
      loop.stop(buf)
      settle(buf)
      release()
      assert.is_false(attention.modal_open())
      local before = attention.wait_ms(buf)
      vim.wait(50)
      assert.equals(before, attention.wait_ms(buf))
    end)
  end

  it("keep the lock while a stopped session's blocking input is still open", function()
    local typing, nested = false, false
    vim.ui.input = function(_, fn)
      typing = true
      vim.wait(300, function() return false end, 5)
      typing = false
      fn("typed")
    end
    vim.fn.confirm = function() nested = nested or typing return 1 end
    local asking, one = state.new_session(), requesting("one")
    _G.replies[asking] = { call("ask_user", { question = "Which?" }), say() }
    vim.defer_fn(function() start(one, "go") end, 50)
    vim.defer_fn(function() loop.stop(asking) end, 120)
    start(asking, "go")
    settle(one)
    settle(asking)
    assert.is_truthy(text_of(one):find("ran one", 1, true))
    assert.is_false(nested)
    assert.is_false(attention.modal_open())
  end)

  it("release the prompt when its function raises", function()
    assert.has_error(function() attention.prompt(nil, "permission", function() error("broken", 0) end) end, "broken")
    assert.is_false(attention.modal_open())
  end)

  it("keep a free-text question closed while a permission prompt is open, and the reverse", function()
    local typed, asked_at = nil, nil
    vim.ui.input = function(_, fn) asked_at = open; typed = fn end
    local asking, one = state.new_session(), requesting("one")
    _G.confirm = function(name, args, ctx) return ask_permission(name, args, ctx) end
    _G.replies[asking] = { call("ask_user", { question = "Which?" }), say() }
    vim.schedule(function() start(one, "go") end)
    vim.schedule(function() start(asking, "go") end)
    eventually(function() return typed ~= nil end)
    assert.equals(0, asked_at)
    settle(one)
    local two = requesting("two")
    start(two, "go")
    vim.wait(200)
    assert.same({ "allow one" }, shown)
    typed("the answer")
    settle(two)
    settle(asking)
    assert.same({ "allow one", "allow two" }, shown)
    assert.is_truthy(text_of(asking):find("user answered: the answer", 1, true))
  end)

  it("give two free-text questions their own answers", function()
    local typed = {}
    vim.ui.input = function(_, fn) typed[#typed + 1] = fn end
    local bufs = { state.new_session(), state.new_session() }
    for _, buf in ipairs(bufs) do
      _G.replies[buf] = { call("ask_user", { question = "Which?" }), say() }
      start(buf, "go")
    end
    eventually(function() return #typed == 1 end)
    vim.wait(200)
    assert.equals(1, #typed)
    typed[1]("first")
    eventually(function() return #typed == 2 end)
    typed[2]("second")
    for i, buf in ipairs(bufs) do
      settle(buf)
      assert.is_truthy(text_of(buf):find("user answered: " .. (i == 1 and "first" or "second"), 1, true))
    end
  end)

  local function asks(options)
    local buf = state.new_session()
    _G.replies[buf] = { call("ask_user", { question = "Which?", options = options }), say() }
    return buf
  end
  local function press(buf, key)
    vim.api.nvim_buf_call(buf, function() vim.fn.maparg(key, "n", false, true).callback() end)
  end
  local function is_asking(buf)
    return vim.api.nvim_buf_call(buf, function()
      return vim.fn.maparg("1", "n", false, true).desc == require("straps.questions").KEY_DESC
    end)
  end

  it("wait until a question with options is answered", function()
    local asking, second, one = asks({ "A", "B" }), asks({ "C", "D" }), requesting("one")
    start(asking, "go")
    eventually(function() return is_asking(asking) end)
    start(one, "go")
    eventually(function() return attention.permission_wait(one) end)
    start(second, "go")
    vim.wait(200)
    assert.same({}, shown)
    assert.is_false(is_asking(second))
    press(asking, "2")
    eventually(function() return is_asking(second) end)
    assert.same({ "allow one" }, shown)
    press(second, "1")
    for _, buf in ipairs({ asking, second, one }) do settle(buf) end
    assert.is_truthy(text_of(asking):find("user chose option 2: B", 1, true))
    assert.is_truthy(text_of(second):find("user chose option 1: C", 1, true))
  end)

  it("wait while the user types another answer to a question with options", function()
    local typed
    vim.ui.input = function(_, fn) typed = fn end
    local asking, one = asks({ "A", "B" }), requesting("one")
    start(asking, "go")
    eventually(function() return is_asking(asking) end)
    start(one, "go")
    eventually(function() return attention.permission_wait(one) end)
    assert.is_false(attention.modal_open())
    press(asking, "o")
    eventually(function() return typed ~= nil end)
    assert.is_true(attention.modal_open())
    vim.wait(200)
    assert.same({}, shown)
    typed("mine")
    settle(one)
    settle(asking)
    assert.same({ "allow one" }, shown)
    assert.is_truthy(text_of(asking):find("user answered (free text): mine", 1, true))
  end)

  it("open after the session that asked a question with options is stopped", function()
    local asking, one = asks({ "A", "B" }), requesting("one")
    start(asking, "go")
    eventually(function() return is_asking(asking) end)
    start(one, "go")
    eventually(function() return attention.permission_wait(one) end)
    loop.stop(asking)
    settle(one)
    settle(asking)
    assert.same({ "allow one" }, shown)
  end)

  it("open after a parallel body that asked a question with options is stopped", function()
    local asking, one = state.new_session(), requesting("one")
    local ask = require("straps.questions").ask
    _G.probe = function(args, ctx)
      if args.who then return "ran " .. args.who end
      ctx.run_parallel({ function(c) return ask({ question = "Which?", options = { "A", "B" } }, c) end, function(c) pause(c, 5000) end })
      return "done"
    end
    _G.confirm = function(name, args, ctx) return args.who == nil or ask_permission(name, args, ctx) end
    _G.replies[asking] = { call("probe"), say() }
    start(asking, "go")
    eventually(function() return is_asking(asking) end)
    start(one, "go")
    eventually(function() return attention.permission_wait(one) end)
    loop.stop(asking)
    settle(one)
    assert.same({ "allow one" }, shown)
    settle(asking)
  end)

  it("open after a question with options fails", function()
    local asking, one = asks({ "A", "B" }), requesting("one")
    vim.b[asking].straps_session = nil
    assert.has_error(function() require("straps.questions").ask({ question = "Which?", options = { "A" } }, { bufnr = asking }) end)
    vim.b[asking].straps_session = true
    start(one, "go")
    settle(one)
    assert.same({ "allow one" }, shown)
  end)

  it("leave the focus in the permission review window", function()
    local review = require("straps.permission_review")
    local window, real = vim.api.nvim_get_current_win(), review.review_window
    review.review_window = function() return window end
    local buf = state.new_session()
    _G.replies[buf] = { call("ask_user", { question = "Which?", options = { "A", "B" } }), say() }
    start(buf, "go")
    vim.wait(200)
    assert.equals(-1, vim.fn.bufwinid(buf))
    assert.equals(window, vim.api.nvim_get_current_win())
    review.review_window = real
    eventually(function() return vim.fn.bufwinid(buf) ~= -1 end)
    loop.stop(buf)
    settle(buf)
  end)
end)

it("a user stop keeps the workers of a report_calls child that the user restarted", function()
  local parent = state.new_session()
  local child, worker
  _G.probe = function(_, ctx)
    local out = registry.call("tool.spawn", { task = "work", readonly = true, report_calls = { "read_file" } }, ctx)
    child = tonumber(tostring(out):match("buffer (%d+)"))
    registry.call("tool.spawn_wait", { buffers = { child } }, ctx)
    _G.replies[child] = function(c) pause(c, 5000) return say() end
    send(child, "more", { source = "user", wake = true })
    worker = child_of(child)
    _G.replies[worker] = function(c) pause(c, 5000) return say() end
    start(worker, "worker task")
    pause(ctx, 5000)
    return "done"
  end
  _G.replies[parent] = { call("probe"), say() }
  start(parent, "go")
  eventually(function() return child and count(child) == 2 and worker and count(worker) == 1 end)
  loop.user_stop(parent)
  settle(parent)
  assert.is_true(loop.running(child) and not loop.stopping(child))
  assert.is_true(loop.running(worker) and not loop.stopping(worker))
end)

it("fanout reports the later run of a timed-out worker that ends at once", function()
  local parent = state.new_session()
  local result
  _G.tasks["fan-a"] = { function(c) pause(c, 5000) return say() end, say("SECOND") }
  local id = vim.api.nvim_create_autocmd("User", { pattern = "StrapsRunEnd", callback = function(event)
    local ended = event.data.bufnr
    if vim.b[ended].straps_parent == parent and event.data.cancelled then
      vim.schedule(function() send(ended, "[straps] more", { source = "agent" }) end)
    end
  end })
  _G.probe = function(_, ctx)
    result = tostring(registry.call("tool.fanout", { from = { tasks = { "fan-a" } }, model = "m", timeout_ms = 300 }, ctx))
    return "done"
  end
  _G.replies[parent] = { call("probe"), say() }
  start(parent, "go")
  settle(parent)
  vim.api.nvim_del_autocmd(id)
  assert.is_truthy(result:find("SECOND", 1, true), result)
  assert.is_truthy(result:find("1 finished, 0 timed out", 1, true), result)
end)

it("fanout reports the later run of a worker that was slow to stop", function()
  local parent = state.new_session()
  local result, worker
  _G.tasks["fan-a"] = { function(c) c.await(function(resolve) vim.defer_fn(resolve, 1100) end) return say() end, say("SECOND") }
  local backstop = straps.config.stop_backstop_ms
  straps.config.stop_backstop_ms = 4000
  _G.probe = function(_, ctx)
    vim.defer_fn(function()
      worker = vim.iter(loop.running_sessions()):find(function(buf) return vim.b[buf].straps_parent == parent end)
      if worker and loop.stopping(worker) then send(worker, "[straps] more", { source = "agent" }) end
    end, 700)
    result = tostring(registry.call("tool.fanout", { from = { tasks = { "fan-a" } }, model = "m", timeout_ms = 300 }, ctx))
    return "done"
  end
  _G.replies[parent] = { call("probe"), say() }
  start(parent, "go")
  settle(parent)
  straps.config.stop_backstop_ms = backstop
  assert.is_truthy(result:find("SECOND", 1, true), result)
  assert.is_truthy(result:find("1 finished, 0 timed out", 1, true), result)
end)

it("a user stop covers a report_calls child whose buffer was reloaded, and its worker", function()
  local parent = state.new_session()
  local child, worker
  _G.tasks["reloaded task"] = function(c) pause(c, 5000) return say() end
  _G.probe = function(_, ctx)
    local out = registry.call("tool.spawn", { task = "reloaded task", readonly = true, report_calls = { "read_file" } }, ctx)
    child = tonumber(tostring(out):match("buffer (%d+)"))
    worker = child_of(child)
    _G.replies[worker] = function(c) pause(c, 5000) return say() end
    start(worker, "worker task")
    pause(ctx, 5000)
    return "done"
  end
  _G.replies[parent] = { call("probe"), say() }
  start(parent, "go")
  eventually(function() return child and count(child) == 1 and worker and count(worker) == 1 end)
  vim.api.nvim_buf_call(child, function() vim.cmd("silent! write | edit!") end)
  assert.is_true(loop.running(child))
  loop.user_stop(parent)
  for _, buf in ipairs({ child, worker }) do assert.is_true(not loop.running(buf) or loop.stopping(buf)) end
end)

it("two sessions that answer each other go on until the user stops one", function()
  local one, two = state.new_session(), state.new_session()
  for from, to in pairs({ [one] = two, [two] = one }) do
    _G.replies[from] = function(ctx, req)
      pause(ctx, 2)
      if last_text(req):find("from agent", 1, true) then
        return call("send_message", { to = tostring(to), text = "again" }, "c" .. #requests)
      end
      return say()
    end
  end
  send(one, state.agent_message("two", two, "start"), { source = "agent" })
  eventually(function() return #requests > 25 end)
  loop.user_stop(one)
  settle(two)
  settle(one)
  local total = #requests
  vim.wait(200)
  assert.equals(total, #requests)
end)
