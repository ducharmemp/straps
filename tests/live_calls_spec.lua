local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
dofile(root .. "/tests/helpers/route_stub.lua").install()
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
vim.env.XDG_DATA_HOME = vim.fn.tempname()
local straps = require("straps").setup({})
straps.config.session_dir = vim.fn.tempname()
straps.config.stop_backstop_ms = 300
local registry, state, loop, ui = require("straps.registry"), require("straps.state"), require("straps.loop"), require("straps.ui")
local api = vim.api
local progress_ns = api.nvim_create_namespace("straps_progress")
vim.o.columns, vim.o.lines = 100, 40

local function define(name, source, extra)
  registry.define(vim.tbl_extend("force", { name = name, kind = name:match("^[^.]+"), doc = "live call fixture", source = source },
    extra or {}), { scope = "global" })
end
define("hook.confirm", "return function(name, input, ctx) return _G.live.confirm(name, input, ctx) end")
define("fn.provider", "return function(req, ctx) return _G.live.provider(ctx) end")
for name, read in pairs({ together = true, ordered = false }) do
  define("tool." .. name, "return function(input, ctx) return _G.live.tool(input, ctx) end", { capability = "read", read = read })
end

local hrtime, skew = vim.uv.hrtime, 0
local buf, waiting, calls_after_batch
_G.live = {}
before_each(function()
  skew, waiting, calls_after_batch = 0, {}, nil
  vim.uv.hrtime = function() return hrtime() + skew * 1e9 end
  registry.remove("hook.on_progress", { scope = "global" })
  ui.setup()
  _G.live.confirm = function() return true end
  _G.live.tool = function(input, ctx)
    ctx.await(function(resolve) waiting[input.name] = resolve end)
    if input.fail then error(input.fail, 0) end
    return "result of " .. input.name
  end
end)
after_each(function()
  vim.uv.hrtime = hrtime
  if buf and loop.running(buf) then
    loop.stop(buf)
    vim.wait(2000, function() return not loop.running(buf) end, 5)
  end
  vim.cmd("silent! tabonly | silent! only")
end)

local function call(tool, name, extra)
  return { type = "tool_use", id = name, name = tool, input = vim.tbl_extend("force", { name = name }, extra or {}) }
end

local function start(content, lines, before)
  local sent = false
  _G.live.provider = function()
    if sent then
      calls_after_batch = loop.calls(buf) or false
      return { content = { { type = "text", text = "finished" } }, stop_reason = "end_turn" }
    end
    sent = true
    return { content = content, stop_reason = "tool_use" }
  end
  buf = state.new_session()
  if before then before(buf) end
  state.append_text(buf, lines or "go")
  api.nvim_set_current_buf(buf)
  ui.apply_fold_opts(buf)
  loop.start(buf)
  return buf
end

local function settle(ms) vim.wait(ms or 60, function() return false end, 5) end

local function watch_clear()
  local changed, cleared = ui.calls_changed, nil
  ui.calls_changed = function(bufnr)
    cleared = loop.calls(bufnr) == nil
    changed(bufnr)
  end
  return function()
    ui.calls_changed = changed
    return cleared
  end
end

local function states()
  local calls, ended = loop.calls(buf)
  return vim.tbl_map(function(item) return item.state end, calls or {}), ended
end

