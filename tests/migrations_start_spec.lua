local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local scratch = vim.fn.tempname()
for name, folder in pairs({ XDG_DATA_HOME = "data", XDG_STATE_HOME = "state", XDG_CACHE_HOME = "cache", XDG_CONFIG_HOME = "config",
  XDG_RUNTIME_DIR = "run" }) do
  vim.env[name] = scratch .. "/" .. folder
  vim.fn.mkdir(scratch .. "/" .. folder, "p", 448)
end
vim.env.ANTHROPIC_API_KEY = "test-only"
vim.fn.mkdir(scratch .. "/sessions", "p")
local sessions = vim.uv.fs_realpath(scratch .. "/sessions")
assert(vim.startswith(vim.fn.stdpath("data"), scratch), "the tests must not touch the real data folder")

local straps = require("straps")
straps.setup({ session_dir = sessions, provider = "anthropic", model = "small-model", gzip = false,
  models = { { id = "small-model", context = 32000, max_output = 4096, vision = true } },
  max_tokens = 4096, max_tool_result_bytes = 200000 })
local png = vim.base64.decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPoYPgPAAKbAYjX0i0PAAAAAElFTkSuQmCC")
require("straps.images").register_command("TestCapture", "capture",
  function(_, done) done(png, nil, function() return true end, "target") end)
local state, loop, registry = straps.state, straps.loop, straps.registry
registry.define({ name = "fn.build_tools", kind = "fn",
  source = "return function() return { { name = 'new_read', description = 'reads', input_schema = { type = 'object' } } } end" })
require("straps.migrations").register({ id = "test/start-1", tools = { old_read = { to = "new_read" } } })

local function has(text, part) return text:find(part, 1, true) ~= nil end

local function open(name, result)
  local lines = { "%%[straps:system]%%", "Hi", "", "%%[straps:user]%%", "hi", "" }
  for i = 1, 2 do
    vim.list_extend(lines, { ('%%%%[straps:tool_use]%%%% {"id":"c%d","name":"old_read"}'):format(i), "{}", "",
      ('%%%%[straps:tool_result]%%%% {"id":"c%d","is_error":false}'):format(i), result, "" })
  end
  vim.list_extend(lines, { "%%[straps:assistant]%%", "ok", "", "%%[straps:user]%%", "" })
  vim.fn.writefile(lines, sessions .. "/" .. name)
  local buf = state.open_session_file(sessions .. "/" .. name)
  vim.api.nvim_set_current_buf(buf)
  return buf
end

local notes, requests
local system, notify, confirm = vim.system, vim.notify, vim.fn.confirm
before_each(function()
  notes, requests = {}, {}
  vim.notify = function(text) notes[#notes + 1] = text end
  vim.fn.confirm = function() return 2 end
  vim.system = function(_, opts, done)
    local body = vim.json.decode(opts.stdin)
    requests[#requests + 1] = body
    local content = body.messages[#body.messages].content
    local last = content[#content]
    local text = last.type == "text" and vim.startswith(last.text, "Write a historical handoff") and "SUMMARY" or "ANSWER"
    local function event(data) opts.stdout(nil, "data: " .. vim.json.encode(data) .. "\n\n") end
    vim.schedule(function()
      event({ type = "message_start", message = { usage = { input_tokens = 10, output_tokens = 0 } } })
      event({ type = "content_block_start", index = 0, content_block = { type = "text", text = "" } })
      event({ type = "content_block_delta", index = 0, delta = { type = "text_delta", text = text } })
      event({ type = "content_block_stop", index = 0 })
      event({ type = "message_delta", delta = { stop_reason = "end_turn" }, usage = { output_tokens = 5 } })
      event({ type = "message_stop" })
      if opts.stderr then opts.stderr(nil, "\nSTRAPS_HTTP_STATUS:200\n") end
      done({ code = 0, stderr = "STRAPS_HTTP_STATUS:200\n" })
    end)
    return { kill = function() end }
  end
end)
local model, models = straps.config.model, straps.config.models
after_each(function()
  vim.system, vim.notify, vim.fn.confirm = system, notify, confirm
  straps.config.model, straps.config.models = model, models
end)

local function text_of(buf) return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end

describe("the first run of a session with old tool names", function()
  it("can begin with a rollover", function()
    local buf = open("large.straps", ("word "):rep(15000))
    require("straps.steering").deliver(buf, "go on", function() end)
    assert(vim.wait(8000, function() return not loop.running(buf) end, 5), "the run did not end")
    local text = text_of(buf)
    assert(not has(text, "run error") and has(text, "ANSWER"), text:sub(-600))
    assert.are.equal(2, #requests)
    assert(not has(vim.json.encode(requests), '"name":"old_read"'))
  end)

  it("can send an image, and notes it once", function()
    straps.config.model = "claude-sonnet-4-6"
    straps.config.models = { { id = straps.config.model, context = 200000, vision = true } }
    local buf = open("image.straps", "short")
    state.append_text(buf, "describe")
    vim.cmd("TestCapture")
    assert(vim.wait(5000, function() return not loop.running(buf) end, 5), "the run did not end")
    assert(#requests == 1, vim.inspect(notes))
    local calls, images = {}, 0
    for _, message in ipairs(requests[1].messages) do
      for _, part in ipairs(message.content) do
        if part.type == "tool_use" then table.insert(calls, { part.id, part.name }) end
        if part.type == "image" then images = images + 1 end
      end
    end
    assert.same({ { "c1", "new_read" }, { "c2", "new_read" } }, calls)
    assert.are.equal(1, images)
    local _, count = text_of(buf):gsub("PNG share approved", "")
    assert.are.equal(1, count)
  end)
end)
