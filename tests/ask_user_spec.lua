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
