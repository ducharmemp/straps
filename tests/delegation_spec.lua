local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local dir = vim.fn.tempname()
vim.env.XDG_CONFIG_HOME = dir
local config = require("straps").setup({ provider = "anthropic", session_dir = dir }).config
local registry = require("straps.registry")
local loop, state, dock = require("straps.loop"), require("straps.state"), require("straps.dock")
local original_start, original_confirm = loop.start, dock.confirm
local parent, ctx, started, reviews, answer
local function define(name, source, buf)
  registry.define({ name = name, kind = name:match("^[^.]+"), source = source }, { scope = buf })
end
local function gate(name, input, context)
  return registry.gate_tool(name, input, context or ctx, { confirm = function(...)
    local allowed, reason = registry.call("hook.confirm", ...)
    return allowed, reason, allowed and nil or "hook"
  end })
end
local function spawn(input, context)
  local ok, why, run = gate("spawn", vim.tbl_extend("force", { task = "local fixture" }, input or {}), context)
  assert.is_true(ok, why)
  local ran, result = run(context or ctx)
  assert.is_true(ran, result)
  return started[#started]
end
before_each(function()
  parent = state.new_session()
  ctx = { bufnr = parent, cancelled = function() return false end }
  config.openai_base_url = "https://first.invalid"
  started, reviews, answer = {}, {}, function() return 1 end
  loop.start = function(child) started[#started + 1] = child end
  dock.confirm = function(_, _, spec)
    if spec.name == "spawn" then return 2 end
    assert.equals("spawn provider disclosure", spec.name)
    reviews[#reviews + 1] = spec.target
    return answer()
  end
end)
after_each(function()
  dock.confirm, loop.start = original_confirm, original_start
  for _, child in ipairs(started) do vim.api.nvim_buf_delete(child, { force = true }) end
  vim.api.nvim_buf_delete(parent, { force = true })
end)
teardown(function() vim.fn.delete(dir, "rf") end)

it("skips stock confirmation without granting the child extra permissions", function()
  local child = spawn({ readonly = true, model = "different-model" })
  assert.same({}, reviews)
  assert.is_false(gate("spawn", { task = "blocked" }, { bufnr = child }))
  local msg_allowed, _, message = gate("send_message", { to = "parent", text = "status" }, { bufnr = child })
  assert.is_true(msg_allowed)
  assert.is_true(message({ bufnr = child }))
  local wait_allowed = gate("spawn_wait", { buffers = { child } })
  assert.is_true(wait_allowed)
  assert.is_false(gate("spawn_wait", { buffers = { parent } }))
end)

it("does not exempt a byte-for-byte tool redefinition or bypass a custom veto", function()
  local builtin = registry.get("tool.spawn")
  registry.define(builtin, { scope = parent })
  local ok = gate("spawn", { task = "replacement" })
  assert.is_false(ok)
  assert.equals(0, #started)
  registry.remove("tool.spawn", { scope = parent })
  define("hook.confirm", 'return function() return false, "custom veto" end', parent)
  local accepted, why = gate("spawn", { task = "veto", provider = "openai" })
  assert.is_false(accepted)
  assert.matches("custom veto", why, 1, true)
  assert.same({}, reviews)
end)

it("scopes route approval to one parent and a resolved endpoint", function()
  spawn({ provider = "openai" })
  spawn({ provider = "openai", model = "different-model" })
  assert.equals(1, #reviews)
  local peer = state.new_session()
  spawn({ provider = "openai" }, { bufnr = peer })
  vim.api.nvim_buf_delete(peer, { force = true })
  assert.equals(2, #reviews)
  config.openai_base_url = "https://second.invalid"
  spawn({ provider = "openai" })
  assert.equals(3, #reviews)
  assert.matches("second.invalid", reviews[3], 1, true)
end)

it("invalidates a route changed during approval, then denies stale or reused execution", function()
  answer = function() config.openai_base_url = "https://second.invalid"; return 1 end
  local accepted, why = gate("spawn", { task = "stale review", provider = "openai" })
  assert.is_false(accepted)
  assert.matches("delegation target changed", why, 1, true)
  config.openai_base_url = "https://first.invalid"
  answer = function() return 1 end
  local ok, reason, run = gate("spawn", { task = "stale execution", provider = "openai" })
  assert.is_true(ok, reason)
  assert.equals(2, #reviews)
  config.openai_base_url = "https://third.invalid"
  assert.is_false(run(ctx))
  config.openai_base_url = "https://first.invalid"
  assert.has_error(function() run(ctx) end, "straps.registry: gate result already used")
  assert.same({}, started)
end)

describe("when the directory changes during route approval", function()
  local home, other, gate_win
  before_each(function()
    home, other = vim.fn.getcwd(), vim.fn.resolve(vim.fn.tempname())
    vim.fn.mkdir(other, "p")
    vim.cmd("tabnew")
    gate_win = vim.api.nvim_get_current_win()
  end)
  after_each(function()
    vim.cmd("silent! tabonly!")
    vim.cmd("silent! only!")
    vim.cmd("cd " .. vim.fn.fnameescape(home))
    vim.fn.delete(other, "rf")
  end)
  local function gate_after(change)
    answer = function() change(); return 1 end
    return gate("spawn", { task = "directory", provider = "openai" })
  end
  local function lcd() vim.cmd("lcd " .. vim.fn.fnameescape(other)) end

  it("accepts the answer from a tab in another directory and refuses to execute there", function()
    local accepted, why, run = gate_after(function()
      vim.cmd("tabnew")
      vim.cmd("tcd " .. vim.fn.fnameescape(other))
    end)
    assert.is_true(accepted, why)
    assert.same({ false, "execution directory changed" }, { run(ctx) })
    assert.same({}, started)
  end)

  it("refuses the answer when the gate window's own directory changed", function()
    local accepted, why = gate_after(function() vim.api.nvim_win_call(gate_win, lcd) end)
    assert.is_false(accepted)
    assert.equals("execution directory changed", why)
  end)

  for _, case in ipairs({ { "accepts", "keeps", true }, { "refuses", "changes", false } }) do
    it(case[1] .. " the answer when the gate window closed and the current window " .. case[2] .. " its directory", function()
      local accepted = gate_after(function()
        vim.cmd("split")
        vim.api.nvim_win_close(gate_win, true)
        if not case[3] then lcd() end
      end)
      assert.equals(case[3], accepted)
    end)
  end
end)

it("does not persist approval for a denied or cancelled call", function()
  answer = function() return 2 end
  assert.is_false(gate("spawn", { task = "denied", provider = "openai" }))
  local cancelled = false
  ctx.cancelled = function() return cancelled end
  answer = function() cancelled = true; return 1 end
  assert.is_false(gate("spawn", { task = "cancelled", provider = "openai" }))
  assert.same({}, started)
  cancelled = false
  answer = function() return 1 end
  spawn({ provider = "openai" })
  assert.equals(3, #reviews)
end)

it("refuses dispatch once a child's approved provider route changes", function()
  local child = spawn({ provider = "openai" })
  local delegation = require("straps.delegation")
  local childctx = { bufnr = child }
  assert.is_true(delegation.check_provider(childctx))
  assert.is_false(delegation.check_provider(childctx, { "curl", "-sS", "-g", "--no-buffer", "-X", "POST", "https://wrong.invalid" }))
  config.openai_base_url = "https://second.invalid"
  assert.has_error(function() registry.call("fn.provider", { messages = {} }, childctx) end,
    "spawn: child provider route changed")
end)

it("refuses opaque provider routes without displaying a misleading destination", function()
  define("fn.provider", 'return function() error("opaque provider ran") end', parent)
  local ok, why = gate("spawn", { task = "needs resolved route" })
  assert.is_false(ok)
  assert.equals("spawn: provider route unavailable", why)
  assert.same({}, started)
  assert.same({}, reviews)
end)

it("compares the resolved parent recipient before delivering", function()
  local child = spawn({ readonly = true })
  local childctx = { bufnr = child }
  local ok, why, run = gate("send_message", { to = "parent", text = "status" }, childctx)
  assert.is_true(ok, why)
  vim.b[child].straps_parent = child
  assert.is_false(run(childctx))
end)
