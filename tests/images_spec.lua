local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
local images, loop, state = require("straps.images"), require("straps.loop"), require("straps.state")
local provider, registry = require("straps.provider"), require("straps.registry")
provider.register()
require("straps").config.session_dir = vim.fn.tempname()
dofile(root .. "/plugin/straps.lua")
local png = vim.base64.decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPoYPgPAAKbAYjX0i0PAAAAAElFTkSuQmCC")
local buf, done, cancelled, prompt, calls, model, guard, action, take, captured, request
local valid
images.register_command("TestImageCamera", "camera", function(_, finish, still_valid)
  done, valid = finish, still_valid
  return function() cancelled = true end
end)
local function attach() vim.cmd("TestImageCamera") end
local function finish() done(png, nil, function() return guard end, "private\nwindow\27") end
local function transcript() return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end
local function contains(text, s) return text:find(s, 1, true) ~= nil end
local confirm, input, send, destination = vim.fn.confirm, vim.ui.input, provider.send_image, provider.image_destination
registry.define({ name = "fn.provider", kind = "fn", source = [[return function() _G.png_plain = _G.png_plain + 1; return {stop_reason="end_turn",content={{type="text",text="ok"}}} end]] })
for _, case in ipairs({
  { "lowercase", "camera", function() end, "invalid PNG command" },
  { "StrapsAttachImage", "camera", function() end, "invalid PNG command" },
  { "TestImageFile", "file", function() end, "invalid PNG source name" },
  { "TestImageSource", "bad source", function() end, "invalid PNG source name" },
  { "TestImageCallback", "camera", false, "invalid PNG capture" },
  { "TestImageCamera", "camera", function() end },
}) do
  it("rejects capture command registration for " .. case[1], function()
    local ok, err = pcall(images.register_command, case[1], case[2], case[3])
    assert.is_false(ok)
    if case[4] then assert.is_truthy(tostring(err):find(case[4], 1, true)) end
  end)
