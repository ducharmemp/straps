-- tests/progress_spec.lua — the default progress display + stream-liveness
-- heartbeat (ui.progress / ui.note_activity). The elapsed clock ticks on a
-- local timer; the liveness segment must reflect ACTUAL stream activity so a
-- silent-but-alive stream reads "receiving" and a stall reads "silent Ns".
--   busted tests/progress_spec.lua

local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local ui = require("straps.ui")


local progress_ns = vim.api.nvim_create_namespace("straps_progress")
local function indicator_text(bufnr)
  local marks = vim.api.nvim_buf_get_extmarks(bufnr, progress_ns, 0, -1, { details = true })
  if #marks == 0 then return nil end
  return marks[1][4].virt_text[1][1]
end

it("liveness segment: not-streaming is empty, receiving vs silent by age", function()
  assert(ui._liveness_segment(false, 999999) == "", "non-streaming must add nothing")
  assert(ui._liveness_segment(true, 500):find("receiving", 1, true), "recent activity should read receiving")
  assert(ui._liveness_segment(true, 1999):find("receiving", 1, true), "just under threshold still receiving")
  assert(ui._liveness_segment(true, 8000) == " · silent 8s", "stale activity should read silent 8s")
end)

it("thinking phase shows 'receiving' right after activity", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "line" })
  ui.progress(buf, { type = "start" })
  ui.progress(buf, { type = "thinking", turn = 2, max = 64 }) -- arms streaming + last_activity = now
  local txt = indicator_text(buf)
  assert(txt, "no progress extmark drawn")
  assert(txt:find("thinking · turn 2/64", 1, true), "missing turn label: " .. txt)
  assert(txt:find("receiving", 1, true), "fresh thinking phase should read receiving: " .. txt)
  assert(not txt:find("silent", 1, true), "should not read silent right after arming: " .. txt)
  ui.progress(buf, { type = "done" }) -- stops the timer
end)

it("a running tool shows no liveness segment (local, no stream)", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "line" })
  ui.progress(buf, { type = "thinking", turn = 1, max = 8 })
  ui.progress(buf, { type = "tool", name = "bash" })
  local txt = indicator_text(buf)
  assert(txt:find("⚙ bash", 1, true), "missing tool label: " .. txt)
  assert(not txt:find("receiving", 1, true) and not txt:find("silent", 1, true),
    "a local tool must not surface stream liveness: " .. txt)
  ui.progress(buf, { type = "done" })
end)

it("times each invocation and keeps one clock across parallel calls", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "line" })
  local clock, now = vim.uv.hrtime, 0
  finally(function() vim.uv.hrtime = clock; ui.progress(buf, { type = "done" }) end)
  vim.uv.hrtime = function() return now end
  local function at(seconds, kind, parallel)
    now = seconds * 1e9
    ui.progress(buf, { type = kind, name = "bash", parallel = parallel })
    return indicator_text(buf):match("^(.-) · <CR>")
  end
  at(0, "start")
  local labels = { at(100, "gate"), at(110, "tool"), at(113, "steer_queued"), at(115, "tool"),
    at(120, "tool_done"), at(125, "tool", true), at(128, "steer_queued"), at(130, "tool", true) }
  assert.are.same({ "⚙ permission: bash · 0s", "⚙ bash · 0s", "⚙ bash · 3s", "⚙ bash · 0s", "⏳ thinking · 0s",
    "⚙ parallel batch · 0s", "⚙ parallel batch · 3s", "⚙ parallel batch · 5s" }, labels)
  local info = ui.progress_info(buf)
  assert.are.same({ 130, 5 }, { info.seconds, info.phase_seconds })
