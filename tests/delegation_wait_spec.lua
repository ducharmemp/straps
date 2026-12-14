local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
dofile(root .. "/tests/helpers/route_stub.lua").install()
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
vim.env.XDG_DATA_HOME = vim.fn.tempname()
local straps = require("straps").setup({})
straps.config.session_dir = vim.fn.tempname()
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
local delegation = require("straps.delegation")

local function define(name, source)
  registry.define({ name = name, kind = name:match("^[^.]+"), doc = "delegation.wait fixture", source = source }, { scope = "global" })
end
define("hook.confirm", "return function() return true end")
define("fn.provider", "return function(req, ctx) return _G.dw_provider(ctx) end")
registry.define({ name = "tool.dw_probe", kind = "tool", capability = "read", doc = "delegation.wait fixture",
  source = "return function(input, ctx) return _G.dw_tool(input, ctx) end" }, { scope = "global" })

local turns, notices = {}, {}
local original_notify = vim.notify

local function reply(ctx, text)
  ctx.await(function(resolve) vim.schedule(function() ctx.emit({ type = "text_delta", text = text }); resolve() end) end)
  return { content = { { type = "text", text = text } }, stop_reason = "end_turn" }
end

_G.dw_provider = function(ctx)
  if vim.b[ctx.bufnr].straps_parent then
    local text = table.concat(vim.api.nvim_buf_get_lines(ctx.bufnr, 0, -1, false), "\n")
    if text:find("HANG_FOREVER", 1, true) then
      ctx.await(function(resolve) ctx.on_cancel(resolve) end)
    else
      ctx.await(function(resolve) vim.defer_fn(resolve, 30) end)
    end
    return reply(ctx, "child done")
  end
  local turn = table.remove(turns, 1)
  if turn then return { content = turn, stop_reason = "tool_use" } end
  return reply(ctx, "parent done")
end

local function run(tool)
  _G.dw_tool = tool
  turns = { { { type = "tool_use", id = "probe", name = "dw_probe", input = vim.empty_dict() } } }
  local parent = state.new_session()
  state.append_text(parent, "probe")
  loop.start(parent)
  return parent
end

local function wait_done(parent)
  assert(vim.wait(10000, function() return not loop.running(parent) end, 10), "run did not finish")
end

local function spawn(ctx, task, extra)
  local out = tostring(registry.call("tool.spawn", vim.tbl_extend("force", { task = task, readonly = true }, extra or {}), ctx))
  return assert(tonumber(out:match("subagent started — buffer (%d+)")), out)
end

before_each(function()
  notices = {}
  vim.notify = function(msg, ...)
    notices[#notices + 1] = tostring(msg)
    return original_notify(msg, ...)
  end
end)

after_each(function() vim.notify = original_notify end)

it("ignore_messages waits past a queued steering entry and returns on the child's timeout", function()
  local res
  local parent = run(function(_, ctx)
    local child = spawn(ctx, "HANG_FOREVER", { timeout_ms = 400 })
    vim.defer_fn(function() loop.steer(ctx.bufnr, "a note", { quiet = true }) end, 50)
    res = delegation.wait(ctx, { child }, { ignore_messages = true })
    return "ok"
  end)
  wait_done(parent)
  assert.is_false(res.early)
  assert.equals("timed out (stopped)", res.children[1].status)
end)

it("returns early on a queued steering entry without ignore_messages", function()
  local res
  local parent = run(function(_, ctx)
    local child = spawn(ctx, "HANG_FOREVER", { timeout_ms = 2000 })
    vim.defer_fn(function() loop.steer(ctx.bufnr, "a note", { quiet = true }) end, 50)
    res = delegation.wait(ctx, { child }, {})
    loop.stop(child)
    return "ok"
  end)
  wait_done(parent)
  assert.is_true(res.early)
  assert.equals("still running", res.children[1].status)
end)

it("leaves no cancel handler after a finished wait, so a later stop does not stop the finished child", function()
  local fired, first_status = 0, nil
  local parent = run(function(_, ctx)
    ctx.run_parallel({
      function(c)
        local on_cancel = c.on_cancel
        c.on_cancel = function(fn, keep)
          if not keep then return on_cancel(fn) end
          return on_cancel(function() fired = fired + 1; fn() end, keep)
        end
        local child = spawn(c, "quick")
        first_status = delegation.wait(c, { child }).children[1].status
      end,
      function(c)
        local child = spawn(c, "HANG_FOREVER")
        delegation.wait(c, { child })
      end,
    })
    return "ok"
  end)
  assert(vim.wait(5000, function() return first_status ~= nil end, 10), "first wait did not return")
  loop.stop(parent)
  wait_done(parent)
  assert.equals("finished", first_status)
  assert.equals(0, fired)
  for _, n in ipairs(notices) do assert.falsy(n:find("no active run", 1, true), n) end
end)

it("stops only children still running when the run is cancelled mid-wait", function()
  local quick_done
  local parent = run(function(_, ctx)
    local quick = spawn(ctx, "quick")
    local hung = spawn(ctx, "HANG_FOREVER")
    quick_done = function() return not loop.running(quick) end
    delegation.wait(ctx, { quick, hung })
    return "ok"
  end)
  assert(vim.wait(5000, function() return quick_done and quick_done() end, 10), "quick child did not finish")
  loop.stop(parent)
  wait_done(parent)
  for _, n in ipairs(notices) do assert.falsy(n:find("no active run", 1, true), n) end
end)

it("returns a status per child on an already-cancelled run without raising", function()
  local res, err
  local parent = run(function(_, ctx)
    local quick = spawn(ctx, "quick")
    local hung = spawn(ctx, "HANG_FOREVER")
    loop.stop(ctx.bufnr)
    local ok
    ok, res = pcall(delegation.wait, ctx, { quick, hung })
    if not ok then err, res = res, nil end
    return "ok"
  end)
  wait_done(parent)
  assert.is_nil(err)
  assert.equals(2, #res.children)
  assert.equals("finished", res.children[1].status)
  assert.equals("finished", res.children[2].status)
end)
