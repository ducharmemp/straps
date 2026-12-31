-- tests/agents_buffer_spec.lua — the agents buffer (straps://agents): a single
-- ordinary buffer listing ALL sessions (running / loaded / saved) with a tiny
-- keymap grammar. Covers all_sessions() classification, fn.agents_render (a
-- redefinable registry fn), the module-table line map, the <CR>/x/i/r keymaps,
-- the two refresh seams (loop.progress + BufEnter/BufWinEnter), the debounce,
-- and the no-op while the agents buffer is hidden.
--   busted tests/agents_buffer_spec.lua
-- No network: fn.provider is redefined with scripted stubs. Plain asserts.

local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

-- Runs `fn` at test time, in document order with the surrounding `it`s (the
-- old runner executed cases inline; busted collects first, then runs).
local function step(fn)
  local info = debug.getinfo(fn, "S")
  describe("step@" .. info.short_src .. ":" .. info.linedefined, function() setup(fn) end)
end

-- setup() is REQUIRED: fn.agents_render is registered in ui.setup().
local straps = require("straps").setup({})
straps.config.session_dir = vim.fn.tempname() -- hermetic: never the real data dir
require("straps.provider").register() -- fn.provider default (overridden below)

local ui = require("straps.ui")
local state = require("straps.state")
local loop = require("straps.loop")
local registry = require("straps.registry")


local function define(name, kind, doc, source)
  registry.define({ name = name, kind = kind, doc = doc, source = source })
end

-- Allow every confirm-gated call (loop start/stop paths never prompt in tests).
define("hook.confirm", "hook", "test: allow everything", "return function() return true end")

-- A provider that parks in ctx.await until cancelled — a genuinely RUNNING
-- session that never finishes on its own, so loop.running(bufnr) stays true.
local function define_parked_provider()
  define("fn.provider", "fn", "test: parks until cancelled", [==[
return function(req, ctx)
  ctx.await(function(resolve)
    ctx.on_cancel(function() resolve("killed") end)
    vim.defer_fn(function() resolve("timeout") end, 60000)
  end)
  if ctx.cancelled() then
    return { content = {}, stop_reason = "cancelled" }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } }
end
]==])
end

-- Find the straps://agents buffer by exact name (the tool's own rule).
local function agents_buf()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b)
      and vim.api.nvim_buf_get_name(b) == "straps://agents" then
      return b
    end
  end
end

local function lines_of(bufnr)
  return vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
end

local function has_line(bufnr, needle)
  for _, l in ipairs(lines_of(bufnr)) do
    if l:find(needle, 1, true) then return true end
  end
  return false
end

local function line_index(bufnr, needle)
  for i, l in ipairs(lines_of(bufnr)) do
    if l:find(needle, 1, true) then return i end
  end
end

-- ── Case 9 FIRST: zero sessions, before any session buffer exists ──────────
it("zero sessions renders the empty-state line", function()
  local buf = ui.open_agents("")
  assert(buf, "open_agents returned no buffer")
  assert(has_line(buf, "no agent sessions"), "missing empty-state line")
  -- The keymap legend lives in the winbar, not the buffer.
  assert(not has_line(buf, "<CR> open"), "legend leaked into the buffer text")
  local wb = vim.wo[vim.api.nvim_get_current_win()].winbar
  assert(wb:find("straps.ui'.winbar", 1, true), "agents window missing the winbar dispatcher: " .. wb)
  assert(ui.winbar():find("<CR> open", 1, true),
    "winbar dispatcher does not render the keymap legend in the agents window")
  assert(vim.bo[buf].modifiable == false, "buffer left modifiable")
  -- Counterfactual: the empty-state text is what we assert on.
  local snap = table.concat(lines_of(buf), "\n")
  assert(snap:find("no agent sessions", 1, true), "empty-state assertion subject absent")
  -- Close it so later cases open a fresh one against real sessions.
  vim.cmd("bwipeout! " .. buf)
end)

