vim.opt.rtp:prepend(vim.fn.getcwd())
local api = vim.api
local registry = require("straps.registry")
require("straps").config.session_dir = vim.fn.tempname()
package.loaded["straps.loop"] = nil
local loop = require("straps.loop")
local operation
loop.install_context_operations(function(start) operation = start end)
require("straps.tools").register()
require("straps.editor").register()
require("straps.provider").register()

describe("private attachment paths in findings", function()
  local root, old, path
  before_each(function()
    old, root = vim.env.XDG_DATA_HOME, vim.fn.tempname()
    vim.env.XDG_DATA_HOME = root
    local dir = vim.fn.stdpath("data") .. "/straps/attachments/session"
    vim.fn.mkdir(dir, "p")
    path = dir .. "/blob"
    vim.fn.writefile({ "private snapshot" }, path)
    vim.fn.setqflist({}, " ", { items = { { filename = path, lnum = 1 } } })
  end)

  after_each(function()
    vim.fn.setqflist({}, " ", { items = {} })
    vim.env.XDG_DATA_HOME = old
    vim.fn.delete(root, "rf")
  end)

  it("refuses an explicit symlink to a snapshot", function()
    local link = root .. "/link"
    vim.uv.fs_symlink(path, link)
    assert.has_error(function()
      registry.call("tool.read_findings", { locations = { link .. ":1" } }, { bufnr = 0 })
    end, "read_findings: private attachment store")
  end)

  it("refuses a snapshot from the current list", function()
    assert.has_error(function() registry.call("tool.read_findings", {}, { bufnr = 0 }) end, "read_findings: private attachment store")
  end)

  it("refuses to load snapshots for finding diagnostics", function()
    assert.has_error(function()
      registry.call("tool.set_findings", { items = { { path = path, line = 1 } }, open = false }, { bufnr = 0 })
    end, "set_findings: private attachment store")
  end)

  it("refuses to replace text in snapshots in the current list", function()
    assert.has_error(function()
      registry.call("tool.bulk_replace", { pattern = "private", replacement = "changed" }, { bufnr = 0 })
    end, "bulk_replace: private attachment store")
  end)
end)

it("cancels a context worker after the preceding handler unregisters itself", function()
  local count = 0
  operation(api.nvim_create_buf(false, true), function(ctx)
    local remove
    remove = ctx.on_cancel(function() remove() end, true)
    ctx.on_cancel(function() count = count + 1 end)
    ctx.await(function() end)
  end)
  api.nvim_exec_autocmds("VimLeavePre", { group = "straps_loop_exit" })
  assert.equals(1, count)
end)

it("cancels a provider worker after the preceding handler unregisters itself", function()
  _G.exit_count = 0
  registry.define({ name = "fn.provider", kind = "fn", source = [==[
return function(_, ctx)
  local remove
  remove = ctx.on_cancel(function() remove() end, true)
  ctx.on_cancel(function() _G.exit_count = _G.exit_count + 1 end)
  ctx.await(function() end)
end
]==] })
  local state = require("straps.state")
  local buf = state.new_session()
  state.append_text(buf, "exit")
  loop.start(buf)
  api.nvim_exec_autocmds("VimLeavePre", { group = "straps_loop_exit" })
  assert.equals(1, _G.exit_count)
end)
