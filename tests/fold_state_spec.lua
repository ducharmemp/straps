-- tests/fold_state_spec.lua — session-window fold state across FileType refires and rollover.
-- Run from the repo root: busted tests/fold_state_spec.lua

local script = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(script, ":p"), ":h:h")
vim.opt.runtimepath:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local straps = require("straps").setup({})
straps.config.session_dir = vim.fn.tempname()
local state = require("straps.state")
local ui = require("straps.ui")
local store = require("straps.rollover_store")
vim.cmd("source " .. vim.fn.fnameescape(root .. "/plugin/straps.lua"))
vim.cmd("filetype plugin on")
local api = vim.api

local function reset_layout()
  vim.cmd("silent! tabonly!")
  vim.cmd("silent! only!")
  vim.cmd("enew!")
end

local function session(blocks)
  reset_layout()
  local b = state.new_session()
  ui.show_session(b, "none")
  for _, block in ipairs(blocks or {}) do state.append(b, block[1], block[2], block[3]) end
  assert(vim.b[b].undo_ftplugin:find("save_folds", 1, true), "undo hook missing")
  return b, api.nvim_get_current_win()
end

local function marker(b, needle, nth)
  local seen = 0
  for l, line in ipairs(api.nvim_buf_get_lines(b, 0, -1, false)) do
    if line:find(needle, 1, true) then
      seen = seen + 1
      if seen == (nth or 1) then return l end
    end
  end
  error("no line " .. needle)
end

local function closed(win, l)
  return api.nvim_win_call(win, function() return vim.fn.foldclosed(l) end)
end

local function fold(win, l, cmd)
  api.nvim_win_call(win, function() vim.cmd(l .. cmd) end)
end

local function foldlevel(win) return vim.wo[win].foldlevel end

local TOOLS = {
  { "tool_use", { name = "a", id = "u1" }, "{}" },
  { "tool_result", { id = "u1" }, "r1\nr2" },
  { "tool_use", { name = "b", id = "u2" }, "{}" },
  { "tool_result", { id = "u2" }, "s1\ns2" },
  { "user", nil, "" },
}

it("an opened tool fold survives a FileType refire", function()
  local b, win = session(TOOLS)
  local first = marker(b, "[straps:tool_use]")
  fold(win, first, "foldopen")
  vim.bo[b].filetype = "straps"
  assert.are.equal(-1, closed(win, first + 1))
  assert.are.equal(1, closed(win, 2))
end)

it("the second of two adjacent tool folds survives a refire", function()
  local b, win = session(TOOLS)
  local second = marker(b, "[straps:tool_use]", 2)
  fold(win, second, "foldopen")
  vim.bo[b].filetype = "straps"
  assert.are.equal(-1, closed(win, second + 1))
  assert.are.equal(marker(b, "[straps:tool_use]"), closed(win, marker(b, "[straps:tool_use]") + 1))
end)

it("an opened orphaned tool_result fold survives a refire", function()
  local b, win = session({
    { "assistant", nil, "a" },
    { "tool_result", { id = "lost" }, "r1\nr2" },
    { "assistant", nil, "b" },
    { "user", nil, "" },
  })
  local orphan = marker(b, "[straps:tool_result]")
  assert.are.equal(orphan, closed(win, orphan + 1))
  fold(win, orphan, "foldopen")
  vim.bo[b].filetype = "straps"
  assert.are.equal(-1, closed(win, orphan + 1))
end)

it("keeps typing on the edited line when tool output arrives during Insert", function()
  local b = session({ { "user", nil, "draw" } })
  state.open_draft(b)
  local line = state.transcript_end(b)
  api.nvim_win_set_cursor(0, { line, 0 })
  vim.keymap.set("i", "<F5>", function()
    state.append(b, "tool_use", { name = "show_diagram", id = "1" }, "{}")
    state.append(b, "tool_result", { id = "1" }, "opened a flow diagram")
    state.append(b, "assistant", nil, "")
  end, { buffer = b })
  api.nvim_feedkeys(vim.keycode("A before<F5> after<Esc>"), "mxt", false)
  vim.wait(20)
  assert.are.equal("draw before after", vim.fn.getline(line))
  assert.are.equal("%%[straps:assistant]%%", vim.fn.getline(state.transcript_end(b)))
  assert.are.equal(-1, vim.fn.foldclosed(state.transcript_end(b)))
end)

it("foldlevel 99 with a user-closed fold survives a refire", function()
  local b, win = session(TOOLS)
  vim.wo[win][0].foldlevel = 99
  local first, second = marker(b, "[straps:tool_use]"), marker(b, "[straps:tool_use]", 2)
  fold(win, first, "foldclose")
  vim.bo[b].filetype = "straps"
  assert.are.equal(99, foldlevel(win))
  assert.are.equal(first, closed(win, first + 1))
  assert.are.equal(-1, closed(win, second + 1))
end)

it("a user-set foldlevel 1 survives a refire", function()
  local b, win = session(TOOLS)
  vim.wo[win][0].foldlevel = 1
  vim.bo[b].filetype = "straps"
  assert.are.equal(1, foldlevel(win))
  assert.are.equal(-1, closed(win, marker(b, "[straps:tool_use]") + 1))
end)