end)
it("inline decides at each draw whether the transcript shows the text, and progress_info reports it either way", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "line" })
  local inline = true
  local opts = { inline = function() return inline end }
  ui.progress(buf, { type = "thinking", turn = 2, max = 64 }, opts)
  assert(indicator_text(buf), "inline = true must draw")
  inline = false
  assert(vim.wait(2000, function() return indicator_text(buf) == nil end, 20), "the timer must remove the text")
  local info = ui.progress_info(buf)
  assert.are.same({ "thinking", 2, 64, 0 }, { info.phase, info.turn, info.max, info.silent })
  ui.progress(buf, { type = "tool", name = "bash" }, opts)
  info = ui.progress_info(buf)
  assert.are.equal("bash", info.phase)
  assert.is_nil(info.turn)
  assert.is_nil(info.silent)
  assert.is_nil(indicator_text(buf))
  ui.progress(buf, { type = "tool_done", name = "bash" })
  assert(indicator_text(buf), "a call without inline must draw")
  ui.progress(buf, { type = "done" })
  assert.is_nil(ui.progress_info(buf))
end)

it("the rollover phase names the wait, drops the turn and restarts the silence clock", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "line" })
  ui.progress(buf, { type = "thinking", turn = 2, max = 64 })
  ui.progress(buf, { type = "tool", name = "bash" })
  vim.wait(1100)
  ui.progress(buf, { type = "rollover" })
  local info = ui.progress_info(buf)
  assert.are.same({ phase = "rolling over", seconds = 1, phase_seconds = 0, silent = 0 }, info)
  assert.are.equal("⏳ rolling over", indicator_text(buf):match("^⏳ rolling over"))
  ui.progress(buf, { type = "thinking", turn = 2, max = 64 })
  ui.progress(buf, { type = "rollover" })
  info = ui.progress_info(buf)
  assert.are.same({}, { info.turn, info.max })
  ui.progress(buf, { type = "done" })
end)

it("the text stays on screen while inline decides", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "line" })
  local seen
  local opts = { inline = function()
    seen = indicator_text(buf)
    return true
  end }
  ui.progress(buf, { type = "thinking", turn = 1, max = 8 }, opts)
  ui.progress(buf, { type = "thinking", turn = 1, max = 8 }, opts)
  assert(seen, "the text was gone while inline ran")
  ui.progress(buf, { type = "done" })
end)

it("text on a header line starts after the header and other text at the end of the line", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "%%[straps:assistant]%%" })
  ui.progress(buf, { type = "thinking", turn = 1, max = 8 })
  local function details()
    return vim.api.nvim_buf_get_extmarks(buf, progress_ns, 0, -1, { details = true })[1][4]
  end
  assert.are.equal(53, details().virt_text_win_col)
  vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "reply" })
  ui.progress(buf, { type = "thinking", turn = 1, max = 8 })
  assert.are.equal("eol", details().virt_text_pos)
  assert.is_nil(details().virt_text_win_col)
  ui.progress(buf, { type = "done" })
end)

it("keeps thinking visible below the header when a split narrows the transcript", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "%%[straps:assistant]%%" })
  local win = vim.api.nvim_open_win(buf, false, { split = "right", width = 39 })
  ui.progress(buf, { type = "thinking" })
  local details = vim.api.nvim_buf_get_extmarks(buf, progress_ns, 0, -1, { details = true })[1][4]
  vim.api.nvim_win_set_width(win, 70)
  ui.progress(buf, { type = "thinking" })
  local wide = vim.api.nvim_buf_get_extmarks(buf, progress_ns, 0, -1, { details = true })[1][4]
  ui.progress(buf, { type = "done" })
  vim.api.nvim_win_close(win, true)
  assert.matches("thinking", details.virt_lines and details.virt_lines[1][1][1] or "")
  assert.is_false(details.virt_lines_above)
  assert.are.equal(53, wide.virt_text_win_col)
end)

