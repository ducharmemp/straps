local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
vim.fn.mkdir(vim.env.XDG_CONFIG_HOME, "p")
local straps = require("straps").setup({})
straps.config.session_dir = vim.fn.tempname()
local registry = require("straps.registry")
local state = require("straps.state")
local pipeline = require("straps.pipeline")
local defaults = vim.deepcopy(pipeline.limits)
local work = vim.fn.tempname()
vim.fn.mkdir(work, "p")

local function await(fn)
  local result, done = nil, false
  fn(function(r) result, done = r, true end)
  vim.wait(20000, function() return done end, 5)
  return result
end

local function session()
  local buf = state.new_session()
  return buf, { bufnr = buf, await = await }
end

local function call(name, input, ctx)
  local out = registry.call("tool." .. name, input, ctx)
  if type(out) == "string" then return vim.json.decode((out:match("^[^\n]*"))) end
  return out
end

local function by_id(list)
  local out = {}
  for _, entry in ipairs(list.handles) do out[entry.handle] = entry end
  return out
end

registry.define({ name = "hook.confirm", kind = "hook", source = [[return function(name, _, ctx)
  if name == _G.hs_wait then
    _G.hs_waiting = true
    ctx.await(function() end)
  end
  return true
end]] })
registry.define({ name = "tool.hs_text", kind = "tool", capability = "read",
  input_schema = { type = "object", properties = { content = { type = "string" } } },
  source = "return function(input) if input.content == 'fail' then error('SENTINEL', 0) end return 'SENTINEL' end" })

before_each(function()
  for key, value in pairs(defaults) do pipeline.limits[key] = value end
end)

describe("handles", function()
  it("lists nothing for a session without handles", function()
    local _, ctx = session()
    assert.same({ handles = {}, bytes = 0, bytes_limit = defaults.session_bytes, count = 0, count_limit = defaults.handles }, call("handles", {}, ctx))
  end)

  it("names the source, the streams and the size of each handle in order", function()
    local _, ctx = session()
    local path = work .. "/file.txt"
    vim.fn.writefile({ "abc" }, path)
    for i = 1, 9 do call("capture", { command = "printf " .. i, name = "z" }, ctx) end
    call("capture", { buffer = path }, ctx)
    call("tee", { tool = "hs_text" }, ctx)
    call("peek", { command = "printf out; printf error >&2", name = "a" }, ctx)
    call("pipe", { from = "z:1", to = "hs_text", field = "content" }, ctx)
    local list = call("handles", {}, ctx)
    local order = {}
    for i, entry in ipairs(list.handles) do order[i] = entry.handle end
    assert.same({ "z:1", "z:2", "z:3", "z:4", "z:5", "z:6", "z:7", "z:8", "z:9", "capture:10", "tee:11", "a:12", "pipe:13" }, order)
    assert.same({ handle = "z:9", source = "printf 9", temporary = false, stdout_bytes = 1, stderr_bytes = 0 }, list.handles[9])
    assert.same({ handle = "capture:10", source = path, temporary = false, content_bytes = 4 }, list.handles[10])
    assert.same({ handle = "tee:11", source = "hs_text result", temporary = false, result_bytes = 8 }, list.handles[11])
    assert.same({ handle = "a:12", source = "printf out; printf error >&2", temporary = false, stdout_bytes = 3, stderr_bytes = 5 }, list.handles[12])
    assert.same({ handle = "pipe:13", source = "hs_text result", temporary = true, result_bytes = 8 }, list.handles[13])
    assert.same({ 13, 9 + 4 + 8 + 8 + 8 }, { list.count, list.bytes })
    assert.is_nil(vim.json.encode(list):find("SENTINEL", 1, true))
  end)

  it("names what made the pipe:N handle", function()
    local _, ctx = session()
    local function temporary()
      for _, entry in ipairs(call("handles", {}, ctx).handles) do if entry.temporary then return entry.source end end
    end
    call("tee", { command = "printf x", to = { { tool = "hs_text", field = "content" } } }, ctx)
    assert.equal("tee destination results", temporary())
    for tool, input in pairs({
      capture = { command = "(exit 1)" },
      pipe = { command = "printf fail", to = "hs_text", field = "content" },
      tee = { tool = "hs_text", args = { content = "fail" } },
      peek = { tool = "hs_text", args = { content = "fail" } },
    }) do
      assert.is_false((pcall(call, tool, input, ctx)))
      assert.equal(tool .. " diagnostics", temporary())
    end
  end)

  it("keeps the source of a converted pipe:N handle", function()
    local _, ctx = session()
    pcall(call, "capture", { command = "echo x; (exit 1)" }, ctx)
    local kept = call("tee", { from = "pipe:1" }, ctx).handle
    local entry = by_id(call("handles", {}, ctx))[kept]
    assert.same({ "capture diagnostics", false }, { entry.source, entry.temporary })
  end)

  it("cuts a long command between characters", function()
    local _, ctx = session()
    local id = call("capture", { command = ": " .. ("é"):rep(300) }, ctx).handle
    assert.equal(": " .. ("é"):rep(99), by_id(call("handles", {}, ctx))[id].source)
    id = call("capture", { command = ":  " .. ("é"):rep(300) }, ctx).handle
    assert.equal(":  " .. ("é"):rep(98), by_id(call("handles", {}, ctx))[id].source)
  end)

  it("lists only the handles of its own session and forgets released ones", function()
    local _, ctx = session()
    local _, other = session()
    call("capture", { command = "printf x" }, ctx)
    assert.equal(0, call("handles", {}, other).count)
    call("capture", { release = "all" }, ctx)
    assert.equal(0, call("handles", {}, ctx).count)
  end)

  it("needs a session and cannot be a stage of another tool", function()
    local _, ctx = session()
    assert.is_false((pcall(require("straps.handles").list, {})))
    for _, input in ipairs({ { "capture", { tool = "handles" } }, { "tee", { tool = "handles" } }, { "peek", { tool = "handles" } },
      { "pipe", { command = "printf x", to = "handles", field = "a" } } }) do
      local ok, out = pcall(call, input[1], input[2], ctx)
      assert.is_false(ok)
      assert.truthy(out:find("cannot be capture, pipe, tee, peek, handles or diff", 1, true), out)
    end
  end)
end)