it("an opened fold survives open_session_file on the loaded buffer", function()
  local b, win = session(TOOLS)
  local first = marker(b, "[straps:tool_use]")
  fold(win, first, "foldopen")
  assert.are.equal(b, state.open_session_file(api.nvim_buf_get_name(b)))
  assert.are.equal(-1, closed(win, first + 1))
end)

it("two windows on one buffer keep their own fold state through refires from each", function()
  local b, low = session(TOOLS)
  local first, second = marker(b, "[straps:tool_use]"), marker(b, "[straps:tool_use]", 2)
  fold(low, first, "foldopen")
  vim.cmd("vsplit")
  local high = api.nvim_get_current_win()
  vim.wo[high][0].foldlevel = 99
  fold(high, second, "foldclose")
  local function check()
    assert.are.equal(0, foldlevel(low))
    assert.are.equal(-1, closed(low, first + 1))
    assert.are.equal(second, closed(low, second + 1))
    assert.are.equal(99, foldlevel(high))
    assert.are.equal(second, closed(high, second + 1))
    assert.are.equal(-1, closed(high, first + 1))
  end
  vim.bo[b].filetype = "straps"
  check()
  api.nvim_set_current_win(low)
  vim.bo[b].filetype = "straps"
  check()
  assert.is_nil(next(ui._fold_snapshots))
end)

it("a refire for a buffer shown only in another tab leaves the user window and no snapshot", function()
  local b, win = session(TOOLS)
  local first = marker(b, "[straps:tool_use]")
  fold(win, first, "foldopen")
  vim.cmd("tabnew")
  vim.bo[b].filetype = "straps"
  assert.are.equal(-1, closed(win, first + 1))
  assert.is_nil(next(ui._fold_snapshots))
end)

it("switching filetype away and back applies the default, not a stale snapshot", function()
  local b, win = session(TOOLS)
  local first = marker(b, "[straps:tool_use]")
  vim.wo[win][0].foldlevel = 1
  fold(win, first, "foldclose")
  vim.bo[b].filetype = "text"
  vim.bo[b].filetype = "straps"
  assert.are.equal(0, foldlevel(win))
  assert.are.equal(1, closed(win, 2))
  assert.are.equal(marker(b, "[straps:tool_use]", 2), closed(win, marker(b, "[straps:tool_use]", 2) + 1))
end)

it("a snapshot for another buffer is discarded and the window gets the default foldlevel", function()
  local b, win = session(TOOLS)
  local other = api.nvim_create_buf(false, true)
  ui._fold_snapshots[win] = { buf = other, tick = api.nvim_buf_get_changedtick(other), foldlevel = 5, closed = {} }
  vim.wo[win][0].foldexpr = "0"
  ui.apply_fold_opts(b, win)
  assert.are.equal(0, foldlevel(win))
  assert.is_nil(ui._fold_snapshots[win])
end)

it("a failing save_folds keeps its error out of message history and folds still configure", function()
  local b, win = session(TOOLS)
  local real = ui.save_folds
  ui.save_folds = function() error("boom") end
  vim.cmd("messages clear")
  local ok, err = pcall(function() vim.bo[b].filetype = "straps" end)
  ui.save_folds = real
  assert(ok, tostring(err))
  assert.is_nil(vim.api.nvim_exec2("messages", { output = true }).output:find("E5108", 1, true))
  assert.are.equal("expr", vim.wo[win].foldmethod)
  assert.are.equal("v:lua.require'straps.ui'.foldexpr(v:lnum)", vim.wo[win].foldexpr)
end)

local function rollover(setup, other_tab)
  local b, win = session()
  setup(win)
  if other_tab then
    vim.cmd("tabnew")
    local tab_win = api.nvim_get_current_win()
    api.nvim_win_set_buf(tab_win, b)
    api.nvim_win_set_buf(win, api.nvim_create_buf(false, true))
    win = tab_win
    setup(win)
    vim.cmd("tabprevious")
    assert.are_not.equal(b, api.nvim_get_current_buf())
  end
  local snap = assert(store.capture(b))
  assert(store.commit(b, snap, { "%%[straps:system]%%", "new" }, function() return true end))
  return closed(win, 1)
end

it("rollover keeps an opened system fold at foldlevel 0", function()
  assert.are.equal(-1, rollover(function(win)
    vim.wo[win][0].foldlevel = 0
    fold(win, 1, "foldopen")
  end))
end)

it("rollover keeps a closed system fold at foldlevel 99", function()
  assert.are.equal(1, rollover(function(win)
    vim.wo[win][0].foldlevel = 99
    fold(win, 1, "foldclose")
  end))
end)

it("rollover keeps system fold state in a window in another tab", function()
  assert.are.equal(-1, rollover(function(win)
    vim.wo[win][0].foldlevel = 0
    fold(win, 1, "foldopen")
  end, true))
  assert.are.equal(1, rollover(function(win)
    vim.wo[win][0].foldlevel = 99
    fold(win, 1, "foldclose")
  end, true))
end)
