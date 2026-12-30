local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local state = require("straps.state")
local api = vim.api

local SCAN = [[
  local state, api = require("straps.state"), vim.api
  function _G.scan(buf)
    local last = state.transcript_end(buf)
    local blocks = {}
    for lnum, line in ipairs(api.nvim_buf_get_lines(buf, 0, last, false)) do
      local kind, attrs = state.match_marker(line)
      if kind then
        if blocks[#blocks] then blocks[#blocks].last_lnum = lnum - 1 end
        blocks[#blocks + 1] = { kind = kind, attrs = attrs, marker_lnum = lnum, first_lnum = lnum + 1, last_lnum = last }
      end
    end
    return blocks
  end
]]
loadstring(SCAN)()
local scan = _G.scan

local function transcript(buf, turns)
  local lines = {}
  for i = 1, turns do
    vim.list_extend(lines, {
      "%%[straps:user]%%", "question " .. i, "",
      "%%[straps:assistant]%%", "answer " .. i, "second line", "",
      '%%[straps:tool_use]%% {"id":"c' .. i .. '","name":"bash"}', "{}", "",
      '%%[straps:tool_result]%% {"id":"c' .. i .. '"}', "output", "more", "",
    })
  end
  vim.list_extend(lines, { "%%[straps:draft]%%", "" })
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
end

local function scratch(turns)
  local buf = api.nvim_create_buf(true, false)
  api.nvim_set_current_buf(buf)
  vim.bo[buf].undolevels = 1000
  transcript(buf, turns)
  return buf
end

local function generator(seed)
  local value = seed
  return function(low, high)
    value = (value * 16807) % 2147483647
    return low + value % (high - low + 1)
  end
end

local function markers(buf)
  local rows = {}
  for _, block in ipairs(scan(buf)) do rows[#rows + 1] = block.marker_lnum - 1 end
  return rows
end

local function edits(buf, pick)
  local function id() return "t" .. pick(1, 9) end
  local block = {
    function() return { "%%[straps:user]%%", "next question", "" } end,
    function() return { "%%[straps:assistant]%% inline", "text", "" } end,
    function() return { "%%[straps:bogus_kind]%% x", "odd", "" } end,
    function() return { '%%[straps:tool_use]%% {"name":"grep","id":"' .. id() .. '"}', '{"pattern":"x"}', "" } end,
    function() return { '%%[straps:tool_result]%% {"id":"' .. id() .. '"}', "a", "b", "" } end,
  }
  local function ex(command) vim.cmd("silent! " .. command) end
  local function marker_row()
    local rows = markers(buf)
    return rows[1] and rows[pick(1, #rows)]
  end
  return {
    { "append", function() state.append(buf, "assistant", nil, "reply text\nsecond") end },
    { "append", function() state.append(buf, "tool_use", { id = id(), name = "bash" }, "{}") end },
    { "append", function() state.append_text(buf, "word\n\nmore ", true) end },
    { "append", function()
      local row = state.transcript_end(buf)
      api.nvim_buf_set_lines(buf, row, row, false, block[pick(1, #block)]())
    end },
    { "mid-buffer edit", function()
      local row = pick(0, state.transcript_end(buf))
      api.nvim_buf_set_lines(buf, row, row, false, block[pick(1, #block)]())
    end },
    { "mid-buffer edit", function()
      local last = state.transcript_end(buf)
      if last < 2 then return end
      local row = pick(0, last - 1)
      api.nvim_buf_set_lines(buf, row, math.min(last, row + pick(1, 6)), false, {})
    end },
    { "mid-buffer edit", function()
      local last = state.transcript_end(buf)
      if last < 1 then return end
      local row = pick(0, last - 1)
      api.nvim_buf_set_lines(buf, row, row + 1, false, { "replaced" })
    end },
    { "marker edited in place", function()
      local row = marker_row()
      if row then api.nvim_buf_set_text(buf, row, 0, row, 0, { "x" }) end
    end },
    { "marker edited in place", function()
      local row = marker_row()
      if row then api.nvim_buf_set_text(buf, row, 10, row, 14, { pick(0, 1) == 0 and "user]%%" or "tool_result]%% " }) end
    end },
    { "marker edited in place", function()
      local row = marker_row()
      if not row then return end
      local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
      api.nvim_buf_set_text(buf, row, #line, row, #line, { ' {"id":"' .. id() .. '"}' })
    end },
    { "line joined into a marker", function()
      local row = marker_row()
      if row and row > 0 then ex(row .. "join!") end
    end },
    { "line joined into a marker", function()
      local row = marker_row()
      if row and row + 2 < state.transcript_end(buf) then ex((row + 1) .. "join") end
    end },
    { "undo", function() ex("undo") end },
    { "undo", function() ex("undo") end },
    { "redo", function() ex("redo") end },
    { ":move", function()
      local last = state.transcript_end(buf)
      if last < 6 then return end
      local from = pick(1, last - 3)
      ex(("%d,%dmove %d"):format(from, from + pick(0, 2), pick(0, last)))
    end },
    { "filter", function()
      local last = state.transcript_end(buf)
      if last < 6 then return end
      local from = pick(1, last - 3)
      ex(("%d,%d!cat"):format(from, from + 2))
    end },
    { ":s", function()
      local last = state.transcript_end(buf)
      if last < 2 then return end
      local from = pick(1, last - 1)
      ex(("%d,%ds/^%%%%\\[straps:\\(user\\|assistant\\)/%%%%[straps:system/e"):format(from, math.min(last, from + pick(0, 8))))
    end },
    { ":s", function()
      local last = state.transcript_end(buf)
      if last < 2 then return end
      local from = pick(1, last - 1)
      ex(("%d,%ds/^[a-z]/%%%%[straps:user]%%%%\\r&/e"):format(from, math.min(last, from + pick(0, 3))))
    end },
    { "draft marker deleted", function()
      local row = state.draft_row(buf)
      if row then api.nvim_buf_set_lines(buf, row, row + 1, false, {}) end
    end },
    { "draft marker replaced", function()
      local row = state.draft_row(buf)
      if row then api.nvim_buf_set_lines(buf, row, row + 1, false, { pick(0, 1) == 0 and "plain" or "%%[straps:user]%%" }) end
    end },
    { "line joined into the draft marker", function()
      local row = state.draft_row(buf)
      if row and row > 0 then ex(row .. "join!") end
    end },
    { "second draft marker", function()
      local row = pick(0, api.nvim_buf_line_count(buf))
      api.nvim_buf_set_lines(buf, row, row, false, { "%%[straps:draft]%%" })
    end },
    { "edit below the transcript", function()
      local count = api.nvim_buf_line_count(buf)
      local row = pick(math.min(state.transcript_end(buf) + 1, count), count)
      api.nvim_buf_set_lines(buf, row, row, false, pick(0, 1) == 0 and { "typed" } or block[pick(1, #block)]())
    end },
    { "edit below the transcript", function()
      local count = api.nvim_buf_line_count(buf)
      local row = state.transcript_end(buf) + 1
      if row < count then api.nvim_buf_set_lines(buf, pick(row, count - 1), count, false, { "typed" }) end
    end },
    { "draft position recomputed", function() state.reset_draft(buf) end },
    { "scheduled draft repair", function() vim.wait(2, function() return false end) end },
  }
end

describe("list_blocks after edits", function()
  local buf, path, unnamed
  local autoread = vim.o.autoread
  local transcript_end = state.transcript_end
  after_each(function()
    state.transcript_end = transcript_end
    for _, made in ipairs({ buf, unnamed }) do
      if api.nvim_buf_is_valid(made) then api.nvim_buf_delete(made, { force = true }) end
    end
    if path then os.remove(path) end
    buf, path, unnamed, vim.o.autoread = nil, nil, nil, autoread
  end)

  for seed = 1, 6 do
    it("equals a full scan after each of 300 random edit rounds, seed " .. seed, function()
      buf = scratch(4)
      local pick = generator(seed)
      local kinds = edits(buf, pick)
      local used, reused = {}, 0
      for round = 1, 300 do
        local before, tick = state.list_blocks(buf), api.nvim_buf_get_changedtick(buf)
        local names = {}
        for _ = 1, pick(1, 3) do
          local edit = kinds[pick(1, #kinds)]
          names[#names + 1], used[edit[1]] = edit[1], true
          edit[2]()
        end
        local blocks = state.list_blocks(buf)
        assert.are.same(scan(buf), blocks, ("seed %d round %d after %s"):format(seed, round, table.concat(names, ", ")))
        if api.nvim_buf_get_changedtick(buf) ~= tick and blocks[1] and rawequal(blocks[1], before[1]) then reused = reused + 1 end
      end
      for _, edit in ipairs(kinds) do assert(used[edit[1]], "no round used the edit kind " .. edit[1]) end
      assert(reused > 20, "rounds that kept the first block table: " .. reused)
    end)
  end

  it("keeps the block tables above an append and leaves tables it returned earlier unchanged", function()
    buf = scratch(3)
    local before = state.list_blocks(buf)
    local open = before[#before]
    local last = open.last_lnum
    state.append(buf, "user", nil, "another question")
    local after = state.list_blocks(buf)
    assert.are.same(scan(buf), after)
    assert.are.equal(#before + 1, #after)
    for i = 1, #before - 1 do assert(rawequal(before[i], after[i]), "block " .. i .. " is a new table") end
    assert.are.equal(last, open.last_lnum)
    assert.are.equal(after[#after].marker_lnum - 1, after[#before].last_lnum)
  end)

  it("equals a full scan after one edit that follows a call with a negative transcript end", function()
    buf = scratch(2)
    assert.are.equal(8, #state.list_blocks(buf))
    state.transcript_end = function() return -3 end
    assert.are.same({}, state.list_blocks(buf))
    state.transcript_end = transcript_end
    api.nvim_buf_set_lines(buf, 0, -1, false, { "%%[straps:user]%%", "q", "", "%%[straps:assistant]%%", "a", "", "%%[straps:draft]%%", "" })
    assert(state.transcript_end(buf) > 0)
    local blocks = state.list_blocks(buf)
    assert.are.equal(2, #blocks)
    assert.are.same(scan(buf), blocks)
  end)

  it("equals a full scan when a write raises the tick between two edits and a reload changes text above them", function()
    path = vim.fn.tempname()
    vim.o.autoread = true
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    buf = api.nvim_get_current_buf()
    transcript(buf, 3)
    vim.cmd("silent write")
    assert.are.equal(12, #state.list_blocks(buf))
    local count = api.nvim_buf_line_count(buf)
    api.nvim_buf_set_lines(buf, count - 3, count - 2, false, { "tail zero" })
    vim.cmd("silent write")
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    lines[1] = "no marker here"
    vim.fn.writefile(lines, path)
    vim.cmd("silent checktime")
    assert.are.equal("no marker here", api.nvim_buf_get_lines(buf, 0, 1, false)[1])
    state.transcript_end(buf)
    api.nvim_buf_set_lines(buf, count - 3, count - 2, false, { "tail" })
    local blocks = state.list_blocks(buf)
    assert.are.equal(11, #blocks)
    assert.are.same(scan(buf), blocks)
  end)

  for name, reload in pairs({
    [":checktime"] = function() vim.cmd("silent checktime") end,
    [":edit!"] = function() vim.cmd("silent edit!") end,
    ["an unload and a load"] = function(loaded)
      vim.cmd("enew")
      unnamed = api.nvim_get_current_buf()
      api.nvim_buf_delete(loaded, { force = true, unload = true })
      vim.fn.bufload(loaded)
      api.nvim_set_current_buf(loaded)
    end,
  }) do
    it("equals a full scan after " .. name .. " brings other text from the file and an edit follows", function()
      path = vim.fn.tempname()
      vim.o.autoread = true
      vim.cmd("edit " .. vim.fn.fnameescape(path))
      buf = api.nvim_get_current_buf()
      transcript(buf, 3)
      vim.cmd("silent write")
      assert.are.equal(12, #state.list_blocks(buf))
      local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
      lines[1] = "no marker here"
      vim.fn.writefile(lines, path)
      reload(buf)
      assert.are.equal("no marker here", api.nvim_buf_get_lines(buf, 0, 1, false)[1])
      state.transcript_end(buf)
      api.nvim_buf_set_lines(buf, #lines - 3, #lines - 2, false, { "tail" })
      local blocks = state.list_blocks(buf)
      assert.are.equal(11, #blocks)
      assert.are.same(scan(buf), blocks)
    end)
  end
end)

describe("list_blocks around an inccommand preview", function()
  local job
  local function child(code, ...) return vim.rpcrequest(job, "nvim_exec_lua", code, { ... }) end
  before_each(function()
    job = vim.fn.jobstart({ vim.v.progpath, "--embed", "-n", "-u", "NONE" }, { rpc = true })
    vim.rpcrequest(job, "nvim_ui_attach", 80, 24, {})
    child([[
      vim.opt.rtp:prepend(...)
      vim.o.inccommand = "nosplit"
      vim.api.nvim_buf_set_lines(0, 0, -1, false, {
        "%%[straps:user]%%", "hello", "", "%%[straps:assistant]%%", 'x%%[straps:tool_use]%% {"id":"a"}', "body", "", "tail", "",
      })
    ]], root)
    child(SCAN)
    child([[
      local state = require("straps.state")
      _G.previews = {}
      vim.api.nvim_set_decoration_provider(vim.api.nvim_create_namespace("list_blocks_spec"), { on_win = function(_, _, buf)
        if vim.api.nvim_get_mode().mode ~= "c" then return end
        local line = vim.api.nvim_buf_get_lines(buf, 4, 5, false)[1]
        if line:sub(1, 1) ~= "x" then
          _G.previews[#_G.previews + 1] = { line = line, same = vim.deep_equal(_G.scan(buf), state.list_blocks(buf)) }
        end
      end })
    ]])
  end)
  after_each(function() vim.fn.jobstop(job) end)

  local function preview()
    vim.rpcrequest(job, "nvim_input", ":5s/^x//")
    assert(vim.wait(3000, function() return child("return #_G.previews > 0 and _G.previews[#_G.previews].line:sub(1, 1) ~= 'x'") end, 10),
      "no redraw saw the preview text")
    local seen = child("return _G.previews")
    vim.rpcrequest(job, "nvim_input", "<Esc>")
    assert(vim.wait(3000, function() return child("return vim.api.nvim_get_mode().mode") == "n" end, 10), "the command line stayed open")
    assert.are.equal('x%%[straps:tool_use]%% {"id":"a"}', child("return vim.api.nvim_buf_get_lines(0, 4, 5, false)[1]"))
    return seen
  end

  it("equals a full scan when the list was built from preview text and two edits follow the cancel", function()
    local seen = preview()
    for _, shot in ipairs(seen) do assert(shot.same, "list_blocks differed from a full scan during the preview of " .. shot.line) end
    local same, count = unpack(child([[
      local state = require("straps.state")
      vim.api.nvim_buf_set_lines(0, 7, 8, false, { "tail one" })
      vim.api.nvim_buf_set_lines(0, 7, 8, false, { "tail two" })
      local blocks = state.list_blocks(0)
      return { vim.deep_equal(_G.scan(0), blocks), #blocks }
    ]]))
    assert.are.equal(2, count)
    assert(same, "list_blocks kept blocks from the preview text")
  end)

  it("equals a full scan during a preview that follows an edit", function()
    child([[
      require("straps.state").list_blocks(0)
      vim.api.nvim_buf_set_lines(0, 7, 8, false, { "tail one" })
    ]])
    local seen = preview()
    for _, shot in ipairs(seen) do assert(shot.same, "list_blocks kept blocks from before the preview of " .. shot.line) end
  end)
end)
