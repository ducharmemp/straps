return function(describe, it, before_each, after_each, assert)
  local registry = require("straps.registry")
  local state = require("straps.state")
  local loop = require("straps.loop")
  local dock = require("straps.dock")
  local confirm, choose = dock.confirm, vim.fn.confirm
  local path, parent, pending, calls, checks, prompts
  describe("workflow fanout replay", function()
    before_each(function()
      path = vim.fn.tempname()
      vim.fn.writefile({ "original" }, path)
      calls, checks, prompts = {}, 0, {}
      dock.confirm = function() return 1 end
      vim.fn.confirm = function(text)
        prompts[#prompts + 1] = text
        return 2
      end
      parent = state.new_session()
      registry.grant(parent, "cap:lua")
      registry.grant(parent, "cap:spawn")
      _G.replay_provider = function(_, ctx)
        local b, action = ctx.bufnr
        if b == parent then
          action, pending = pending, nil
        elseif not calls[b] then
          calls[b] = vim.b[b].straps_task
          if calls[b] == "fix" then
            action = { name = "edit_file", input = { path = path, old_string = "original", new_string = "updated" } }
          end
        end
        if action then
          action.type, action.id = "tool_use", "call_" .. b
          return { content = { action }, stop_reason = "tool_use" }
        end
        return { content = { { type = "text", text = "selected" } }, stop_reason = "end_turn" }
      end
      _G.replay_verify = function()
        checks = checks + 1
        return vim.fn.readfile(path)[1]
      end
      registry.define({ name = "fn.provider", kind = "fn", source = [[return function(...) return _G.replay_provider(...) end]] })
      registry.define({ name = "tool.replay_verify", kind = "tool", capability = "read", input_schema = { type = "object" },
        source = [[return function() return _G.replay_verify() end]] })
    end)
    after_each(function()
      dock.confirm, vim.fn.confirm = confirm, choose
      _G.replay_provider, _G.replay_verify = nil, nil
      vim.fn.delete(path)
    end)
    it("reuses triage and edits after an interruption before the check", function()
      local function run(id)
        pending = { name = "workflow", input = { models = { "fixture" }, allow = { "edit" }, max_tokens = 1000,
          resume = id, args = { path = path, interrupt = not id }, source = [[
            local rows = step.fanout("triage", {from={files={args.path}}, allow={}})
            step.each("fixes", rows, function(row)
              return step.spawn(row.id, {task="fix", allow={"edit"}})
            end)
            if args.interrupt then error("interrupted before check") end
            return {rows=rows, check=step.check("verify",{tool="replay_verify"})}
          ]] } }
        state.append_text(parent, "run")
        loop.start(parent)
        assert.is_true(vim.wait(10000, function() return not loop.running(parent) end, 5))
        local reply
        for _, message in ipairs(state.parse(parent).messages) do
          for _, part in ipairs(message.content) do if part.type == "tool_result" then reply = part.content end end
        end
        return reply
      end
      local first = run()
      assert.matches("interrupted before check", first)
      local result = vim.json.decode(run(first:match("workflow ([%w_%-]+):"))).result
      assert.equals("updated", result.check.text)
      assert.equals("selected", result.rows[1].answer)
      assert.equals(2, vim.tbl_count(calls))
      assert.equals(1, checks)
      assert.equals(2, #prompts)
    end)
  end)
end
