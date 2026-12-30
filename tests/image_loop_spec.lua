local root = vim.fn.getcwd()
vim.opt.rtp:prepend(root)
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
tmp = vim.uv.fs_realpath(tmp)
vim.env.XDG_CONFIG_HOME, vim.env.XDG_DATA_HOME, vim.env.OPENAI_API_KEY = tmp, tmp, "test-key"
require("straps").setup({ provider = "openai", openai_model = "gpt-5", session_dir = tmp .. "/sessions", permission_review = "modal" })
dofile(root .. "/plugin/straps.lua")
local state, loop = require("straps.state"), require("straps.loop")
local system, confirm = vim.system, vim.fn.confirm
local path = tmp .. "/fixture.png"
local encoded = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPoYPgPAAKbAYjX0i0PAAAAAElFTkSuQmCC"
local requests, buf = {}, state.new_session()
local function run(text)
  vim.api.nvim_set_current_buf(buf)
  if text then state.append_text(buf, text) end
  loop.start(buf)
  if not vim.wait(5000, function() return not loop.running(buf) end) then error("loop timeout after request " .. #requests) end
end
local function outputs(body)
  local result = {}
  for _, item in ipairs(body.input) do
    if item.type == "function_call_output" then
      for _, part in ipairs(type(item.output) == "table" and item.output or {}) do
        if part.type == "input_image" then result[item.call_id] = part.image_url end
      end
    end
  end
  return result
end
teardown(function()
  vim.system, vim.fn.confirm = system, confirm
  vim.fn.delete(tmp, "rf")
end)
it("sends a native tool image and replays the saved bytes after reopening without the source", function()
  local file = io.open(path, "wb")
  file:write(vim.base64.decode(encoded))
  file:close()
  vim.fn.confirm = function() return 2 end
  vim.system = function(argv, opts, done)
    if argv[1] == vim.v.progpath then return system(argv, opts, done) end
    requests[#requests + 1] = vim.json.decode(opts.stdin)
    local function send(event) opts.stdout(nil, "data: " .. vim.json.encode(event) .. "\n\n") end
    if #requests == 1 then
      send({ type = "response.output_item.done", item = { type = "function_call", name = "view_image", call_id = "frame",
        arguments = vim.json.encode({ path = path }) } })
    else
      send({ type = "response.output_text.delta", delta = "fixture reply" })
    end
    send({ type = "response.completed", response = { status = "completed" } })
    local status = "\nSTRAPS_HTTP_STATUS:200\n"
    if opts.stderr then opts.stderr(nil, status) end
    done({ code = 0, stderr = status })
    return { kill = function() end }
  end
  vim.api.nvim_set_current_buf(buf)
  state.append_text(buf, "reference")
  vim.cmd("StrapsAddImage " .. vim.fn.fnameescape(path))
  local commands = require("straps.image_commands")
  if not vim.wait(5000, function() return not commands.pending(buf) end) then error("attachment timeout") end
  run()
  local function references(body)
    local parts = {}
    for _, item in ipairs(body.input) do
      if item.role == "user" and type(item.content) == "table" then
        for _, part in ipairs(item.content) do
          if part.type == "input_image" then parts[#parts + 1] = part.image_url end
        end
      end
    end
    return parts
  end
  local expected = { frame = "data:image/png;base64," .. encoded }
  assert.same(expected, outputs(requests[2]))
  local name = vim.api.nvim_buf_get_name(buf)
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.fn.delete(path)
  buf = state.open_session_file(name)
  run("compare")
  assert.same(expected, outputs(requests[3]))
  for _, body in ipairs(requests) do assert.same({ expected.frame }, references(body)) end
  assert.is_nil(table.concat(vim.fn.readfile(name), "\n"):find(encoded, 1, true))
end)