-- Build the three kinds of session used across the rest of the suite.
-- saved: a file-backed transcript with a user block, then buffer wiped.
local saved_path
local loaded_buf
local running_buf
step(function()
  do
    local b = state.new_session()
    state.append(b, "user", nil, "a saved conversation prompt")
    saved_path = vim.api.nvim_buf_get_name(b)
    vim.cmd("bwipeout! " .. b)
  end
  -- loaded: a file-backed session buffer kept loaded, no run.
  loaded_buf = state.new_session()
  -- running: a parked provider session.
  define_parked_provider()
  running_buf = state.new_session()
  state.append_text(running_buf, "keep running")
  loop.start(running_buf)
  assert(vim.wait(2000, function() return loop.running(running_buf) end, 10),
    "running session never started")
end)

it("all_sessions classifies each session into exactly one set", function()
  local sets = ui.all_sessions()
  local function in_running(bn)
    for _, a in ipairs(sets.running) do if a.bufnr == bn then return true end end
    return false
  end
  local function in_loaded(bn)
    for _, l in ipairs(sets.loaded) do if l.bufnr == bn then return true end end
    return false
  end
  local function in_saved(p)
    local abs = vim.fn.fnamemodify(p, ":p")
    for _, s in ipairs(sets.saved) do
      if vim.fn.fnamemodify(s.path, ":p") == abs then return true end
    end
    return false
  end

  assert(in_running(running_buf), "running session not in .running")
  assert(not in_loaded(running_buf), "running session also in .loaded")

  assert(in_loaded(loaded_buf), "loaded session not in .loaded")
  assert(not in_running(loaded_buf), "loaded session also in .running")

  assert(in_saved(saved_path), "saved transcript not in .saved")
  -- Counterfactual: the saved path must NOT appear once a buffer loads it.
  -- (Membership-by-path is the assertion subject; verify exclusivity.)
  local loaded_names = {}
  for _, l in ipairs(sets.loaded) do
    loaded_names[vim.fn.fnamemodify(vim.api.nvim_buf_get_name(l.bufnr), ":p")] = true
  end
  assert(not loaded_names[vim.fn.fnamemodify(saved_path, ":p")],
    "saved path collided with a loaded buffer")
end)

