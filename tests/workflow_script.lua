local run = require("straps.workflow_script").run

local function context()
  local ctx = {}
  function ctx.await(start)
    local result
    start(function(...) result = { n = select("#", ...), ... } end)
    if not vim.wait(8000, function() return result ~= nil end, 5) then error("no reply from the script") end
    return unpack(result, 1, result.n)
  end
  function ctx.cancelled() return ctx.stopped == true end
  function ctx.stop() ctx.stopped = true end
  return ctx
end

local function headless(code, input)
  local lua = "lua vim.opt.rtp:prepend(vim.fn.getcwd())\n" .. code
  local cmd = { vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-n", "-c", lua, "-c", "qa!" }
  local result = vim.system(cmd, { stdin = input .. "\n" }):wait(5000)
  assert(result.code == 0 and result.stdout ~= "", result.stderr)
  return result.stdout
end

return function(describe, it, assert)
  describe("workflow script", function()
    it("rejects a repeated name before dispatching the second step", function()
      local tasks = {}
      local ok, err = pcall(run, context(), [[
        step.spawn("fix", { task = "first" })
        step.spawn("fix", { task = "second" })
      ]], {}, function(batch)
        for _, step in ipairs(batch) do tasks[#tasks + 1] = step.input.task end
        return { true }
      end)
      assert.is_false(ok)
      assert.matches("duplicate step name", err)
      assert.same({ "first" }, tasks)
    end)

    it("computes the same step key in two processes", function()
      local function key(input)
        local code = [[
          local step = { kind = "spawn", scope = {}, name = "fix", input = vim.json.decode(io.read()) }
          io.write(require("straps.workflow_journal").key(step))
        ]]
        local value = headless(code, input)
        assert.matches("^%x+$", value)
        return value
      end
      local a = key('{"task":"fix","returns":{"type":"object","properties":{}}}')
      assert.equals(a, key('{"returns":{"properties":{},"type":"object"},"task":"fix"}'))
      assert.are_not.equal(a, key('{"returns":{"properties":{},"type":"object"},"task":"read"}'))
    end)

    it("visits keys in sorted order in both processes", function()
      local source = [[
        local keys = {}
        for k in pairs(args) do keys[#keys + 1] = k end
        return keys
      ]]
      local code = [[
        local run = require("straps.workflow_script").run
        local ctx = { cancelled = function() return false end }
        local keys = run(ctx, io.read("*a"), { delta = 1, alpha = 4, gamma = 3, beta = 2 })
        io.write(vim.json.encode(keys))
      ]]
      for _ = 1, 2 do assert.same({ "alpha", "beta", "delta", "gamma" }, vim.json.decode(headless(code, source))) end
    end)

    it("omits the editor, host facilities and sources of nondeterminism", function()
      local absent = run(context(), [[
        return os == nil and math.random == nil and math.randomseed == nil and vim == nil and next == nil
          and io == nil and require == nil and load == nil and loadstring == nil and debug == nil and getfenv == nil
      ]], {})
      assert.is_true(absent)
    end)

    it("restricts tostring and string.format in the script environment", function()
      local result = run(context(), [[
        return {
          pcall(tostring, {}), pcall(tostring, pairs), pcall(string.format, "%s", {}),
          pcall(string.format, "%p", "text"), pcall(string.format, "%08p", "text"),
          pcall(string.format, "%s", pairs), string.format("%%p %s", tostring(17))
        }
      ]], {})
      assert.same({ false, false, false, false, false, false, "%p 17" }, result)
    end)

    it("keeps native string methods and leaves the host metatable alone during and after dispatch", function()
      local index, format = getmetatable("").__index, ("").format
      local result = run(context(), [[
        step.spawn("read", {})
        return ("%s"):format(pairs) == ("%s"):format(pairs) and ("%p"):format({}) ~= ""
      ]], {}, function()
        assert.equals(index, getmetatable("").__index)
        assert.equals(format, ("").format)
        return { true }
      end)
      assert.is_true(result)
      assert.equals(index, getmetatable("").__index)
      assert.equals(format, ("").format)
    end)

    it("copies nested replay replies before resuming the script", function()
      local saved = { { data = { value = "original" } } }
      local result = run(context(), [[
        local first = step.spawn("first", {})
        first.data.value = "changed"
        return step.spawn("second", {}).data.value
      ]], {}, function() return saved end)
      assert.equals("original", saved[1].data.value)
      assert.equals("original", result)
    end)

    it("isolates names, globals and libraries across runs", function()
      local source = [[
        local fresh = marker == nil and string.marker == nil and step.marker == nil
        marker, string.marker, step.marker = true, true, true
        step.spawn("same", {})
        return fresh
      ]]
      for _ = 1, 2 do assert.is_true(run(context(), source, {}, function() return { true } end)) end
    end)

    it("dispatches both writers together and returns their replies in order", function()
      local sizes = {}
      local result = run(context(), [[
        return step.each("fix", args, function(item)
          return step.spawn(item.id, { task = item.id, allow = { "edit" } })
        end)
      ]], { { id = "b" }, { id = "a" } }, function(batch)
        local replies = {}
        for i, step in ipairs(batch) do replies[i] = step.input.task or true end
        if batch[1].kind == "spawn" then sizes[#sizes + 1] = #batch end
        return replies
      end)
      assert.same({ 2 }, sizes)
      assert.same({ "b", "a" }, result)
    end)

    it("refuses a check even in a single read-only item", function()
      local checks = 0
      local ok, err = pcall(run, context(), [[
        return step.each("read", { { id = "one" } }, function()
          return step.check("verify", { tool = "test" })
        end)
      ]], {}, function(batch)
        for _, step in ipairs(batch) do if step.kind == "check" then checks = checks + 1 end end
        return { true }
      end)
      assert.is_false(ok)
      assert.matches("step%.check inside step%.each", err)
      assert.equals(0, checks)
    end)

    it("handles a scheduled stop before dispatching the first batch", function()
      local ctx, calls = context(), 0
      vim.schedule(ctx.stop)
      local ok, err = pcall(run, ctx, [[return step.spawn("first", {})]], {}, function()
        calls = calls + 1
        return { true }
      end)
      assert.is_false(ok)
      assert.matches("cancel", err)
      assert.equals(0, calls)
    end)

    it("handles a scheduled stop between batches even when dispatch replies at once", function()
      local ctx, calls = context(), {}
      local ok, err = pcall(run, ctx, [[
        step.spawn("first", {})
        return step.spawn("second", {})
      ]], {}, function(batch)
        calls[#calls + 1] = batch[1].name
        vim.schedule(ctx.stop)
        return { true }
      end)
      assert.is_false(ok)
      assert.matches("cancel", err)
      assert.same({ "first" }, calls)
    end)

    it("checks cancellation after dispatch before resuming the script", function()
      local ctx = context()
      local ok, err = pcall(run, ctx, [[
        step.spawn("first", {})
        error("script resumed")
      ]], {}, function()
        ctx.stop()
        return { true }
      end)
      assert.is_false(ok)
      assert.matches("cancel", err)
    end)
  end)
end
