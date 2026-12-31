local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local questions = require("straps.questions")
local original_input = vim.ui.input
local buf, ctx, resolutions, answer, cancel

local function start(input)
  local co = coroutine.create(function() return questions.ask(input, ctx) end)
  local ok, err = coroutine.resume(co)
  assert(ok, tostring(err))
  return co
end

local function finish(co)
  assert.equals(1, resolutions)
  local ok, result = coroutine.resume(co, answer)
  assert(ok, tostring(result))
  return result
end

local function key(lhs)
  local callback
  vim.api.nvim_buf_call(buf, function() callback = vim.fn.maparg(lhs, "n", false, true).callback end)
  assert(type(callback) == "function", "missing key callback " .. lhs)
  return callback
end

local function capture_input()
  local captured = {}
  vim.ui.input = function(_, fn) captured.answer = fn end
  return captured
end

local function buffer_line_count(first)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and vim.api.nvim_buf_get_lines(b, 0, 1, false)[1] == first then
      return vim.api.nvim_buf_line_count(b)
    end
  end
end

before_each(function()
  resolutions, answer, cancel = 0, nil, nil
  buf = vim.api.nvim_create_buf(false, true)
  vim.b[buf].straps_session = true
  vim.api.nvim_set_current_buf(buf)
  ctx = {
    bufnr = buf,
    await = function(begin)
      begin(function(value) resolutions, answer = resolutions + 1, value end)
      return coroutine.yield()
    end,
    on_cancel = function(fn) cancel = fn end,
  }
end)

after_each(function()
  vim.ui.input = original_input
  if vim.api.nvim_buf_is_valid(buf) then vim.api.nvim_buf_delete(buf, { force = true }) end
end)

it("shows the full preview and content, and returns the chosen label", function()
  local input = { question = "Which?", content = string.rep("body\n", 205),
    options = { { label = "A", preview = string.rep("line\n", 205), filetype = "lua" }, "B" } }
  local co = start(input)
  assert.equals(206, buffer_line_count("line"))
  assert.equals(208, buffer_line_count("Which?"))
  key("1")()
  assert.equals("user chose option 1: A", finish(co))
end)

it("returns typed text verbatim and ignores later input callbacks", function()
  local input = capture_input()
  local co = start({ question = "Type" })
  input.answer(" exact text \n")
  input.answer("late")
  assert.equals("user answered:  exact text \n", finish(co))
end)

it("numbers the options it displays when the list holds invalid entries", function()
  local co = start({ question = "Which change?", options = { false, { label = "First" }, { label = "Second" } } })
  key("2")()
  assert.equals("user chose option 2: Second", finish(co))
end)

it("rejects options that are not a table before it displays a question", function()
  local input = capture_input()
  for _, options in ipairs({ false, 1, "A" }) do
    assert.has_error(function() questions.ask({ question = "Type", options = options }, ctx) end, "ask_user: options must be a table")
  end
  assert.is_nil(input.answer)
end)

it("takes free text after Other and ignores the closed option prompt", function()
  local input = capture_input()
  local co = start({ question = "Which?", options = { "A" } })
  local other = key("o")
  other()
  assert.equals(1, resolutions)
  local ok, err = coroutine.resume(co, answer)
  assert(ok, tostring(err))
  other()
  assert.equals(1, resolutions)
  resolutions = 0
  input.answer("other answer")
  assert.equals("user answered (free text): other answer", finish(co))
end)

it("reports a dismissed option prompt and ignores a later choice", function()
  local co = start({ question = "Which?", options = { "A" } })
  local choose = key("1")
  key("<Esc>")()
  choose()
  assert.matches("dismissed the question", finish(co), 1, true)
end)

for name, act in pairs({
  ["the run is cancelled"] = function(input) cancel(); input.answer("late answer") end,
  ["the text is empty"] = function(input) input.answer("") end,
  ["the context is cancelled when the text arrives"] = function(input)
    ctx.cancelled = function() return true end
    input.answer("cancelled text")
  end,
}) do
  it("reports a dismissed input when " .. name, function()
    local input = capture_input()
    local co = start({ question = "Type" })
    act(input)
    assert.matches("dismissed the input", finish(co), 1, true)
  end)
end

it("shows a long question with its content before it asks for text", function()
  local lines
  vim.ui.input = function(_, callback)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local shown = vim.api.nvim_win_get_buf(win)
      if vim.api.nvim_buf_get_lines(shown, 0, 1, false)[1] == "question line" then
        lines = vim.api.nvim_buf_line_count(shown)
      end
    end
    callback("accepted")
  end
  local co = start({ question = string.rep("question line\n", 205), content = "full content" })
  assert.equals(208, lines)
  assert.equals("user answered: accepted", finish(co))
end)

local function question_text(length)
  return ("word "):rep(length / 5 - 1) .. "last."
end

local function whole_buffer_visible(win)
  vim.cmd.redraw()
  local info = vim.fn.getwininfo(win)[1]
  local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
  return info.topline == 1 and view.skipcol == 0 and vim.api.nvim_win_text_height(win, {}).all <= info.height
end