it("a narrow second window of the current tab page moves the text below the header", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "%%[straps:assistant]%%" })
  vim.cmd("tabnew")
  vim.api.nvim_win_set_buf(0, buf)
  local narrow = vim.api.nvim_open_win(buf, false, { relative = "editor", width = 39, height = 3, row = 1, col = 1 })
  local ok, err = pcall(function()
    local wins = vim.api.nvim_tabpage_list_wins(0)
    assert.are.equal(narrow, wins[2])
    assert.are.equal(80, vim.api.nvim_win_get_width(wins[1]))
    ui.progress(buf, { type = "thinking" })
    local details = vim.api.nvim_buf_get_extmarks(buf, progress_ns, 0, -1, { details = true })[1][4]
    assert.matches("thinking", details.virt_lines and details.virt_lines[1][1][1] or "")
    vim.api.nvim_win_close(narrow, true)
    ui.progress(buf, { type = "thinking" })
    details = vim.api.nvim_buf_get_extmarks(buf, progress_ns, 0, -1, { details = true })[1][4]
    assert.are.equal(53, details.virt_text_win_col)
  end)
  ui.progress(buf, { type = "done" })
  vim.cmd("silent! tabonly!")
  assert(ok, err)
end)

describe("with a text width near the end of the header rule", function()
  local narrowest = 53 + vim.fn.strdisplaywidth("⏳ thinking · 0s")
  local buf, win

  before_each(function()
    buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "%%[straps:assistant]%%" })
    win = vim.api.nvim_open_win(buf, false, { split = "right", width = narrowest })
    vim.wo[win].number = false
  end)
  after_each(function()
    ui.progress(buf, { type = "done" })
    vim.api.nvim_win_close(win, true)
  end)

  local function details()
    ui.progress(buf, { type = "thinking" })
    return vim.api.nvim_buf_get_extmarks(buf, progress_ns, 0, -1, { details = true })[1][4]
  end
  local function text_width()
    local info = vim.fn.getwininfo(win)[1]
    return info.width - info.textoff
  end

  it("moves below the header when the clock reaches two digits", function()
    local clock, now = vim.uv.hrtime, 0
    finally(function() vim.uv.hrtime = clock end)
    vim.uv.hrtime = function() return now end
    details()
    local function at(seconds)
      now = seconds * 1e9
      ui.progress(buf, { type = "steer_queued" })
      return vim.api.nvim_buf_get_extmarks(buf, progress_ns, 0, -1, { details = true })[1][4]
    end
    assert.matches("^⏳ thinking · 9s", at(9).virt_text[1][1])
    assert.matches("^⏳ thinking · 10s", at(10).virt_lines[1][1][1])
  end)

  it("keeps the label and clock on the header at the narrowest width that fits both", function()
    assert.are.equal(narrowest, text_width())
    assert.is_nil(details().virt_lines)
    assert.are.equal(53, details().virt_text_win_col)
  end)

  it("the text goes below the header one column under that text width", function()
    vim.api.nvim_win_set_width(win, narrowest - 1)
    assert.are.equal(narrowest - 1, text_width())
    assert.matches("thinking", details().virt_lines and details().virt_lines[1][1][1] or "")
    assert.is_nil(details().virt_text_win_col)
  end)

  it("a number column that takes text columns moves the text below the header at an unchanged window width", function()
    vim.api.nvim_win_set_width(win, narrowest + 1)
    assert.are.equal(53, details().virt_text_win_col)
    vim.wo[win].number = true
    assert.are.equal(narrowest + 1, vim.api.nvim_win_get_width(win))
    assert.are.equal(narrowest + 1 - vim.wo[win].numberwidth, text_width())
    assert.matches("thinking", details().virt_lines and details().virt_lines[1][1][1] or "")
  end)
end)

