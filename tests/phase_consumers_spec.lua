local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.rtp:prepend(root)
package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path
local straps = require('straps').setup({})
straps.config.session_dir = vim.fn.tempname()
local state = require('straps.state')
local registry = require('straps.registry')
local reports = require('straps.call_report')
local function append_call(b, id)
  state.append(b, 'tool_use', { id = id, name = 'read_file' }, vim.json.encode({ path = string.rep(id, 300) }))
end
local function turns()
  local b = state.new_session()
  for _, id in ipairs({ 'old', 'new' }) do
    state.append(b, 'assistant', nil, '')
    append_call(b, id)
    state.append(b, 'assistant', { phase = 'commentary' }, 'checking ' .. id)
    state.append(b, 'assistant', {}, 'still checking')
    state.append(b, 'tool_result', { id = id }, string.rep(id, 300))
  end
  return b
end
local function inputs(b)
  local out = {}
  for _, msg in ipairs(state.messages(b)) do
    for _, part in ipairs(msg.content) do
      if part.type == 'tool_use' then out[part.id] = part.input.path or false end
    end
  end
  return out
end
it('locks tool calls before commentary for excision', function()
  local b = turns()
  registry.call('tool.transcript_excise', { range = { from = 1, to = #state.list_blocks(b) }, note = 'remove' }, { bufnr = b })
  assert.same({ old = false, new = string.rep('new', 300) }, inputs(b))
end)
it('keeps whole assistant turns during compaction', function()
  local b = turns()
  registry.call('fn.compact', b, { keep_turns = 1 })
  assert.same({ old = false, new = string.rep('new', 300) }, inputs(b))
end)
it('round trips item markers and escaped marker text through a reopened transcript', function()
  local b = state.new_session()
  local expected = {}
  for _, item in ipairs({ { 'assistant' }, { 'assistant_message', {} }, { 'assistant_null', { phase = vim.NIL } },
    { 'assistant_commentary', { phase = 'commentary' } }, { 'assistant_final_answer', { phase = 'final_answer' } } }) do
    local text = '%%[straps:' .. item[1] .. ']%%'
    state.append(b, 'assistant', item[2], text)
    expected[#expected + 1] = { marker = text, text = text, phase = item[2] and item[2].phase }
  end
  local path = vim.api.nvim_buf_get_name(b)
  vim.api.nvim_buf_delete(b, { force = true })
  b = state.open_session_file(path)
  local actual, parts = {}, state.messages(b)[1].content
  for _, block in ipairs(state.list_blocks(b)) do
    if block.kind == 'assistant' then
      local part = parts[#actual + 1]
      actual[#actual + 1] = { marker = vim.api.nvim_buf_get_lines(b, block.marker_lnum - 1, block.marker_lnum, false)[1], text = part.text, phase = part.phase }
    end
  end
  assert.same(expected, actual)
end)
it('limits child answers to the current run and latest assistant turn', function()
  local b = state.new_session()
  vim.b[b].straps_parent = state.new_session()
  state.append(b, 'assistant', { phase = 'final_answer' }, 'inherited')
  reports.start(b, {})
  local answers = { reports.answer(b) }
  state.append(b, 'assistant', { phase = 'commentary' }, 'working')
  answers[#answers + 1] = reports.answer(b)
  state.append(b, 'assistant', {}, 'fallback')
  state.append(b, 'assistant', { phase = vim.NIL }, 'null')
  answers[#answers + 1] = reports.answer(b)
  state.append(b, 'assistant', { phase = 'final_answer' }, 'first')
  state.append(b, 'assistant', { phase = 'final_answer' }, 'second')
  answers[#answers + 1] = reports.answer(b)
  state.append(b, 'user', nil, 'next')
  append_call(b, 'toolonly')
  answers[#answers + 1] = reports.answer(b)
  assert.same({ '', '', 'fallback\nnull', 'first\nsecond', '' }, answers)
end)