local function screen_text(win)
  vim.cmd.redraw()
  local info, cells = vim.fn.getwininfo(win)[1], {}
  for row = info.winrow, info.winrow + info.height + info.winbar - 1 do
    for column = info.wincol, info.wincol + info.width - 1 do cells[#cells + 1] = vim.fn.screenstring(row, column) end
  end
  return table.concat(cells)
end

describe("with a relay active", function()
  local relay = require("straps.relay")

  before_each(function()
    vim.cmd("silent only!")
    resolutions = 0
    relay.set({ active = function() return true end, prompt = function() return function() end end })
  end)

  after_each(function()
    relay.set(nil)
    vim.cmd.stopinsert()
    vim.cmd("silent only!")
  end)

  local function type_answer(text)
    vim.api.nvim_buf_set_lines(0, -2, -1, false, { text })
    vim.api.nvim_win_set_cursor(0, { vim.api.nvim_buf_line_count(0), #text })
    vim.cmd.redraw()
    vim.api.nvim_exec_autocmds("TextChangedI", { buffer = 0 })
  end

  local function submit(co)
    vim.fn.maparg("<CR>", "n", false, true).callback()
    return finish(co)
  end

  it("shows a wrapped question above the input line", function()
    local co = start({ question = question_text(250) })
    assert.is_true(whole_buffer_visible(vim.api.nvim_get_current_win()))
    assert.equals(vim.api.nvim_win_text_height(0, {}).all + 1, vim.api.nvim_win_get_height(0))
    type_answer("yes")
    assert.equals("user answered: yes", submit(co))
  end)

  it("wraps the question when the user has turned wrap off", function()
    local wrap = vim.go.wrap
    vim.cmd("set nowrap")
    local co = start({ question = question_text(250) })
    local text = screen_text(vim.api.nvim_get_current_win())
    type_answer("yes")
    local result = submit(co)
    vim.cmd(wrap and "set wrap" or "set nowrap")
    assert.equals("user answered: yes", result)
    assert.truthy(text:find("last.", 1, true))
  end)

  it("keeps the question visible while the answer wraps", function()
    local co = start({ question = question_text(60) })
    local reply = ("reply "):rep(50)
    type_answer(reply)
    assert.is_true(whole_buffer_visible(vim.api.nvim_get_current_win()))
    assert.equals("user answered: " .. reply, submit(co))
  end)

  it("limits the input split to half the screen", function()
    local co = start({ question = question_text(3500) })
    assert.equals(math.floor(vim.o.lines / 2), vim.api.nvim_win_get_height(0))
    type_answer("yes")
    local text = screen_text(vim.api.nvim_get_current_win())
    assert.truthy(text:find("last.", 1, true))
    assert.truthy(text:find("yes", 1, true))
    assert.equals("user answered: yes", submit(co))
  end)

  it("refits the input split when it narrows while another window has focus", function()
    local co = start({ question = question_text(250) })
    local split = vim.api.nvim_get_current_win()
    vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true, { split = "right", win = split, width = 40 })
    vim.api.nvim_exec_autocmds("WinResized", {})
    assert.is_true(whole_buffer_visible(split))
    vim.api.nvim_set_current_win(split)
    type_answer("yes")
    assert.equals("user answered: yes", submit(co))
  end)
end)

describe("a one-option card", function()
  local win

  before_each(function()
    vim.cmd("silent only!")
    vim.cmd("topleft new")
    vim.cmd.wincmd("j")
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_height(win, 5)
  end)

  after_each(function() vim.cmd("silent only!") end)

  local function ask()
    return start({ question = question_text(250), options = { "Only" } })
  end

  local function choose(co)
    key("1")()
    assert.equals("user chose option 1: Only", finish(co))
  end

  it("grows a short session window to show the question, then restores it", function()
    local co = ask()
    assert.is_true(whole_buffer_visible(win))
    choose(co)
    assert.equals(5, vim.api.nvim_win_get_height(win))
  end)

  it("restores the first height after the selection moves", function()
    local co = ask()
    key("j")()
    choose(co)
    assert.equals(5, vim.api.nvim_win_get_height(win))
  end)

  it("grows by the card's rows when the session is longer than the screen", function()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.fn["repeat"]({ "earlier" }, 100))
    local co = ask()
    assert.equals(vim.api.nvim_win_text_height(win, { start_row = 99 }).all, vim.api.nvim_win_get_height(win))
    choose(co)
  end)

  it("keeps the height of a window that already fits the card", function()
    vim.api.nvim_win_set_height(win, 17)
    local co = ask()
    assert.equals(17, vim.api.nvim_win_get_height(win))
    choose(co)
  end)

  it("leaves the layout alone when a window opened during the question", function()
    local co = ask()
    vim.cmd("topleft new")
    local heights = vim.tbl_map(vim.api.nvim_win_get_height, vim.api.nvim_tabpage_list_wins(0))
    choose(co)
    assert.same(heights, vim.tbl_map(vim.api.nvim_win_get_height, vim.api.nvim_tabpage_list_wins(0)))
  end)

  it("restores the height when a floating window opened during the question", function()
    local co = ask()
    local float = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false,
      { relative = "editor", row = 1, col = 1, width = 10, height = 2 })
    choose(co)
    vim.api.nvim_win_close(float, true)
    assert.equals(5, vim.api.nvim_win_get_height(win))
  end)

  it("grows again when the selection moves after the window became too short", function()
    local co = ask()
    vim.api.nvim_win_set_height(win, 6)
    key("j")()
    assert.is_true(whole_buffer_visible(win))
    choose(co)
    assert.equals(5, vim.api.nvim_win_get_height(win))
  end)

  it("does not take rows from the content split, which shows the question", function()
    local co = start({ question = question_text(250), content = ("body\n"):rep(5), options = { "Only" } })
    local content
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.wo[w].winbar == "ask_user content" then content = w end
    end
    assert.equals(9, vim.api.nvim_win_get_height(content))
    choose(co)
  end)

  it("keeps the height of a floating session window", function()
    local float = vim.api.nvim_open_win(buf, true, { relative = "editor", row = 1, col = 1, width = 60, height = 5 })
    vim.api.nvim_win_close(win, true)
    local co = ask()
    local height = vim.api.nvim_win_get_height(float)
    key("1")()
    local result = finish(co)
    vim.api.nvim_win_close(float, true)
    assert.equals("user chose option 1: Only", result)
    assert.equals(5, height)
  end)
end)