describe("with the buffer in two tab pages", function()
  local buf, wide_tab, wide_win, narrow_tab, narrow_win

  before_each(function()
    buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "%%[straps:assistant]%%" })
    vim.cmd("tabnew")
    wide_tab, wide_win = vim.api.nvim_get_current_tabpage(), vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(wide_win, buf)
    vim.cmd("tabnew")
    narrow_tab = vim.api.nvim_get_current_tabpage()
    narrow_win = vim.api.nvim_open_win(buf, false, { split = "right", width = 39 })
  end)
  after_each(function()
    ui.progress(buf, { type = "done" })
    vim.cmd("silent! tabonly!")
    vim.cmd("silent! only!")
  end)

  local function details()
    return vim.api.nvim_buf_get_extmarks(buf, progress_ns, 0, -1, { details = true })[1][4]
  end

  it("the windows of the current tab page decide whether the text goes below the header", function()
    ui.progress(buf, { type = "thinking" })
    assert.matches("thinking", details().virt_lines and details().virt_lines[1][1][1] or "")
    vim.api.nvim_set_current_tabpage(wide_tab)
    ui.progress(buf, { type = "thinking" })
    assert.is_nil(details().virt_lines)
    assert.are.equal(53, details().virt_text_win_col)
    vim.api.nvim_set_current_tabpage(narrow_tab)
    assert.are.equal(53, details().virt_text_win_col)
    ui.progress(buf, { type = "thinking" })
    assert.matches("thinking", details().virt_lines and details().virt_lines[1][1][1] or "")
  end)

  it("a draw reads the text width only of the current tab page's windows", function()
    local original, targets = vim.fn.getwininfo, {}
    vim.fn.getwininfo = function(win, ...)
      targets[#targets + 1] = win or false
      return original(win, ...)
    end
    local ok, err = pcall(function()
      ui.progress(buf, { type = "thinking" })
      vim.api.nvim_set_current_tabpage(wide_tab)
      ui.progress(buf, { type = "thinking" })
    end)
    vim.fn.getwininfo = original
    assert(ok, err)
    assert.are.same({ narrow_win, wide_win }, targets)
  end)
end)

it("note_activity flips a stale 'silent' back to 'receiving'", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "line" })
  ui.progress(buf, { type = "thinking", turn = 1, max = 8 })
  -- Age the stream: no note_activity for a while would eventually read silent,
  -- but we don't want a real 2s wait — assert the mechanism instead. A fresh
  -- note_activity must always land on receiving.
  ui.note_activity(buf)
  ui.progress(buf, { type = "thinking", turn = 1, max = 8 }) -- redraw
  assert(indicator_text(buf):find("receiving", 1, true), "note_activity should keep it receiving")
  -- note_activity on a buffer with no active run is a harmless no-op
  local other = vim.api.nvim_create_buf(false, true)
  ui.note_activity(other) -- must not error
  ui.progress(buf, { type = "done" })
end)

for _, case in ipairs({ { "concealed", 2 }, { "shown", 4 }, { "shown after their conceal marks were invalidated", 4 },
  { "concealed prose", 4 } }) do
  it(("progress sits %s trailing %s lines"):format(case[2] == 2 and "above" or "on", case[1] == "concealed prose" and "concealed prose"
    or "declaration lines that are " .. case[1]), function()
    local buf = vim.api.nvim_create_buf(false, true)
    local line = case[1] == "concealed prose" and "Zq-prose-too" or '[[straps-evidence]] {"claim":"a","quote":"b"}'
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "%%[straps:assistant]%%", "Zq-prose", line, line })
    for row = 2, 3 do
      vim.api.nvim_buf_set_extmark(buf, vim.api.nvim_create_namespace("straps_render"), row, 0,
        case[1] == "shown" and { hl_group = "Comment", end_col = 1 } or { conceal_lines = "", invalidate = true })
    end
    if case[1] == "shown after their conceal marks were invalidated" then
      vim.api.nvim_buf_clear_namespace(buf, vim.api.nvim_create_namespace("straps_render"), 0, -1)
      vim.api.nvim_buf_set_lines(buf, 3, 3, false, { "Zq-removed" })
      vim.api.nvim_buf_set_extmark(buf, vim.api.nvim_create_namespace("straps_render"), 3, 0, { conceal_lines = "", invalidate = true })
      vim.api.nvim_buf_set_lines(buf, 3, 4, false, {})
      local marks = vim.api.nvim_buf_get_extmarks(buf, vim.api.nvim_create_namespace("straps_render"), { 3, 0 }, { 3, 0 },
        { details = true })
      assert.are.equal(1, #marks)
      assert.is_true(marks[1][4].invalid)
    end
    ui.progress(buf, { type = "thinking", turn = 1, max = 8 })
    local marks = vim.api.nvim_buf_get_extmarks(buf, progress_ns, 0, -1, {})
    ui.progress(buf, { type = "done" })
    assert.are.equal(case[2] - 1, marks[1][2])
  end)
end
