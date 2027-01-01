local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
require("straps").config.session_dir = vim.fn.tempname()
local registry = require("straps.registry")
require("straps.tools").register()
local process_group = require("straps.process_group")

local function context(buf)
  return { bufnr = buf, on_cancel = function() return function() end end, await = function(start)
    local result
    start(function(...) result = result or { ... } end)
    assert(vim.wait(15000, function() return result ~= nil end, 5), "the tool never returned")
    return unpack(result)
  end }
end

local function pipeline(command, ctx)
  return require("straps.pipeline").run_command(command, nil, ctx, { cap = 1000, timeout_ms = 5000, tool = "capture" })
end

local launchers = { pipeline = pipeline }
for _, tool in ipairs({ "bash", "run_quickfix", "run_in_terminal" }) do
  launchers[tool] = function(command, ctx) return registry.call("tool." .. tool, { command = command, timeout_ms = 5000, errorformat = "%m" }, ctx) end
end

for name, launch in pairs(launchers) do
  it(name .. " lists its process with its session while it runs", function()
    local buf = vim.api.nvim_create_buf(false, true)
    local path, during = vim.fn.tempname(), nil
    local timer = vim.uv.new_timer()
    timer:start(20, 20, function()
      local roots = process_group.roots()
      local file = io.open(path)
      if file then
        local pid = tonumber(file:read("*l"))
        file:close()
        if pid and not during then during = { roots = roots, pid = pid } end
      end
    end)
    launch(("echo $$ > %s; sleep 0.5"):format(path), context(buf))
    timer:stop()
    timer:close()
    assert.same({ { pid = during.pid, bufnr = buf } }, during.roots)
    assert.is_true(vim.wait(1000, function() return #process_group.roots() == 0 end, 5))
  end)
end

it("reports each change outside the exit callback", function()
  local calls, fast = 0, false
  process_group.on_roots_changed(function() calls, fast = calls + 1, fast or vim.in_fast_event() end)
  launchers.bash("true", context(vim.api.nvim_create_buf(false, true)))
  assert.is_true(vim.wait(1000, function() return calls == 2 end, 5))
  process_group.on_roots_changed(nil)
  assert.is_false(fast)
end)

it("lists no process for buffer 0", function()
  local group = process_group.track(vim.fn.getpid(), function() return false end, function() end, 0)
  assert.same({}, process_group.roots())
  group.close()
end)

it("returns the result when the listener raises", function()
  local calls = 0
  vim.v.errmsg = ""
  process_group.on_roots_changed(function() calls = calls + 1; error("listener failed") end)
  local out = launchers.bash("echo done", context(vim.api.nvim_create_buf(false, true)))
  assert.is_true(vim.wait(1000, function() return calls == 2 end, 5))
  process_group.on_roots_changed(nil)
  assert.truthy(out:find("done", 1, true))
  assert.equal("", vim.v.errmsg)
end)
