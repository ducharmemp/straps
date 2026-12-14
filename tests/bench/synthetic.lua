local list = {}

local BUSY = "local function busy(ms) local t = vim.uv.hrtime() while vim.uv.hrtime() - t < ms * 1e6 do end end\n"

local function tool_case(name, body, extra)
  local spec = {
    name = name, tool = "bench_" .. name, class = "constant",
    setup = function()
      require("straps.registry").define({ name = "tool.bench_" .. name, kind = "tool", doc = "bench", capability = "read",
        source = BUSY .. "return function(input, ctx)\n" .. body .. "\nreturn 'done'\nend" }, { scope = "global" })
    end,
    input = function(env) return { n = env.n } end,
  }
  for k, v in pairs(extra or {}) do spec[k] = v end
  list[#list + 1] = spec
end

tool_case("busy50", "busy(50)")
tool_case("system_wait", "vim.system({ 'sleep', '0.2' }):wait()")
tool_case("vim_wait", "vim.wait(200)")
tool_case("wait_loop", "for _ = 1, 50 do vim.wait(6) end")
tool_case("sleep_cmd", "vim.cmd('sleep 200m')")
tool_case("fn_wait", "vim.fn.wait(200, '0')")
tool_case("paced", "for _ = 1, 40 do busy(5) ctx.await(function(r) vim.defer_fn(r, 0) end) end")
tool_case("paced140", "for _ = 1, 4 do busy(140) ctx.await(function(r) vim.defer_fn(r, 0) end) end")
tool_case("after_turn", "vim.defer_fn(function() busy(60) end, 30)")
tool_case("denied", "busy(200)", {
  setup = function()
    local registry = require("straps.registry")
    registry.define({ name = "tool.bench_denied", kind = "tool", doc = "bench", capability = "exec",
      source = BUSY .. "return function() busy(200) return 'done' end" }, { scope = "global" })
    registry.define({ name = "hook.confirm", kind = "hook", doc = "bench", source = "return function() return false, 'no' end" },
      { scope = "global" })
  end,
})
tool_case("linear", "busy(input.n * 0.05)", { n = 400 })
tool_case("constant_plus_linear", "busy(60 + input.n * 0.04)", { n = 400 })
tool_case("linear_ok", "busy(input.n * 0.01)", { n = 400, class = "linear" })
tool_case("quadratic", "busy(input.n * input.n * 0.00004)", { n = 400, class = "linear" })
tool_case("flat", "busy(5)", { n = 400 })

local by_name = {}
for _, c in ipairs(list) do by_name[c.name] = c end
return { list = list, by_name = by_name, exempt = {} }
