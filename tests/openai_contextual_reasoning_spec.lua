local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.rtp:prepend(root)
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
vim.env.OPENAI_API_KEY = 'test-key'
require('straps').setup({ provider = 'openai', openai_model = 'test', session_dir = vim.fn.tempname(), gzip = false })
local state = require('straps.state')
local loop = require('straps.loop')
local function noop() end
loop.install_contextual({ begin = function() return {} end, bind = noop, finish = noop, stop = noop, close = noop })
local orig = vim.system
local buf
after_each(function()
  vim.system = orig
  vim.api.nvim_buf_delete(buf, { force = true })
end)

it('omits the first contextual response’s encrypted item on the next contextual run', function()
  buf = state.new_session()
  local requests = {}
  vim.system = function(cmd, opts, done)
    if cmd[1] ~= vim.fn.exepath('curl') then return orig(cmd, opts, done) end
    requests[#requests + 1] = vim.json.decode(opts.stdin)
    local event = { type = 'response.completed', response = { status = 'completed', output = {
      { type = 'reasoning', encrypted_content = 'opaque-private' },
      { type = 'message', phase = 'final_answer', role = 'assistant', content = { { type = 'output_text', text = 'public answer' } } },
    } } }
    vim.schedule(function()
      opts.stdout(nil, 'data: ' .. vim.json.encode(event) .. '\n\n')
      done({ code = 0, stderr = 'STRAPS_HTTP_STATUS:200\n' })
    end)
    return { kill = noop }
  end
  for _, question in ipairs({ 'one', 'two' }) do
    state.append_text(buf, question)
    loop.start(buf)
    assert(vim.wait(3000, function() return not loop.running(buf) end))
    assert.equals('ok', vim.b[buf].straps_run_reason)
  end
  assert.equals(2, #requests)
  assert.same({ { role = 'user', content = 'one' }, { role = 'assistant', phase = 'final_answer', content = 'public answer' },
    { role = 'user', content = 'two' } }, requests[2].input)
end)
