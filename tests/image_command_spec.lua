local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
vim.env.ANTHROPIC_API_KEY = "test-only"
require("straps").setup({ session_dir = vim.fn.tempname(), provider = "anthropic", model = "claude-sonnet-4-6" })
dofile(root .. "/plugin/straps.lua")
local png = vim.base64.decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPoYPgPAAKbAYjX0i0PAAAAAElFTkSuQmCC")
local state, loop = require("straps.state"), require("straps.loop")
require("straps.images").register_command("TestCapture", "capture", function(_, done) done(png, nil, function() return true end, "private target") end)
it("sends the reviewed bytes through the command, loop and native provider", function()
  local buf = state.new_session()
  vim.api.nvim_set_current_buf(buf)
  state.append_text(buf, "describe")
  local bodies, system, confirm = {}, vim.system, vim.fn.confirm
  vim.fn.confirm = function() return 2 end
  vim.system = function(_, opts, done)
    bodies[#bodies + 1] = vim.json.decode(opts.stdin)
    opts.stdout(nil, 'data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n' ..
      'data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"violet test pixel"}}\n\n' ..
      'data: {"type":"content_block_stop","index":0}\n\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}\n\ndata: {"type":"message_stop"}\n\n')
    opts.stderr(nil, "\nSTRAPS_HTTP_STATUS:200\n")
    done({ code = 0 })
    return {kill = function() end}
  end
  vim.cmd("TestCapture")
  local finished = vim.wait(3000, function() return not loop.running(buf) end)
  vim.system, vim.fn.confirm = system, confirm
  assert.is_true(finished)
  assert.equals(1, #bodies)
  local content = bodies[1].messages[#bodies[1].messages].content
  local image
  for _, part in ipairs(content) do if part.type == "image" then image = part.source end end
  assert.equals(png, vim.base64.decode(image.data))
  local transcript = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  assert.is_truthy(transcript:find("violet test pixel", 1, true))
  assert.is_nil(transcript:find(image.data, 1, true))
  assert.is_nil(vim.json.encode(bodies[1]):find("private target", 1, true))
  vim.api.nvim_buf_delete(buf, { force = true })
end)