end
describe("PNG submission", function()
  before_each(function()
    buf = state.new_session()
    vim.api.nvim_set_current_buf(buf)
    state.append_text(buf, "read image")
    done, cancelled, prompt, calls, model, guard, action, take, captured, request = nil, false, nil, 0, "model", true, nil, nil, nil, nil
    _G.png_plain = 0
    provider.image_destination = function() return { provider = "test", model = model, route = "route", endpoint = "endpoint" } end
    vim.fn.confirm = function(message) prompt = message; return action and action() or 2 end
    provider.send_image = function(req, _, _, claim)
      calls, take, request = calls + 1, claim, vim.json.encode(req.messages)
      captured = claim()
      return { stop_reason = "end_turn", content = {{ type = "text", text = "ok" }} }
    end
  end)
  after_each(function()
    vim.fn.confirm, vim.ui.input, provider.send_image, provider.image_destination = confirm, input, send, destination
    images.cancel(buf)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
  it("reviews a sanitized target and submits the PNG only once", function()
    attach(); finish(); finish()
    assert.is_true(contains(prompt, "Target: private\\x0Awindow\\x1B\nSession:"))
    assert.equals(png, captured)
    local ok = pcall(take)
    assert.is_false(ok)
    assert.is_true(contains(request, "PNG share approved (camera; 1x1; 69 bytes)"))
    assert.is_false(contains(request, "private"))
    assert.is_false(contains(transcript(), "private"))
    state.append_text(buf, "[straps] PNG share approved (camera; 1x1; 69 bytes)")
    loop.start(buf)
    assert.equals(1, _G.png_plain)
    assert.equals(1, calls)
  end)
  for _, name in ipairs({ "file", "~", "browser", "region", "camera", "space test $HOME % # | \" [abc] * \\ .png" }) do
    for _, mode in ipairs({ "typed", "completed" }) do
      it("opens a literal " .. mode .. " filename: " .. name, function()
        local cwd, dir = vim.fn.getcwd(), vim.fn.tempname()
        vim.fn.mkdir(dir, "p")
        local path = dir .. "/" .. name
        local f = assert(io.open(path, "wb")); f:write(png); f:close()
        vim.api.nvim_set_current_dir(dir)
        local keys = mode == "typed" and name or (name:match("^space te") or name:sub(1, -2)) .. "\t"
        vim.api.nvim_feedkeys(":StrapsAttachImage " .. keys .. "\r", "xt", false)
        vim.api.nvim_set_current_dir(cwd)
        vim.fn.delete(dir, "rf")
        assert.equals(png, captured)
        assert.is_true(contains(prompt, "Target: " .. path:gsub("\\", "\\\\") .. "\n"))
        assert.is_false(contains(request, path))
      end)
    end
  end
  it("rejects absent paths and arguments to capture commands", function()
    assert.is_false(pcall(vim.cmd, "StrapsAttachImage"))
    assert.is_false(pcall(vim.cmd, "TestImageCamera file"))
    assert.equals(0, vim.fn.exists(":StrapsAttachPNG"))
  end)
  it("rejects capture command registration after startup", function()
    loop.start(buf)
    assert.has_error(function() images.register_command("TestLateCamera", "camera", function() end) end, "PNG commands require trusted setup")
    assert.equals(0, vim.fn.exists(":TestLateCamera"))
  end)
  it("supersedes a pending capture in the same buffer", function()
    attach()
    local stale, stale_valid = done, valid
    attach()
    assert.is_true(cancelled)
    assert.is_false(stale_valid())
    stale(png, nil, function() return true end, "stale target")
    assert.is_nil(prompt)
    assert.equals(0, calls)
    assert.is_true(valid())
    finish()
    assert.equals(png, captured)
    assert.equals(1, calls)
  end)
  it("invalidates delayed capture before exit", function()
    attach(); assert.is_true(valid())
    vim.api.nvim_exec_autocmds("VimLeavePre", {})
    assert.is_false(valid()); finish()
    assert.is_true(cancelled)
    assert.is_nil(prompt)
  end)
  it("revokes delayed picker permission when contextual UI is installed", function()
    attach()
    local human = require("straps.contextual_human")
    local installed = human.installed
    human.installed = function() return true end
    local allowed = valid()
    finish(); done = nil; attach()
    human.installed = installed
    assert.is_false(allowed)
    assert.is_nil(prompt)
    assert.is_nil(done)
  end)
  it("refuses capture from active tool scope", function()
    local last = registry.set_active_scope(buf)
    attach()
    registry.set_active_scope(last)
    assert.is_nil(done)
  end)
  it("stops the capture and ignores a late completion", function()
    attach(); loop.stop(buf); finish()
    assert.is_true(cancelled)
    assert.is_nil(prompt)
    assert.equals(0, calls)
  end)
  for name, change in pairs({ cancel = function() return 1 end,
    session = function() vim.api.nvim_set_current_buf(vim.api.nvim_create_buf(false, true)) end,
    target = function() guard = false end, destination = function() model = "changed" end,
    prompt = function() state.append_text(buf, " changed") end }) do
    it("does not send after review changes: " .. name, function()
      action = function() return change() or 2 end
      attach(); finish()
      assert.is_not_nil(prompt)
      assert.equals(0, calls)
      assert.is_false(contains(transcript(), "PNG share approved"))
    end)
  end
  it("rechecks the source at the last claim", function()
    local original = provider.send_image
    provider.send_image = function(...) guard = false; return original(...) end
    attach(); finish()
    assert.equals(1, calls)
    assert.is_nil(captured)
    assert.is_true(contains(transcript(), "PNG submission changed"))
  end)
  it("refuses contextual selection before capture", function()
    local old = loop.contextual_enabled
    loop.contextual_enabled = function() return true end
    attach()
    loop.contextual_enabled = old
    assert.is_nil(done)
  end)
end)