it("render shows Agents then Saved, omits empty, map resolves", function()
  local buf = ui.open_agents("")
  local ls = lines_of(buf)
  local agents_h, saved_h
  for lnum = 1, #ls do
    local e = ui._agents_line(buf, lnum)
    if e and e.id == "section:agents" then agents_h = lnum end
    if e and e.id == "section:saved" then saved_h = lnum end
  end
  assert(agents_h and saved_h, "missing Agents or Saved section header")
  assert(agents_h < saved_h, "sections out of Agents/Saved order")
  assert(vim.bo[buf].modifiable == false, "buffer left modifiable")
  assert(not ls[#ls]:find("<CR> open", 1, true), "legend footer should be gone from the buffer")

  -- The line map resolves a known saved row to the right entry.
  local abs = vim.fn.fnamemodify(saved_path, ":p")
  local resolved
  for lnum = 1, #ls do
    local e = ui._agents_line(buf, lnum)
    if e and e.kind == "saved" and vim.fn.fnamemodify(e.path, ":p") == abs then
      resolved = e
      break
    end
  end
  assert(resolved, "line map did not resolve the saved row to its path")

  -- And a running row resolves to the running bufnr.
  local run_resolved
  for lnum = 1, #ls do
    local e = ui._agents_line(buf, lnum)
    if e and e.kind == "running" and e.bufnr == running_buf then
      run_resolved = e
      break
    end
  end
  assert(run_resolved, "line map did not resolve the running row to its bufnr")
end)

it("render is idempotent: two renders, identical lines and extmark count", function()
  local buf = ui.open_agents("")
  local ns = vim.api.nvim_create_namespace("straps_agents")
  registry.try_call("fn.agents_render", buf)
  local lines1 = table.concat(lines_of(buf), "\n")
  local marks1 = #vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})
  registry.try_call("fn.agents_render", buf)
  local lines2 = table.concat(lines_of(buf), "\n")
  local marks2 = #vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})
  assert(lines1 == lines2, "two renders produced different lines")
  assert(marks1 == marks2, "two renders produced different extmark counts ("
    .. marks1 .. " vs " .. marks2 .. ")")
  assert(marks1 > 0, "no extmarks drawn")
end)

it("<CR> on a saved row resumes it; on a loaded row shows it", function()
  local buf = ui.open_agents("")
  -- Put cursor on the saved row and fire <CR>.
  local abs = vim.fn.fnamemodify(saved_path, ":p")
  local ls = lines_of(buf)
  local saved_lnum
  for lnum = 1, #ls do
    local e = ui._agents_line(buf, lnum)
    if e and e.kind == "saved" and vim.fn.fnamemodify(e.path, ":p") == abs then
      saved_lnum = lnum
      break
    end
  end
  assert(saved_lnum, "no saved row to test <CR>")

  -- Drive the handler with the cursor set, as the real keymap does.
  vim.api.nvim_win_set_cursor(0, { saved_lnum, 0 })
  -- Ensure the agents buffer is the current window/buffer for the handler.
  ui._agents_key(buf, "cr")

  -- A straps_session buffer for that path now exists and is displayed.
  local shown
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    local b = vim.api.nvim_win_get_buf(w)
    if vim.fn.fnamemodify(vim.api.nvim_buf_get_name(b), ":p") == abs
      and vim.b[b].straps_session == true then
      shown = b
      break
    end
  end
  assert(shown, "saved <CR> did not open+display a session buffer for the path")

  -- Loaded row: show_session brings it on screen.
  local buf2 = ui.open_agents("")
  local ls2 = lines_of(buf2)
  local loaded_lnum
  for lnum = 1, #ls2 do
    local e = ui._agents_line(buf2, lnum)
    if e and e.kind == "loaded" and e.bufnr == loaded_buf then
      loaded_lnum = lnum
      break
    end
  end
  assert(loaded_lnum, "no loaded row to test <CR>")
  vim.api.nvim_win_set_cursor(0, { loaded_lnum, 0 })
  ui._agents_key(buf2, "cr")
  local loaded_shown = false
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(w) == loaded_buf then loaded_shown = true end
  end
  assert(loaded_shown, "loaded <CR> did not display the session buffer")
end)

it("<CR> replaces the agents buffer in the current window (oil-style), jumplist set", function()
  -- A dedicated loaded session and a single window showing only the agents
  -- buffer, so we can assert reuse-not-split and the <C-o> return jump.
  local session_buf = state.new_session()
  vim.cmd("only")
  local buf = ui.open_agents("")
  local win = vim.api.nvim_get_current_win()
  assert(vim.api.nvim_win_get_buf(win) == buf, "agents buffer not in the current window")
  local wins_before = #vim.api.nvim_list_wins()

  local loaded_lnum
  for l = 1, vim.api.nvim_buf_line_count(buf) do
    local e = ui._agents_line(buf, l)
    if e and e.kind == "loaded" and e.bufnr == session_buf then
      loaded_lnum = l
      break
    end
  end
  assert(loaded_lnum, "no loaded row resolving to the new session buffer")
  vim.api.nvim_win_set_cursor(win, { loaded_lnum, 0 })
  ui._agents_key(buf, "cr")

  -- Same window count (no split), and that window now shows the session buffer.
  assert(#vim.api.nvim_list_wins() == wins_before,
    "<CR> from the agents buffer opened a split instead of reusing the window")
  assert(vim.api.nvim_win_get_buf(win) == session_buf,
    "the current window does not show the selected session buffer")

  -- <C-o> steps back to the agents buffer (oil-style jumplist navigation).
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-o>", true, false, true), "nx", false)
  assert(vim.api.nvim_win_get_buf(win) == buf,
    "<C-o> did not return to the agents buffer (jumplist entry missing)")
end)

it("g<CR> starts a stopped loaded session explicitly", function()
  -- Ensure provider is a quick stub to avoid network
  define("fn.provider", "fn", "test: one-turn", [==[
return function(req, ctx)
  return { stop_reason = "end_turn", content = { { type = "text", text = "ok" } } }
end]==])
  local buf = ui.open_agents("")
  local lnum
  for l = 1, vim.api.nvim_buf_line_count(buf) do
    local e = ui._agents_line(buf, l)
    if e and e.kind == "loaded" and e.bufnr == loaded_buf then lnum = l break end
  end
  assert(lnum, "no loaded row for loaded_buf to test g<CR>")
  assert(not loop.running(loaded_buf), "precondition: not running")
  vim.api.nvim_win_set_cursor(0, { lnum, 0 })
  ui._agents_key(buf, "gcr")
  assert(vim.wait(2000, function() return not loop.running(loaded_buf) end, 10),
    "g<CR> did not start and complete the run")
end)

it("cr on a stale loaded row notifies and re-renders", function()
  -- A fresh loaded session, distinct from loaded_buf used by earlier cases.
  local session_buf = state.new_session()
  local buf = ui.open_agents("")

  -- Find the loaded row that resolves to this session buffer.
  local loaded_lnum
  for l = 1, vim.api.nvim_buf_line_count(buf) do
    local e = ui._agents_line(buf, l)
    if e and e.kind == "loaded" and e.bufnr == session_buf then
      loaded_lnum = l
      break
    end
  end
  assert(loaded_lnum, "no loaded row resolving to the new session buffer")

  vim.api.nvim_win_set_cursor(0, { loaded_lnum, 0 })

  -- Make the row stale WITHOUT re-rendering: the buffer is gone, the map isn't.
  vim.cmd("bwipeout! " .. session_buf)

  local msgs = {}
  local orig = vim.notify
  vim.notify = function(m) msgs[#msgs + 1] = tostring(m) end
  local ok = pcall(function()
    require("straps.ui")._agents_key(buf, "cr")
  end)
  vim.notify = orig

  assert(ok, "cr on a stale loaded row raised an error")
  local saw_gone = false
  for _, m in ipairs(msgs) do
    if m:find("gone", 1, true) then saw_gone = true end
  end
  assert(saw_gone, "cr on a stale loaded row did not notify about the gone buffer")

  -- The re-render rebuilt the map: no row resolves to the wiped bufnr.
  for l = 1, vim.api.nvim_buf_line_count(buf) do
    local e = ui._agents_line(buf, l)
    assert(not (e and e.bufnr == session_buf),
      "rebuilt map still resolves a row to the wiped bufnr")
  end
end)

it("x on the running row stops it", function()
  local buf = ui.open_agents("")
  local run_lnum
  for lnum = 1, vim.api.nvim_buf_line_count(buf) do
    local e = ui._agents_line(buf, lnum)
    if e and e.kind == "running" and e.bufnr == running_buf then
      run_lnum = lnum
      break
    end
  end
  assert(run_lnum, "no running row to test x")
  assert(loop.running(running_buf), "precondition: run should still be active")
  vim.api.nvim_win_set_cursor(0, { run_lnum, 0 })
  ui._agents_key(buf, "x")
  assert(vim.wait(2000, function() return not loop.running(running_buf) end, 10),
    "x did not stop the running session")
end)

it("i on a LOADED row prompts and calls session_notify with a start requested", function()
  local buf = ui.open_agents("")
  -- Locate the loaded row for loaded_buf
  local lnum
  for l = 1, vim.api.nvim_buf_line_count(buf) do
    local e = ui._agents_line(buf, l)
    if e and e.kind == "loaded" and e.bufnr == loaded_buf then lnum = l break end
  end
  assert(lnum, "no loaded row for loaded_buf to test i")
  vim.api.nvim_win_set_cursor(0, { lnum, 0 })
  -- Stub vim.ui.input and fn.session_notify
  local orig_input = vim.ui.input
  vim.ui.input = function(opts, cb) cb("hello world") end
  define("fn.session_notify", "fn", "test: capture notify", [[return function(bufnr, text, opts)
    _G._notify_calls = (_G._notify_calls or 0) + 1
    _G._notify_last = { bufnr = bufnr, text = text, opts = opts }
  end]])
  -- Ensure not running before
  assert(not require("straps.loop").running(loaded_buf), "precondition: loaded_buf not running")
  ui._agents_key(buf, "i")
  -- Restore input
  vim.ui.input = orig_input
  -- Assert called and still not running
  assert((_G._notify_calls or 0) >= 1, "fn.session_notify not called")
  assert(_G._notify_last and _G._notify_last.bufnr == loaded_buf and _G._notify_last.text == "hello world",
    "fn.session_notify wrong args or target")
  assert(vim.deep_equal(_G._notify_last.opts, { source = "user", wake = true }), "i must ask for a start as the user")
end)

it("x on an idle session stops its running child and pauses both", function()
  define_parked_provider()
  local parent, child = state.new_session(), state.new_session()
  vim.b[child].straps_parent = parent
  state.append_text(child, "work")
  loop.start(child)
  local buf = ui.open_agents("")
  local lnum
  for l = 1, vim.api.nvim_buf_line_count(buf) do
    local e = ui._agents_line(buf, l)
    if e and e.bufnr == parent then lnum = l break end
  end
  assert(lnum, "no row for the idle parent")
  vim.api.nvim_win_set_cursor(0, { lnum, 0 })
  local confirm = vim.fn.confirm
  vim.fn.confirm = function() return 1 end
  local ok, err = pcall(ui._agents_key, buf, "x")
  vim.fn.confirm = confirm
  assert(ok, err)
  assert(vim.wait(5000, function() return not loop.running(child) end, 10), "x must stop the running child")
  assert(vim.b[parent].straps_watch_paused == true and vim.b[child].straps_watch_paused == true, "x must pause both sessions")
end)

it("x on a non-running row notifies without error", function()
  local buf = ui.open_agents("")
  -- Capture notifications.
  local notified = 0
  local orig_notify = vim.notify
  vim.notify = function() notified = notified + 1 end
  local ok = pcall(function()
    -- Cursor on a saved row (not a running entry) — a non-running position.
    local ls = lines_of(buf)
    vim.api.nvim_win_set_cursor(0, { #ls, 0 })
    ui._agents_key(buf, "x")
  end)
  vim.notify = orig_notify
  assert(ok, "x on a non-running row raised an error")
  assert(notified >= 1, "x on a non-running row did not notify")
end)

it("refresh debounces back-to-back calls into one render", function()
  local buf = ui.open_agents("")
  _G.straps_agents_render_count = 0
  -- Wrap fn.agents_render with a counter that still calls the real renderer.
  define("fn.agents_render", "fn",
    "test: counting wrapper around the agents renderer", [==[
return function(bufnr)
  _G.straps_agents_render_count = (_G.straps_agents_render_count or 0) + 1
  return require("straps.ui")._agents_render(bufnr)
end
]==])
  local before = _G.straps_agents_render_count
  ui.agents_refresh()
  ui.agents_refresh()
  -- Debounce window is ~100ms; wait past it.
  vim.wait(400, function() return _G.straps_agents_render_count > before end, 10)
  assert(_G.straps_agents_render_count == before + 1,
    "two refreshes should coalesce to one render, got "
    .. (_G.straps_agents_render_count - before))
end)

it("refresh is a no-op while the agents buffer is hidden and re-renders on re-show", function()
  local buf = ui.open_agents("")
  -- The counting wrapper from the previous case is still installed.
  vim.cmd("enew") -- hides the agents buffer: 0 windows, still loaded (bufhidden=hide)
  vim.wait(200) -- let any timer armed by open_agents fire
  assert(#vim.fn.win_findbuf(buf) == 0, "precondition: agents buffer should be hidden")
  local before = _G.straps_agents_render_count
  ui.agents_refresh()
  ui.agents_refresh()
  vim.wait(400, function() return false end, 10) -- wait past the full debounce window
  assert(_G.straps_agents_render_count == before,
    "hidden agents buffer must not render")
  vim.cmd("buffer " .. buf)
  vim.wait(400, function() return _G.straps_agents_render_count > before end, 10)
  assert(_G.straps_agents_render_count == before + 1,
    "re-shown agents buffer should render once, got "
    .. (_G.straps_agents_render_count - before))
end)

it("a window opened without entering the agents buffer re-renders it (BufWinEnter)", function()
  local buf = ui.open_agents("")
  -- The counting wrapper from the previous case is still installed.
  vim.cmd("enew")
  vim.wait(200)
  assert(#vim.fn.win_findbuf(buf) == 0, "precondition: agents buffer should be hidden")
  local before = _G.straps_agents_render_count
  local win = vim.api.nvim_open_win(buf, false, { split = "below" })
  assert(vim.api.nvim_get_current_buf() ~= buf, "precondition: the agents buffer must not be entered")
  vim.wait(400, function() return _G.straps_agents_render_count > before end, 10)
  assert(_G.straps_agents_render_count == before + 1,
    "BufWinEnter alone should render once, got "
    .. (_G.straps_agents_render_count - before))
  vim.api.nvim_set_current_win(win)
end)

it("loop progress seam refreshes the open agents buffer", function()
  local buf = ui.open_agents("")
  -- The counting wrapper from the previous case is still installed.
  local before = _G.straps_agents_render_count
  -- A scripted 1-turn session: emits text then ends, generating progress events.
  define("fn.provider", "fn", "test: one-turn text", [==[
return function(req, ctx)
  ctx.await(function(resolve) vim.defer_fn(resolve, 5) end)
  return { stop_reason = "end_turn", content = { { type = "text", text = "hi" } } }
end
]==])
  local b = state.new_session()
  state.append_text(b, "say hi")
  loop.start(b)
  assert(vim.wait(3000, function() return not loop.running(b) end, 10),
    "one-turn session did not finish")
  -- Let the trailing debounce fire.
  vim.wait(400, function() return _G.straps_agents_render_count > before end, 10)
  assert(_G.straps_agents_render_count > before,
    "progress events did not trigger an agents-buffer render")
end)

it("rows are capped to one legible line (to window width)", function()
  -- A saved transcript whose first user block is ~2000 chars.
  local b = state.new_session()
  local long_prompt = string.rep("legibility ", 200)
  state.append(b, "user", nil, long_prompt)
  local long_path = vim.api.nvim_buf_get_name(b)
  vim.cmd("bwipeout! " .. b)

  local buf = ui.open_agents("")
  local abs = vim.fn.fnamemodify(long_path, ":p")
  local row_line
  for lnum = 1, vim.api.nvim_buf_line_count(buf) do
    local e = ui._agents_line(buf, lnum)
    if e and e.kind == "saved" and vim.fn.fnamemodify(e.path, ":p") == abs then
      row_line = lines_of(buf)[lnum]
      break
    end
  end
  assert(row_line, "no saved row found for the long-prompt transcript")
  local win = vim.api.nvim_get_current_win()
  local info = vim.fn.getwininfo(win)[1]
  local maxw = math.max(1, vim.api.nvim_win_get_width(win) - (info and info.textoff or 0))
  assert(vim.fn.strdisplaywidth(row_line) <= maxw,
    "capped row exceeds window width (" .. vim.fn.strdisplaywidth(row_line) .. " > " .. maxw .. ")")
  assert(row_line:find("…", 1, true), "capped row missing the truncation ellipsis")
  assert(row_line:match("just now$") or row_line:match("ago$"),
    "capped row does not end with the age tail: " .. row_line)
end)

it("loaded row no longer shows age on the main row; details pane carries metadata", function()
  local buf = ui.open_agents("")
  local ls = lines_of(buf)
  local row
  local lnum
  for i = 1, #ls do
    local e = ui._agents_line(buf, i)
    if e and e.kind == "loaded" and e.bufnr == loaded_buf then
      row = ls[i]
      lnum = i
      break
    end
  end
  assert(row, "no loaded row for loaded_buf")
  assert(not (row:find("just now", 1, true) or row:find("ago", 1, true)),
    "loaded row should not show an age suffix: " .. row)
  -- Open details; metadata lines exist there.
  vim.api.nvim_win_set_cursor(0, { lnum, 0 })
  ui._agents_key(buf, "p")
  -- Find the details buffer
  local dbuf
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    local b = vim.api.nvim_win_get_buf(w)
    if vim.api.nvim_buf_get_name(b):match("^straps://agents%-detail/") then dbuf = b break end
  end
  assert(dbuf, "details buffer not opened for loaded row")
  local dls = vim.api.nvim_buf_get_lines(dbuf, 0, -1, false)
  local has_model, has_context = false, false
  for _, l in ipairs(dls) do
    if l:find("Model:", 1, true) then has_model = true end
    if l:find("Context:", 1, true) then has_context = true end
  end
  assert(has_model and has_context, "details pane missing metadata (Model/Context)")
end)

it("loaded row shows context fill when usage is present", function()
  local straps = require("straps")
  local old_ctx = straps.config.context_window
  straps.config.context_window = 200000 -- make context% computable from usage
  local old_provider, old_model = vim.b[loaded_buf].straps_provider, vim.b[loaded_buf].straps_model
  vim.b[loaded_buf].straps_provider, vim.b[loaded_buf].straps_model = "anthropic", "test-context-model"
  assert.are.equal(200000, ui.session_info(loaded_buf).context)
  vim.b[loaded_buf].straps_usage = { input_billed = 50000, cache_read = 0 }
  -- Render windowless so width fallback (76) guarantees metadata placement
  local existing
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b) == "straps://agents" then existing = b break end
  end
  if existing then vim.cmd("bwipeout! " .. existing) end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, "straps://agents")
  require("straps.agents").render(buf)
  local ls = lines_of(buf)
  local row
  for lnum = 1, #ls do
    local e = require("straps.agents").line(buf, lnum)
    if e and e.kind == "loaded" and e.bufnr == loaded_buf then
      row = ls[lnum]
      break
    end
  end
  assert(row, "no loaded row for loaded_buf")
  assert(row:find("ctx 25%", 1, true), "loaded row missing ctx fill: " .. row)
  -- Counterfactual dimension: clear the usage and the field disappears.
  vim.b[loaded_buf].straps_usage = nil
  require("straps.agents").render(buf)
  ls = lines_of(buf)
  for lnum = 1, #ls do
    local e = require("straps.agents").line(buf, lnum)
    if e and e.kind == "loaded" and e.bufnr == loaded_buf then
      row = ls[lnum]
      break
    end
  end
  assert(not row:find("ctx ", 1, true), "ctx field should vanish without usage: " .. row)
  straps.config.context_window = old_ctx
  vim.b[loaded_buf].straps_provider, vim.b[loaded_buf].straps_model = old_provider, old_model
end)

it("agents_winbar = false puts the legend on the first line, no winbar", function()
  straps.config.agents_winbar = false
  local prev = agents_buf()
  if prev then vim.cmd("bwipeout! " .. prev) end
  local ok, err = pcall(function()
    local buf = ui.open_agents("")
    local ls = lines_of(buf)
    assert(ls[1]:find("<CR> open", 1, true), "legend not on the first line: " .. ls[1])
    assert(vim.wo[vim.api.nvim_get_current_win()].winbar == "",
      "winbar should be cleared when agents_winbar = false")
    assert(ui.winbar() == "", "dispatcher should return '' when agents_winbar = false")
  end)
  straps.config.agents_winbar = true
  local buf = agents_buf()
  if buf then registry.try_call("fn.agents_render", buf) end
  assert(ok, tostring(err))
end)

it("ui.winbar dispatches per buffer: session, agents, other", function()
  -- Session buffer in the current window -> session winbar body.
  local sess = state.new_session()
  ui.show_session(sess, "")
  local wb = ui.winbar()
  -- Pin session-specific content, not just the %#StrapsWinbar# prefix: the
  -- model label and the run-status segment both come from session_winbar.
  assert(wb:find(" ", 1, true) and wb:find("idle", 1, true),
    "session dispatch wrong: " .. wb)
  assert(vim.wo[0].winbar:find("straps.ui'.winbar", 1, true),
    "session window should install the dispatcher")
  -- session_winbar = false: dispatcher goes quiet even with the bar installed
  -- (a swapped-in session must not resurrect an opted-out winbar).
  -- pcall so the config flip is restored even when the assertion throws.
  straps.config.session_winbar = false
  local ok, off = pcall(ui.winbar)
  straps.config.session_winbar = true
  assert(ok, "dispatcher threw under session_winbar = false: " .. tostring(off))
  assert(off == "", "session_winbar = false should silence the dispatcher: " .. off)
  vim.cmd("close")
  -- Non-straps buffer -> "".
  local plain = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(plain)
  assert(ui.winbar() == "", "dispatcher should be empty on a plain buffer")
end)

it("show_session clears an inherited dispatcher when session_winbar = false", function()
  -- The agents window carries the dispatcher; <CR> swaps a session in via the
  -- "none" path. With session_winbar = false the swap must CLEAR the option —
  -- a non-empty winbar holds a blank bar row open even when it evaluates "".
  local sess = state.new_session()
  vim.cmd("only")
  local buf = ui.open_agents("")
  local win = vim.api.nvim_get_current_win()
  assert(vim.wo[win].winbar ~= "", "precondition: agents window has the dispatcher")
  straps.config.session_winbar = false
  local ok, err = pcall(function()
    ui.show_session(sess, "none")
    assert(vim.api.nvim_win_get_buf(win) == sess, "session not swapped into the window")
    assert(vim.wo[win].winbar == "",
      "opt-out swap left the dispatcher installed: " .. vim.wo[win].winbar)
  end)
  straps.config.session_winbar = true
  assert(ok, tostring(err))
  -- Counterfactual dimension: with the opt-out lifted the same swap installs.
  ui.open_agents("")
  ui.show_session(sess, "none")
  assert(vim.wo.winbar ~= "", "default swap should install the dispatcher")
end)

it("a throwing fn.agents_winbar degrades to an empty winbar", function()
  define("fn.agents_winbar", "fn", "test: always throws",
    "return function() error('boom') end")
  local ok, err = pcall(function()
    ui.open_agents("")
    local ok_call, wb = pcall(ui.winbar)
    assert(ok_call, "ui.winbar propagated the fn error: " .. tostring(wb))
    assert(wb == "", "throwing fn.agents_winbar should yield '': " .. tostring(wb))
  end)
  -- Restore the default so later cases see the real legend.
  define("fn.agents_winbar", "fn", "agents winbar",
    [[return function() return require("straps.ui")._agents_winbar() end]])
  assert(ok, tostring(err))
end)

it("agents window gets list options and cursor on a row", function()
  local buf = ui.open_agents("")
  local w = vim.api.nvim_get_current_win()
  assert(vim.wo[w].wrap == false, "window wrap should be false")
  assert(vim.wo[w].cursorline == true, "window cursorline should be true")
  local cursor_lnum = vim.api.nvim_win_get_cursor(w)[1]
  assert(ui._agents_line(buf, cursor_lnum) ~= nil,
    "cursor did not land on a row resolving through the line map")
end)

local function details_text(target)
  local buf = ui.open_agents("")
  local lnum
  for i = 1, #lines_of(buf) do
    local e = ui._agents_line(buf, i)
    if e and e.kind == "loaded" and e.bufnr == target then lnum = i break end
  end
  assert(lnum, "no loaded row for the session")
  vim.api.nvim_win_set_cursor(0, { lnum, 0 })
  ui._agents_key(buf, "p")
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    local b = vim.api.nvim_win_get_buf(w)
    if vim.api.nvim_buf_get_name(b):match("^straps://agents%-detail/") then
      return table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
    end
  end
  error("details buffer not opened")
end

it("details preview skips declaration lines and a trailing declaration-only block", function()
  state.append(loaded_buf, "assistant", nil, "Zq-preview\n[[straps-evidence]] {\"claim\":\"Zq-preview\",\"quote\":\"q\"}")
  state.append(loaded_buf, "assistant", nil, "[[straps-evidence]] {\"claim\":\"x\",\"quote\":\"y\"}")
  local text = details_text(loaded_buf)
  assert(text:find("Zq-preview", 1, true), text)
  assert(not text:find("straps-evidence", 1, true), text)
end)

it("details preview keeps an assistant block whose marker line holds its prose", function()
  state.append(loaded_buf, "assistant", nil, "[[straps-evidence]] {\"claim\":\"x\",\"quote\":\"y\"}")
  local lines = vim.api.nvim_buf_get_lines(loaded_buf, 0, -1, false)
  for i = #lines, 1, -1 do
    if lines[i] == "%%[straps:assistant]%%" then
      vim.api.nvim_buf_set_lines(loaded_buf, i - 1, i, false, { "%%[straps:assistant]%% Zq-inline-prose" })
      break
    end
  end
  local text = details_text(loaded_buf)
  assert(text:find("Zq-inline-prose", 1, true), text)
end)

for _, case in ipairs({ { 11, false }, { 12, false }, { 13, true } }) do
  it(("details preview counts %d prose lines after removing declarations"):format(case[1]), function()
    local body = {}
    for i = 1, case[1] do body[#body + 1] = "Zq-line-" .. i end
    body[#body + 1] = "[[straps-evidence]] {\"claim\":\"a\",\"quote\":\"b\"}"
    body[#body + 1] = "[[straps-evidence]] {\"claim\":\"c\",\"quote\":\"d\"}"
    state.append(loaded_buf, "assistant", nil, table.concat(body, "\n"))
    local text = details_text(loaded_buf)
    assert(text:find("Zq-line-" .. math.min(case[1], 12), 1, true), text)
    if case[2] then assert(not text:find("Zq-line-13", 1, true), text) end
    assert((text:find("\n…", 1, true) ~= nil) == case[2], text)
  end)
end