describe("reserved quota", function()
  it("cannot be used by another result until it is returned", function()
    local buf, ctx = session()
    local handles = require("straps.handles")
    local s = handles.store(buf)
    pipeline.limits.session_bytes = 10
    local cap, free = handles.reserve(s, ctx)
    assert.equal(10, cap)
    local id, why = handles.publish(s, "x", { result = "abc" }, { source = "t" })
    assert.is_nil(id)
    assert(why:find("quota", 1, true), why)
    free()
    assert.equal("x:1", (handles.publish(s, "x", { result = "abc" }, { source = "t" })))
  end)
end)

describe("a cancelled run", function()
  local loop = require("straps.loop")
  registry.define({ name = "tool.hs_parallel", kind = "tool", capability = "read", input_schema = { type = "object" },
    source = "return function(_, ctx) return _G.hs_parallel(ctx) end" })

  local function converse(body)
    _G.hs_parallel, _G.hs_turn = body, 0
    registry.define({ name = "fn.provider", kind = "fn", source = [[return function()
      _G.hs_turn = _G.hs_turn + 1
      if _G.hs_turn > 1 then return { stop_reason = "end_turn", content = { { type = "text", text = "done" } } } end
      return { stop_reason = "tool_use", content = { { type = "tool_use", id = "p", name = "hs_parallel", input = vim.empty_dict() } } }
    end]] })
    local buf = state.new_session()
    state.append_text(buf, "go")
    loop.start(buf)
    return buf
  end

  local function ended(buf) assert(vim.wait(20000, function() return not loop.running(buf) end, 10), "the run did not end") end

  local function big(seed)
    math.randomseed(seed)
    local lines = {}
    for i = 1, 200000 do lines[i] = math.random(20) end
    local path = work .. "/big" .. seed
    vim.fn.writefile(vim.tbl_map(tostring, lines), path)
    return { buffer = path }
  end

  local inputs = {
    capture = function() return { command = "sleep 20" } end,
    pipe = function() return { command = "sleep 20", to = "hs_text", field = "content" } end,
    tee = function() return { command = "sleep 20" } end,
    peek = function() return { command = "sleep 20" } end,
    diff = function() return { a = big(1), b = big(2) } end,
  }
  for tool, make in pairs(inputs) do
    it("returns the quota that a parallel " .. tool .. " reserved", function()
      local input = make()
      local buf = converse(function(ctx)
        ctx.run_parallel({ function(child) return registry.call("tool." .. tool, input, child) end })
        return "ok"
      end)
      assert(vim.wait(20000, function() return pipeline.usage(buf).reserved > 0 end, 2), "nothing was reserved")
      loop.stop(buf)
      ended(buf)
      assert.same({ bytes = 0, handles = 0, reserved = 0 }, pipeline.usage(buf))
    end)
  end

  it("returns the quota of a direct call once", function()
    local buf = converse(function(ctx) return registry.call("tool.capture", { command = "sleep 20" }, ctx) end)
    assert(vim.wait(20000, function() return pipeline.usage(buf).reserved > 0 end, 2), "nothing was reserved")
    loop.stop(buf)
    ended(buf)
    assert.same({ bytes = 0, handles = 0, reserved = 0 }, pipeline.usage(buf))
  end)

  it("no longer reaches a call that has finished", function()
    local _, ctx = session()
    local registered, forgotten = 0, 0
    ctx.on_cancel = function(_, keep)
      if not keep then return end
      registered = registered + 1
      return function() forgotten = forgotten + 1 end
    end
    call("capture", { command = "printf x" }, ctx)
    assert.same({ 1, 1 }, { registered, forgotten })
    call("pipe", { command = "seq 1000", to = "hs_edit", field = "content" }, ctx)
    assert.same({ 3, 3 }, { registered, forgotten })
  end)

  registry.define({ name = "tool.hs_edit", kind = "tool", capability = "edit",
    input_schema = { type = "object", properties = { content = { type = "string" } } }, source = "return function() return 'x' end" })
  for label, start in pairs({
    parallel = function(ctx, body) ctx.run_parallel({ body }) end,
    direct = function(ctx, body) body(ctx) end,
  }) do
    it("closes the full input that a " .. label .. " call shows for a confirmation", function()
      local function shown()
        return vim.tbl_filter(function(win) return vim.wo[win].winbar:find("full input for hs_edit", 1, true) ~= nil end, vim.api.nvim_list_wins())
      end
      _G.hs_wait, _G.hs_waiting = "hs_edit", false
      local buf = converse(function(ctx)
        start(ctx, function(c) return registry.call("tool.pipe", { command = "seq 1000", to = "hs_edit", field = "content" }, c) end)
        return "ok"
      end)
      assert(vim.wait(20000, function() return _G.hs_waiting end, 5), "no confirmation started")
      _G.hs_wait = nil
      local windows = shown()
      assert.equal(1, #windows)
      local view = vim.api.nvim_win_get_buf(windows[1])
      loop.stop(buf)
      ended(buf)
      assert.equal(0, #shown())
      assert.is_false(vim.api.nvim_buf_is_valid(view))
    end)
  end

  it("does not return the quota of a finished call a second time", function()
    local after
    local buf = converse(function(ctx)
      ctx.run_parallel({ function(child) return registry.call("tool.capture", { command = "printf x" }, child) end })
      after = pipeline.usage(ctx.bufnr)
      ctx.await(function(resolve) ctx.on_cancel(resolve) end)
      return "ok"
    end)
    assert(vim.wait(20000, function() return after ~= nil end, 5))
    loop.stop(buf)
    ended(buf)
    assert.same({ bytes = 1, handles = 1, reserved = 0 }, after)
    assert.same(after, pipeline.usage(buf))
  end)
end)
