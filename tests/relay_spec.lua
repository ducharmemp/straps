local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
dofile(root .. "/tests/helpers/route_stub.lua").install()
require("straps").setup({ session_dir = vim.fn.tempname(), terminal_status = false, permission_review = "modal" })
local relay = require("straps.relay")
local registry = require("straps.registry")
local review = require("straps.permission_review")
local questions = require("straps.questions")
local buf = vim.api.nvim_get_current_buf()
vim.b[buf].straps_session = true
local function exercise()
  local spec, remote, closed, handlers, resume, stopped, result
  local ctx = {
    bufnr = buf,
    cancelled = function() return stopped end,
    on_cancel = function(fn) handlers[#handlers + 1] = fn end,
    await = function(start)
      local thread = coroutine.running()
      start(function(...)
        assert(not resume, "resolved twice")
        local args = { n = select("#", ...), ... }
        resume = function() return coroutine.resume(thread, unpack(args, 1, args.n)) end
      end)
      return coroutine.yield()
    end,
  }
  local function begin(fn)
    handlers, closed, stopped, remote, resume, result = {}, {}, false, nil, nil, nil
    assert(coroutine.resume(coroutine.create(function() result = fn() end)))
    assert(remote, "missing phone prompt")
  end
  relay.set({ active = function() return true end, prompt = function(target, request, answer)
    spec, remote = request, answer
    return function(value) closed[#closed + 1] = value end
  end })
  local stdin = string.rep("x", 8000) .. "END"
  local function permission()
    return registry.call("hook.confirm", "bash", { command = "true", stdin = stdin }, ctx)
  end
  begin(permission)
  assert(spec.kind == "permission" and not spec.free)
  assert(spec.text:find(stdin, 1, true))
  assert(not remote(0) and not remote(1, "yes") and not remote(nil, "yes"))
  assert(remote(1))
  assert(not remote(2))
  assert(resume())
  assert(result == true and #review.entries() == 0)
  assert(#closed == 1 and closed[1] == spec.choices[1])
  begin(permission)
  review.entries()[1].done(2)
  assert(not remote(1))
  assert(resume())
  assert(result == false and #closed == 1)
  begin(permission)
  stopped = true
  for _, cancel in ipairs(handlers) do cancel() end
  assert(not remote(3))
  assert(resume())
  assert(#review.entries() == 0 and closed[1] == "cancelled")
  begin(permission)
  assert(remote(3))
  stopped = true
  assert(resume())
  assert(not registry.granted(buf)[registry.tool_grant_key("bash")])
  begin(function() return registry.call("hook.confirm", "write_file", { path = vim.fn.tempname(), content = stdin }, ctx) end)
  assert(require("straps.workbench").pending(buf))
  assert(remote(2))
  assert(resume())
  assert(not require("straps.workbench").pending(buf))
  begin(function() return questions.ask({ question = "why?" }, ctx) end)
  assert(spec.kind == "question" and spec.free)
  assert(not remote(1) and not remote(nil, ""))
  assert(remote(nil, "because"))
  assert(resume())
  assert(result == "user answered: because")
  begin(function()
    return questions.ask({ question = "which?", content = "body", options = { "one", { label = "two", preview = "full preview" } } }, ctx)
  end)
  assert(spec.text:find("body", 1, true) and spec.text:find("full preview", 1, true))
  assert(remote(2))
  assert(resume())
  assert(result == "user chose option 2: two")
  relay.set(nil)
  assert(require("straps.dock").confirm(ctx, function() return 2 end) == 2)
end

if it then it("resolves permissions and questions once across editor and phone", exercise) else exercise() end
