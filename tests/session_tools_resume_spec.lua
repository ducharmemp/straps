local script = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
local root = vim.fn.fnamemodify(script, ":h:h")
local api_name = "resumed_echo"
local name = "tool." .. api_name
local schema = { type = "object", properties = { word = { type = "string" } }, required = { "word" } }
local doc = "Echo the supplied word."
local definition = { name = name, kind = "tool", doc = doc, read = true, write = false, input_schema = vim.json.encode(schema), source = [[
_G.resume_loads = _G.resume_loads + 1
return function(input)
  _G.resume_calls = _G.resume_calls + 1
  return "echo:" .. input.word
end]] }

local function check(label, value)
  assert(value, label)
end

local function tool_use(id, tool, input)
  return { stop_reason = "tool_use", content = { { type = "tool_use", id = id, name = tool, input = input } } }
end

local function result_for(req, id)
  for _, message in ipairs(req.messages) do
    for _, part in ipairs(message.content) do
      if part.type == "tool_result" and part.tool_use_id == id and not part.is_error then return part.content end
    end
  end
end

local function worker(phase, dir)
  vim.opt.rtp:prepend(root)
  vim.o.swapfile = false
  require("straps").setup({ session_dir = dir .. "/sessions", permission_review = "modal" })
  local state, registry, loop = require("straps.state"), require("straps.registry"), require("straps.loop")
  local requests, prompts = {}, {}
  local prompt_loads, first_request = {}, nil
  vim.fn.confirm = function(message)
    prompt_loads[#prompts + 1] = _G.resume_loads
    prompts[#prompts + 1] = message
    return 1
  end
  _G.resume_loads, _G.resume_calls = 0, 0
  registry.define({ name = "fn.provider", kind = "fn", source = "return function(...) return _G.resume_provider(...) end" })
  _G.resume_provider = function(req, ctx)
    requests[#requests + 1] = req
    if phase == "define" then
      if #requests == 1 then return tool_use("create_echo", "registry_define", definition) end
      return ctx.await(function() end)
    end
    if #requests == 1 then
      first_request = { entry = registry.get(name), loads = _G.resume_loads, prompts = #prompts,
        grants = vim.deepcopy(registry.granted(ctx.bufnr)) }
      return tool_use("invoke_echo", api_name, { word = "resumed" })
    end
    ctx.emit({ type = "text_delta", text = "done" })
    return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } }
  end
  if phase == "define" then
    local buf = state.new_session()
    registry.grant(buf, "cap:exec")
    state.append_text(buf, "Define the echo tool")
    loop.start(buf)
    assert(vim.wait(5000, function() return #requests == 2 or not loop.running(buf) end))
    local ack = requests[2] and result_for(requests[2], "create_echo")
    check("acknowledged definition", type(ack) == "string" and ack:find("defined " .. name, 1, true))
    check("approved definition", #prompts == 1 and prompts[1]:find("allow registry_define?", 1, true))
    registry.set_active_scope(buf)
    registry.grant(buf, registry.tool_grant_key(api_name))
    local entry = registry.get(name)
    local record = { path = vim.api.nvim_buf_get_name(buf), identity = entry.identity }
    assert(vim.fn.writefile({ vim.json.encode(record) }, dir .. "/pending") == 0)
    assert(vim.uv.fs_rename(dir .. "/pending", dir .. "/ack"))
    vim.wait(30000, function() return false end)
    error("parent did not send SIGKILL")
  end
  local record = vim.json.decode(vim.fn.readfile(dir .. "/ack")[1])
  registry.define({ name = "fn.resume_identity_offset", kind = "fn", source = "return function() end" })
  local ui = require("straps.ui")
  local buf = state.open_session_file(record.path)
  ui.show_session(buf, "none")
  local function entry()
    local old = registry.set_active_scope(buf)
    local e = registry.get(name)
    registry.set_active_scope(old)
    return e
  end
  check("view has no tool", not entry())
  check("view has no effects", _G.resume_loads == 0 and _G.resume_calls == 0 and #prompts == 0 and #requests == 0)
  ui.resume_session(record.path, "none")
  check("resume alone has no tool", not entry())
  check("resume alone has no effects", _G.resume_loads == 0 and _G.resume_calls == 0 and #prompts == 0 and #requests == 0)
  state.append(buf, "user", nil, "Call the echo tool")
  loop.start(buf)
  assert(vim.wait(5000, function() return not loop.running(buf) end))
  check("first request has local tool", first_request and first_request.entry and first_request.entry.scope == buf)
  check("fresh identity", first_request.entry.identity ~= record.identity)
  check("restored scheduling flags", first_request.entry.read == true and first_request.entry.write == false)
  check("no restored grants", next(first_request.grants) == nil)
  check("trusted definition restored without another prompt", first_request.prompts == 0 and first_request.loads == 1)
  local matches = {}
  for _, tool in ipairs(requests[1] and requests[1].tools or {}) do
    if tool.name == api_name then matches[#matches + 1] = tool end
  end
  check("first outbound tool list", #matches == 1)
  check("outbound description", matches[1].description == doc)
  check("outbound schema", vim.deep_equal(matches[1].input_schema, schema))
  check("call required consent", #prompts == 1 and prompts[1]:find("allow " .. api_name .. "?", 1, true))
  check("resumed body ran once", _G.resume_calls == 1)
  check("outbound call result", #requests == 2 and result_for(requests[2], "invoke_echo") == "echo:resumed")
  ui.resume_session(record.path, "none")
  state.append(buf, "user", nil, "Finish")
  loop.start(buf)
  assert(vim.wait(5000, function() return not loop.running(buf) end))
  check("repeated resume reached provider", #requests == 3)
  check("repeated resume preserves identity", entry().identity == first_request.entry.identity)
  check("repeated resume loads once", _G.resume_loads == 1 and _G.resume_calls == 1 and #prompts == 1)
end

if arg and (arg[1] == "define" or arg[1] == "resume") then
  worker(arg[1], arg[2])
  return
end

it("resumes an acknowledged session tool after SIGKILL in a fresh Neovim", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local function start(phase, done)
    return vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-l", script, phase, dir }, {
      cwd = dir, text = true, env = { HOME = dir, XDG_CONFIG_HOME = dir .. "/config", XDG_DATA_HOME = dir .. "/data",
        XDG_CACHE_HOME = dir .. "/cache", XDG_STATE_HOME = dir .. "/state" },
    }, done)
  end
  local finished
  local child = start("define", function(r) finished = r end)
  local ok, err = xpcall(function()
    local ready = vim.wait(10000, function() return vim.uv.fs_stat(dir .. "/ack") ~= nil or finished ~= nil end)
    assert(ready and not finished, finished and finished.stderr or "definition worker timed out")
    child:kill(9)
    local killed = child:wait(5000)
    check("worker received SIGKILL", killed.signal == 9)
    local resumed = start("resume"):wait(10000)
    assert(resumed.code == 0, resumed.stderr .. resumed.stdout)
  end, debug.traceback)
  if not child:is_closing() then child:kill(9); child:wait() end
  vim.fn.delete(dir, "rf")
  assert(ok, err)
end)
