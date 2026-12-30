local root = vim.fn.getcwd()
vim.opt.rtp:prepend(root)
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
vim.env.XDG_CONFIG_HOME, vim.env.XDG_DATA_HOME = tmp, tmp
vim.env.OPENAI_API_KEY, vim.env.ANTHROPIC_API_KEY = "test-key", "test-key"
local straps = require("straps").setup({ model = "claude-sonnet-4-6", openai_model = "gpt-5",
  session_dir = tmp .. "/sessions", permission_review = "modal" })
dofile(root .. "/plugin/straps.lua")
local state, loop = require("straps.state"), require("straps.loop")
local commands = require("straps.image_commands")
local system, confirm = vim.system, vim.fn.confirm
local red, green = "UklGRhwAAABXRUJQVlA4TA8AAAAvAAAAAAcQ/Y/+ByKi/wEA", "UklGRhwAAABXRUJQVlA4TA8AAAAvAAAAAAfQ/4j+ByKi/wEA"
local prompt, tool = tmp .. "/red.png", tmp .. "/green.jpg"

local function write(path, encoded)
  local file = io.open(path, "wb")
  file:write(vim.base64.decode(encoded))
  file:close()
end

local function run(buf)
  loop.start(buf)
  if not vim.wait(5000, function() return not loop.running(buf) end) then error("loop timeout") end
end

local function reply(send, provider, first)
  local args = vim.json.encode({ path = tool })
  if provider == "openai" then
    if first then
      send({ type = "response.output_item.done", item = { type = "function_call", name = "view_image",
        call_id = "frame", arguments = args } })
    else
      send({ type = "response.output_text.delta", delta = "done" })
    end
    send({ type = "response.completed", response = { status = "completed" } })
  else
    local block = first and { type = "tool_use", id = "frame", name = "view_image" } or { type = "text" }
    local delta = first and { type = "input_json_delta", partial_json = args } or { type = "text_delta", text = "done" }
    send({ type = "content_block_start", index = 0, content_block = block })
    send({ type = "content_block_delta", index = 0, delta = delta })
    send({ type = "content_block_stop", index = 0 })
    send({ type = "message_delta", delta = { stop_reason = first and "tool_use" or "end_turn" } })
    send({ type = "message_stop" })
  end
end

local function images(body)
  local result = { prompt = {}, frame = {} }
  local function collect(parts, target)
    for _, part in ipairs(type(parts) == "table" and parts or {}) do
      if part.type == "input_image" or part.type == "image" then
        target[#target + 1] = { type = part.type, image_url = part.image_url, source = part.source }
      end
      if part.type == "tool_result" and part.tool_use_id == "frame" then collect(part.content, result.frame) end
    end
  end
  for _, item in ipairs(body.input or body.messages) do
    if item.role == "user" then collect(item.content, result.prompt) end
    if item.type == "function_call_output" and item.call_id == "frame" then collect(item.output, result.frame) end
  end
  return result
end

after_each(function() vim.system, vim.fn.confirm = system, confirm end)
teardown(function() vim.fn.delete(tmp, "rf") end)

for _, provider in ipairs({ "openai", "anthropic" }) do
  it("replays WebP prompt and tool images on " .. provider .. " after both files disappear", function()
    straps.config.provider = provider
    local requests = {}
    vim.fn.confirm = function() return 2 end
    vim.system = function(argv, opts, done)
      if argv[1] == vim.v.progpath then return system(argv, opts, done) end
      requests[#requests + 1] = vim.json.decode(opts.stdin)
      reply(function(event) opts.stdout(nil, "data: " .. vim.json.encode(event) .. "\n\n") end, provider, #requests == 1)
      opts.stderr(nil, "\nSTRAPS_HTTP_STATUS:200\n")
      done({ code = 0 })
      return { kill = function() end }
    end
    write(prompt, red)
    write(tool, green)
    local buf = state.new_session()
    vim.api.nvim_set_current_buf(buf)
    state.append_text(buf, "compare")
    vim.cmd("StrapsAddImage " .. vim.fn.fnameescape(prompt))
    if not vim.wait(5000, function() return not commands.pending(buf) end) then error("attachment timeout") end
    run(buf)
    assert.equals(2, #requests)
    local name = vim.api.nvim_buf_get_name(buf)
    vim.api.nvim_buf_delete(buf, { force = true })
    if not os.remove(prompt) or not os.remove(tool) then error("could not remove WebP sources") end
    buf = state.open_session_file(name)
    vim.api.nvim_set_current_buf(buf)
    state.append_text(buf, "compare again")
    run(buf)
    assert.equals(3, #requests)
    local function part(data)
      if provider == "openai" then return { type = "input_image", image_url = "data:image/webp;base64," .. data } end
      return { type = "image", source = { type = "base64", media_type = "image/webp", data = data } }
    end
    local expected = { prompt = { part(red) }, frame = { part(green) } }
    assert.same({ prompt = expected.prompt, frame = {} }, images(requests[1]))
    assert.same(expected, images(requests[2]))
    assert.same(expected, images(requests[3]))
  end)
end