local function screen(win)
  vim.cmd("redraw")
  local pos, out = vim.fn.win_screenpos(win or 0), {}
  for row = pos[1], pos[1] + api.nvim_win_get_height(win or 0) - 1 do
    local cells = {}
    for col = pos[2], pos[2] + api.nvim_win_get_width(win or 0) - 1 do cells[#cells + 1] = vim.fn.screenstring(row, col) end
    out[#out + 1] = (table.concat(cells):gsub("%s+$", ""))
  end
  return out
end

local function rows(win)
  return vim.tbl_filter(function(line) return line:find("^▸ %l+ed") or line:find("^▸ together") end, screen(win))
end

local function progress_row(win)
  for i, line in ipairs(screen(win)) do
    if line:find(":StrapsStop", 1, true) then return line:match("^(.-) · <CR>"), i end
  end
end

local function finish(name)
  waiting[name]()
  settle()
end

local function wait_for(name) assert(vim.wait(2000, function() return waiting[name] ~= nil end, 5), name .. " did not start") end
local function wait_done() assert(vim.wait(3000, function() return not loop.running(buf) end, 5), "run did not end") end

describe("parallel calls", function()
  it("show the time while they run and the outcome when they end", function()
    start({ call("together", "a"), call("together", "b", { fail = "broken" }), call("together", "c") })
    wait_for("c")
    settle()
    assert.same({ "▸ together  a", "▸ together  b", "▸ together  c" }, rows())
    assert.same({ "running", "running", "running" }, (states()))
    skew = 42
    finish("a")
    assert.same({ "▸ together · ok  a", "▸ together · 42s   b", "▸ together · 42s   c" }, rows())
    assert.equals("⚙ 1/3 calls finished · 42s", (progress_row()))
    finish("b")
    assert.same({ "ok", "failed", "running" }, (states()))
    assert.same({ "▸ together · ok  a", "▸ together · failed  b", "▸ together · 42s   c" }, rows())
    assert.equals("2/3 calls finished", ui.progress_info(buf).phase)
    finish("c")
    wait_done()
    settle()
    assert.same({ "▸ together · ok  a", "▸ together · failed  b", "▸ together · ok  c" }, rows())
    assert.is_false(calls_after_batch)
  end)

  it("name the call whose permission check is slow", function()
    local release
    _G.live.confirm = function(_, input, ctx)
      if input.name == "b" then ctx.await(function(resolve) release = resolve end) end
      return input.name ~= "b", "no"
    end
    start({ call("together", "a"), call("together", "b"), call("together", "c") })
    assert(vim.wait(2000, function() return release ~= nil end, 5))
    settle()
    assert.same({ "queued", "permission", "queued" }, (states()))
    assert.same({ "▸ together  a", "▸ together  b", "▸ together  c" }, rows())
    skew = 3
    settle(700)
    assert.same({ "▸ together  a", "▸ together · permission  b", "▸ together  c" }, rows())
    assert.equals("⚙ permission: together · 3s", (progress_row()))
    release()
    wait_for("c")
    settle()
    assert.same({ "running", "failed", "running" }, (states()))
    assert.truthy(progress_row():find("^⚙ 1/3 calls finished · %d+s$"))
  end)
end)

describe("serial calls", function()
  it("show done until their result is processed, and a failure or exit code at once", function()
    start({ call("ordered", "a"), call("ordered", "b", { fail = "broken" }), call("ordered", "c") })
    wait_for("a")
    skew = 9
    settle(700)
    assert.same({ "▸ ordered · 9s    a", "▸ ordered  b", "▸ ordered  c" }, rows())
    assert.same({ "running", "queued", "queued" }, (states()))
    finish("a")
    finish("b")
    assert.same({ "done", "failed", "running" }, (states()))
    assert.same({ "▸ ordered · done  a", "▸ ordered · failed  b", "▸ ordered  c" }, rows())
    assert.equals(2, select(2, loop.calls(buf)))
    assert.equals("⚙ ordered · 0s", (progress_row()))
    finish("c")
    wait_done()
    settle()
    assert.same({ "▸ ordered · ok  a", "▸ ordered · failed  b", "▸ ordered · ok  c" }, rows())
    assert.is_false(calls_after_batch)
  end)

  it("show a slow permission check, and a refusal while later calls run", function()
    local release
    _G.live.confirm = function(_, input, ctx)
      if input.name == "a" then ctx.await(function(resolve) release = resolve end) end
      return input.name ~= "a", "no"
    end
    start({ call("ordered", "a"), call("ordered", "b") })
    assert(vim.wait(2000, function() return release ~= nil end, 5))
    skew = 3
    settle(700)
    assert.same({ "▸ ordered · permission  a", "▸ ordered  b" }, rows())
    release()
    wait_for("b")
    settle()
    assert.same({ "▸ ordered · failed  a", "▸ ordered  b" }, rows())
  end)

  it("show the exit code of a default shell command when it ends", function()
    start({ { type = "tool_use", id = "x", name = "bash", input = { command = "exit 3" } }, call("ordered", "b") })
    wait_for("b")
    settle()
    local text = table.concat(screen(), "\n")
    assert.truthy(text:find("▸ bash · exit 3  exit 3", 1, true), text)
  end)

  it("keep the state of a call that a stop has not ended", function()
    straps.config.stop_backstop_ms = 1500
    finally(function() straps.config.stop_backstop_ms = 300 end)
    start({ call("ordered", "a"), call("ordered", "b") })
    wait_for("a")
    skew = 5
    loop.stop(buf)
    settle()
    assert.same({ "running", "queued" }, (states()))
    wait_done()
    settle()
    assert.same({ "▸ ordered · ok  a", "▸ ordered · failed  b" }, rows())
  end)

  it("leave no state on screen after a context transaction fault", function()
    define("tool.context_retrieve", "return function() return 'retrieved' end", { capability = "read" })
    local management = require("straps.context_management")
    local append_result = management.append_result
    management.append_result = function() return { status = "ambiguous", terminal = true, error = "uncertain write" } end
    finally(function() management.append_result = append_result end)
    start({ call("context_retrieve", "a"), call("ordered", "b") })
    wait_for("b")
    skew = 42
    settle(700)
    assert.truthy(table.concat(screen(), "\n"):find("▸ context_retrieve · done  a", 1, true))
    assert.same({ "▸ ordered · 42s   b" }, rows())
    local cleared = watch_clear()
    finish("b")
    wait_done()
    settle()
    assert.is_true(cleared())
    assert.truthy(table.concat(screen(), "\n"):find("▸ context_retrieve  a", 1, true))
    assert.same({ "▸ ordered  b" }, rows())
  end)

  it("drop the state when a call raises out of the batch", function()
    _G.live.confirm = function(_, input) if input.name == "b" then error("confirm broke") end return true end
    local cleared = watch_clear()
    start({ call("ordered", "a"), call("ordered", "b") })
    wait_done()
    settle()
    assert.is_true(cleared())
    assert.equals(2, #rows())
    for _, row in ipairs(rows()) do assert.truthy(row:find("failed", 1, true), row) end
  end)
end)

it("the target keeps its column from 2 to 999 seconds, outside the color of the time", function()
  start({ call("ordered", "a"), call("ordered", "b") })
  wait_for("a")
  local since = loop.calls(buf)[1].since
  local first = vim.iter(state.list_blocks(buf)):find(function(block) return block.kind == "tool_use" end).marker_lnum
  local function summary(seconds)
    vim.uv.hrtime = function() return since + seconds * 1e9 end
    ui.calls_changed(buf)
    settle()
    return vim.list_slice(ui._fold_summary(buf, first), 3)
  end
  assert.same({ { "  a", "Normal" } }, summary(1))
  for seconds, target in pairs({ [2] = "    a", [9] = "    a", [10] = "   a", [60] = "   a", [999] = "  a", [1000] = "  a" }) do
    assert.same({ { " · ", "StrapsRule" }, { seconds .. "s", "StrapsTool" }, { target, "Normal" } }, summary(seconds))
  end
end)

it("a shortened target leaves room for the padded time", function()
  start({ call("ordered", ("long"):rep(20)), call("ordered", "b") })
  wait_for(("long"):rep(20))
  skew = 5
  settle(700)
  local first = vim.iter(state.list_blocks(buf)):find(function(block) return block.kind == "tool_use" end).marker_lnum
  local text = table.concat(vim.tbl_map(function(chunk) return chunk[1] end, ui._fold_summary(buf, first, 30)))
  assert.truthy(text:find("…", 1, true))
  assert.equals(30, vim.fn.strdisplaywidth(text))
end)

describe("matching calls to transcript blocks", function()
  it("compares names, so calls without ids do not take another tool's state", function()
    define("tool.other", "return function(input, ctx) return _G.live.tool(input, ctx) end", { capability = "read", read = false })
    local content = { call("ordered", "a"), call("other", "b"), call("ordered", "c") }
    for _, item in ipairs(content) do item.id = nil end
    start(content, nil, function(session)
      state.append(session, "user", nil, "earlier")
      state.append(session, "tool_use", { name = "ordered" }, '{"name":"old"}')
      state.append(session, "user", nil, "then")
    end)
    wait_for("a")
    skew = 5
    local blocks = vim.tbl_filter(function(b) return b.kind == "tool_use" end, state.list_blocks(buf))
    api.nvim_buf_set_lines(buf, blocks[3].marker_lnum - 1, blocks[4].marker_lnum - 1, false, {})
    settle(700)
    assert.same({ "▸ ordered  old", "▸ ordered  a", "▸ ordered  c" }, rows())
  end)

  it("shows the state of calls without an id while the batch runs", function()
    local first, second = call("together", "a"), call("together", "b")
    first.id, second.id = nil, nil
    start({ first, second })
    wait_for("b")
    skew = 5
    finish("a")
    assert.same({ "▸ together · ok  a", "▸ together · 5s    b" }, rows())
  end)

  it("covers text between calls and equal ids", function()
    local first, second = call("ordered", "a"), call("ordered", "b")
    second.id = "a"
    start({ first, { type = "text", text = "then" }, second, call("ordered", "c") })
    wait_for("a")
    finish("a")
    skew = 5
    settle(700)
    assert.same({ "▸ ordered · done  a", "▸ ordered · 5s    b", "▸ ordered  c" }, rows())
    finish("b")
    finish("c")
    wait_done()
    settle()
    assert.same({ "▸ ordered · ok  a", "▸ ordered · ok  b", "▸ ordered · ok  c" }, rows())
  end)

  it("shows no state after a call block was deleted", function()
    start({ call("ordered", "a"), call("ordered", "b"), call("ordered", "c") }, nil, function(session)
      state.append(session, "user", nil, "earlier")
      state.append(session, "tool_use", { id = "old", name = "ordered" }, '{"name":"old"}')
      state.append(session, "user", nil, "then")
    end)
    wait_for("a")
    skew = 5
    local blocks = vim.tbl_filter(function(b) return b.kind == "tool_use" end, state.list_blocks(buf))
    api.nvim_buf_set_lines(buf, blocks[3].marker_lnum - 1, blocks[4].marker_lnum - 1, false, {})
    settle(700)
    assert.same({ "▸ ordered  old", "▸ ordered  a", "▸ ordered  c" }, rows())
  end)
end)

describe("repainting", function()
  it("is the only thing that moves a time forward, so call_repaints covers every change", function()
    start({ call("ordered", "a"), call("ordered", "b") })
    wait_for("a")
    settle()
    local before = ui.call_repaints(buf)
    skew = 50
    vim.cmd("redraw!")
    assert.same({ "▸ ordered  a", "▸ ordered  b" }, rows())
    assert.equals(before, ui.call_repaints(buf))
    settle(700)
    assert.same({ "▸ ordered · 50s   a", "▸ ordered  b" }, rows())
    assert.is_true(ui.call_repaints(buf) > before)
  end)

  it("updates every window on the session with a redefined progress hook", function()
    define("hook.on_progress", "return function() end")
    start({ call("ordered", "a"), call("ordered", "b") })
    local first = api.nvim_get_current_win()
    vim.cmd("split")
    ui.apply_fold_opts(buf)
    wait_for("a")
    screen()
    skew = 7
    settle(700)
    for _, win in ipairs({ first, api.nvim_get_current_win() }) do
      assert.same({ "▸ ordered · 7s    a", "▸ ordered  b" }, rows(win))
    end
  end)

  it("draws no frame itself, so pending folds and headers come first", function()
    local frames, during = 0, 0
    api.nvim_set_decoration_provider(api.nvim_create_namespace("live_calls_frames"), { on_end = function() frames = frames + 1 end })
    local redraw = api.nvim__redraw
    api.nvim__redraw = function(opts)
      local before = frames
      redraw(opts)
      during = during + frames - before
    end
    finally(function()
      api.nvim__redraw = redraw
      api.nvim_set_decoration_provider(api.nvim_create_namespace("live_calls_frames"), {})
    end)
    start({ call("ordered", "a") })
    wait_for("a")
    finish("a")
    wait_done()
    screen()
    assert.is_true(frames > 0)
    assert.equals(0, during)
  end)

  it("goes on after the session buffer was unloaded and opened again", function()
    start({ call("ordered", "a"), call("ordered", "b") })
    wait_for("a")
    vim.cmd("enew")
    vim.cmd("bunload! " .. buf)
    settle(700)
    api.nvim_set_current_buf(buf)
    ui.apply_fold_opts(buf)
    skew = 9
    settle(700)
    local blocks = vim.tbl_filter(function(block) return block.kind == "tool_use" end, state.list_blocks(buf))
    assert.equals(2, #blocks)
    assert.truthy(vim.fn.foldtextresult(blocks[1].marker_lnum):find("ordered · %d+s"))
  end)

  it("stops by itself when the batch is gone without a report", function()
    start({ call("ordered", "a") })
    wait_for("a")
    settle()
    local calls = loop.calls
    loop.calls = function() end
    finally(function() loop.calls = calls end)
    settle(700)
    local after = ui.call_repaints(buf)
    settle(700)
    assert.equals(after, ui.call_repaints(buf))
  end)

  it("stops when no call needs a clock", function()
    start({ call("ordered", "a") })
    wait_for("a")
    settle(600)
    local during = ui.call_repaints(buf)
    settle(1100)
    assert.is_true(ui.call_repaints(buf) >= during + 2)
    finish("a")
    wait_done()
    settle()
    local after = ui.call_repaints(buf)
    settle(1100)
    assert.equals(after, ui.call_repaints(buf))
  end)
end)

it("deleting the session buffer during a batch raises no error", function()
  start({ call("ordered", "a"), call("ordered", "b") })
  wait_for("a")
  settle()
  vim.v.errmsg = ""
  waiting.a()
  api.nvim_buf_delete(buf, { force = true })
  ui.calls_changed(buf)
  settle(700)
  assert.equals("", vim.v.errmsg)
  assert.equals(0, ui.call_repaints(buf))
end)

describe("the progress line", function()
  it("sits below the last closed call in a window that is not current", function()
    start({ call("ordered", "a"), call("ordered", "b") })
    local session = api.nvim_get_current_win()
    vim.cmd("new")
    wait_for("a")
    settle(700)
    local _, row = progress_row(session)
    assert.truthy(screen(session)[row - 1]:find("▸ ordered  b", 1, true))
  end)

  it("sits below the last closed call, above the draft", function()
    start({ call("ordered", "a"), call("ordered", "b") })
    wait_for("a")
    settle()
    local label, row = progress_row()
    assert.equals("⚙ ordered · 0s", label)
    assert.truthy(screen()[row - 1]:find("▸ ordered  b", 1, true))
    local mark = api.nvim_buf_get_extmarks(buf, progress_ns, 0, -1, { details = true })[1]
    assert.is_true(mark[4].virt_lines_above)
    finish("a")
    finish("b")
    wait_done()
    assert.same({}, api.nvim_buf_get_extmarks(buf, progress_ns, 0, -1, {}))
  end)

  it("shows in a full window with the cursor in the draft", function()
    start({ call("ordered", "a"), call("ordered", "b") }, ("line\n"):rep(60) .. "go")
    state.open_draft(buf)
    wait_for("a")
    vim.cmd("normal! G")
    settle()
    assert.equals("⚙ ordered · 0s", (progress_row()))
  end)
end)
