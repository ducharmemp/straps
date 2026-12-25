-- tests/skill_pointers_spec.lua — the builtin hook.after_tool subscriber that names a skill on the first matching tool call.
--   busted tests/skill_pointers_spec.lua
-- No network. Covers: each fn.skill_pointers rule, once-per-session naming, skills already loaded, a missing skill
-- entry, a session tool list without skill, an unregistered skill tool, one line per call, and one call through the loop.

local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local straps = require("straps").setup({})
straps.config.session_dir = vim.fn.tempname()
local registry = require("straps.registry")

local function session()
  local buf = vim.api.nvim_create_buf(false, true)
  finally(function() pcall(vim.api.nvim_buf_delete, buf, { force = true }) end)
  return buf
end

local function after(buf, name, input, ok)
  return registry.call("hook.after_tool.skill_pointers", name, input, "RESULT", ok ~= false, { bufnr = buf })
end

local function line_for(skill)
  local doc = registry.get(skill).doc:match("^[^\n]*")
  return "RESULT\n[" .. skill .. ": " .. doc .. " Load it with the skill tool.]"
end

it("is a subscriber the hook.after_tool fold calls", function()
  local names = {}
  for _, entry in ipairs(registry.hook_entries("hook.after_tool")) do names[entry.name] = true end
  assert.is_true(names["hook.after_tool.skill_pointers"])
end)

it("names skill.running_checks on the first run_in_terminal call", function()
  assert.are.equal(line_for("skill.running_checks"), after(session(), "run_in_terminal", { command = "make" }))
end)

it("names skill.running_checks on the first run_quickfix call", function()
  assert.are.equal(line_for("skill.running_checks"), after(session(), "run_quickfix", { command = "make" }))
end)

it("names skill.choosing_edit_tools on a failed edit_file call and not on a successful one", function()
  local buf = session()
  assert.is_nil(after(buf, "edit_file", { path = "a.lua" }, true))
  assert.are.equal(line_for("skill.choosing_edit_tools"), after(buf, "edit_file", { path = "a.lua" }, false))
end)

it("names skill.choosing_edit_tools on a failed patch_file call and not on a successful one", function()
  local buf = session()
  assert.is_nil(after(buf, "patch_file", { path = "a.lua" }, true))
  assert.are.equal(line_for("skill.choosing_edit_tools"), after(buf, "patch_file", { path = "a.lua" }, false))
end)

it("names skill.inspecting_editor on the first eval_lua call", function()
  assert.are.equal(line_for("skill.inspecting_editor"), after(session(), "eval_lua", { code = "return 1" }))
end)

it("names skill.writing_skills on a skill definition and not on a tool definition", function()
  local buf = session()
  assert.is_nil(after(buf, "registry_define", { name = "tool.x", kind = "tool" }))
  assert.are.equal(line_for("skill.writing_skills"), after(buf, "registry_define", { name = "skill.x", kind = "skill" }))
end)

it("names skill.writing_skills on a write to a SKILL.md path and not on another write", function()
  local buf = session()
  assert.is_nil(after(buf, "write_file", { path = ".agents/skills/x/NOTES.md" }))
  assert.are.equal(line_for("skill.writing_skills"), after(buf, "write_file", { path = ".agents/skills/x/SKILL.md" }))
end)

it("names skill.editing_neovim_config on a read under stdpath('config') and not on another read", function()
  local saved = vim.env.XDG_CONFIG_HOME
  local home = vim.fn.tempname()
  vim.env.XDG_CONFIG_HOME = home
  finally(function() vim.env.XDG_CONFIG_HOME = saved end)
  local config = vim.fn.stdpath("config")
  assert.are.equal(home, config:sub(1, #home))
  vim.fn.mkdir(config, "p")
  local buf = session()
  assert.is_nil(after(buf, "read_file", { path = config .. "-other/init.lua" }))
  assert.is_nil(after(buf, "read_file", {}))
  assert.are.equal(line_for("skill.editing_neovim_config"), after(buf, "read_file", { path = config .. "/init.lua" }))
end)

it("names skill.writing_skills on kind skill alone and on a skill. name alone", function()
  assert.are.equal(line_for("skill.writing_skills"), after(session(), "registry_define", { name = "x", kind = "skill" }))
  assert.are.equal(line_for("skill.writing_skills"), after(session(), "registry_define", { name = "skill.x" }))
end)

it("names skill.writing_skills on an edit_file or patch_file of a SKILL.md path and not on SKILL.md.bak", function()
  assert.are.equal(line_for("skill.writing_skills"), after(session(), "edit_file", { path = "x/SKILL.md" }))
  assert.are.equal(line_for("skill.writing_skills"), after(session(), "patch_file", { path = "x/SKILL.md" }))
  assert.is_nil(after(session(), "write_file", { path = "x/SKILL.md.bak" }))
  assert.is_nil(after(session(), "write_file", { path = "x/SKILLxmd" }))
  assert.is_nil(after(session(), "read_file", { path = "/skill-pointers-absent/SKILL.md" }))
  assert.is_nil(after(session(), "registry_define", { name = "tool.skill_x", kind = "tool" }))
  assert.are.equal(line_for("skill.writing_skills"), after(session(), "write_file", { path = "SKILL.md" }))
end)

it("names skill.editing_neovim_config on stdpath('config') itself, a relative path and through symlinks", function()
  local saved, cwd = vim.env.XDG_CONFIG_HOME, vim.fn.getcwd()
  local home = vim.uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h")) .. "/skill-pointers-" .. vim.uv.hrtime()
  vim.env.XDG_CONFIG_HOME = home
  finally(function()
    vim.env.XDG_CONFIG_HOME = saved
    vim.cmd.cd(vim.fn.fnameescape(cwd))
  end)
  local config = vim.fn.stdpath("config")
  vim.fn.mkdir(config, "p")
  vim.fn.mkdir(home .. "/elsewhere", "p")
  vim.fn.writefile({ "x" }, home .. "/elsewhere/init.lua")
  assert(vim.uv.fs_symlink(home .. "/elsewhere/init.lua", config .. "/init.lua"))
  assert.are.equal(line_for("skill.editing_neovim_config"), after(session(), "read_file", { path = config }))
  assert.are.equal(line_for("skill.editing_neovim_config"), after(session(), "read_file", { path = config .. "/init.lua" }))
  assert.is_nil(after(session(), "read_file", { path = home .. "/elsewhere/init.lua" }))
  vim.fn.writefile({ "x" }, config .. "/plain.lua")
  assert(vim.uv.fs_symlink(config, home .. "/link"))
  assert.are.equal(line_for("skill.editing_neovim_config"), after(session(), "read_file", { path = home .. "/link/plain.lua" }))
  vim.cmd.cd(vim.fn.fnameescape(config))
  assert.are.equal(line_for("skill.editing_neovim_config"), after(session(), "read_file", { path = "lua/x.lua" }))
end)

it("appends one line for a call that matches two rules and names the second skill on a later call", function()
  local buf = session()
  assert.are.equal(line_for("skill.choosing_edit_tools"), after(buf, "edit_file", { path = "x/SKILL.md" }, false))
  assert.are.equal(line_for("skill.writing_skills"), after(buf, "edit_file", { path = "x/SKILL.md" }, false))
  assert.is_nil(after(buf, "edit_file", { path = "x/SKILL.md" }, false))
end)

it("adds nothing when the skill tool is not registered", function()
  local buf = session()
  registry.remove("tool.skill", { scope = "global" })
  local called, out = pcall(after, buf, "eval_lua", {})
  require("straps.layers.selfext").register()
  assert(called, out)
  assert.is_nil(out)
  assert.are.equal(line_for("skill.inspecting_editor"), after(buf, "eval_lua", {}))
end)

it("adds nothing for a rule that names an entry of another kind", function()
  local buf = session()
  registry.define({ name = "fn.skill_pointers", kind = "fn", doc = "test rules", source = [[
return function() return { { skill = "tool.read_file", match = function() return true end } } end
]] }, { scope = buf })
  registry.set_active_scope(buf)
  finally(function() registry.set_active_scope(nil) end)
  assert.is_nil(after(buf, "eval_lua", {}))
end)

it("the loop records the line in the tool result", function()
  local state, loop = require("straps.state"), require("straps.loop")
  local buf = state.new_session()
  finally(function() pcall(vim.api.nvim_buf_delete, buf, { force = true }) end)
  registry.define({ name = "hook.confirm", kind = "hook", doc = "test: allow", source = "return function() return true end" },
    { scope = buf })
  registry.define({ name = "fn.provider", kind = "fn", doc = "test provider", source = [==[
return function(req)
  for _, message in ipairs(req.messages) do
    if message.role == "assistant" then return { stop_reason = "end_turn", content = { { type = "text", text = "DONE" } } } end
  end
  return { stop_reason = "tool_use", content = { { type = "tool_use", id = "e1", name = "eval_lua", input = { code = "return 41 + 1" } } } }
end
]==] }, { scope = buf })
  state.append_text(buf, "evaluate")
  loop.start(buf)
  assert(vim.wait(10000, function() return not loop.running(buf) end, 10), "run did not finish")
  local recorded
  for _, message in ipairs(state.parse(buf).messages) do
    for _, part in ipairs(message.content) do
      if part.type == "tool_result" and part.tool_use_id == "e1" then recorded = part.content end
    end
  end
  recorded = type(recorded) == "string" and recorded or vim.inspect(recorded)
  assert(recorded:find("42", 1, true), recorded)
  assert(recorded:find("[skill.inspecting_editor: ", 1, true), recorded)
end)

it("names each skill once per session", function()
  local buf = session()
  assert.is_string(after(buf, "eval_lua", {}))
  assert.is_nil(after(buf, "eval_lua", {}))
  assert.is_string(after(session(), "eval_lua", {}))
end)

it("does not name a skill the session loaded, by bare or prefixed name", function()
  local bare, prefixed = session(), session()
  assert.is_nil(after(bare, "skill", { name = "inspecting_editor" }))
  assert.is_nil(after(bare, "eval_lua", {}))
  assert.is_nil(after(prefixed, "skill", { name = "skill.running_checks" }))
  assert.is_nil(after(prefixed, "run_in_terminal", {}))
end)

it("still names a skill after a skill call that raised or named another skill", function()
  local buf = session()
  assert.is_nil(after(buf, "skill", { name = "inspecting_editor" }, false))
  assert.is_nil(after(buf, "skill", { name = "running_checks" }))
  assert.is_nil(after(buf, "skill", {}))
  assert.are.equal(line_for("skill.inspecting_editor"), after(buf, "eval_lua", {}))
end)

it("adds nothing when the session's tool list omits skill", function()
  local buf = session()
  vim.b[buf].straps_tool_filter = { "eval_lua", "read_file" }
  assert.is_nil(after(buf, "eval_lua", {}))
  vim.b[buf].straps_tool_filter = { "eval_lua", "skill" }
  assert.are.equal(line_for("skill.inspecting_editor"), after(buf, "eval_lua", {}))
end)

it("adds nothing when the skill entry is absent", function()
  local buf = session()
  registry.define({ name = "skill.running_checks", kind = "skill", doc = "shadow\nsecond line", source = "x" }, { scope = buf })
  registry.set_active_scope(buf)
  finally(function() registry.set_active_scope(nil) end)
  assert.are.equal("RESULT\n[skill.running_checks: shadow Load it with the skill tool.]", after(buf, "run_in_terminal", {}))
  local other = session()
  registry.set_active_scope(nil)
  local saved = registry.get("skill.running_checks")
  registry.remove("skill.running_checks", { scope = "global" })
  finally(function() require("straps.skills").register() end)
  assert.is_nil(registry.get("skill.running_checks"))
  assert.is_nil(after(other, "run_in_terminal", {}))
  assert.is_table(saved)
end)

it("tolerates a non-table input, a non-string result and an invalid buffer", function()
  local buf = session()
  assert.is_nil(registry.call("hook.after_tool.skill_pointers", "eval_lua", nil, { 1 }, true, { bufnr = buf }))
  assert.is_nil(registry.call("hook.after_tool.skill_pointers", "eval_lua", {}, "RESULT", true, { bufnr = -1 }))
  assert.is_nil(registry.call("hook.after_tool.skill_pointers", "eval_lua", {}, "RESULT", true, nil))
  assert.is_nil(registry.call("hook.after_tool.skill_pointers", "registry_define", nil, "RESULT", true, { bufnr = buf }))
  assert.is_nil(registry.call("hook.after_tool.skill_pointers", "skill", nil, "RESULT", true, { bufnr = buf }))
  assert.is_nil(registry.call("hook.after_tool.skill_pointers", "read_file", "text", "RESULT", true, { bufnr = buf }))
  assert.is_string(registry.call("hook.after_tool.skill_pointers", "eval_lua", "text", "RESULT", true, { bufnr = buf }))
end)

it("skips a redefined rule that is malformed, raises or returns a value other than true", function()
  local buf = session()
  registry.define({ name = "fn.skill_pointers", kind = "fn", doc = "test rules", source = [[
return function()
  return {
    7,
    { skill = 7, match = function() return true end },
    { skill = "skill.multiplayer", match = "text" },
    { skill = "skill.multiplayer", match = function() error("rule raised") end },
    { skill = "skill.multiplayer", match = function() return 1 end },
    { skill = "skill.inspecting_editor", match = function(name) return name == "eval_lua" end },
  }
end
]] }, { scope = buf })
  registry.set_active_scope(buf)
  finally(function() registry.set_active_scope(nil) end)
  assert.is_table(registry.get("skill.multiplayer"))
  assert.are.equal(line_for("skill.inspecting_editor"), after(buf, "eval_lua", {}))
end)

it("adds nothing when a redefined fn.skill_pointers returns no list or raises", function()
  local text, raising = session(), session()
  registry.define({ name = "fn.skill_pointers", kind = "fn", doc = "t", source = "return function() return 'text' end" }, { scope = text })
  registry.define({ name = "fn.skill_pointers", kind = "fn", doc = "t", source = "return function() error('x') end" }, { scope = raising })
  finally(function() registry.set_active_scope(nil) end)
  registry.set_active_scope(text)
  assert.is_nil(after(text, "eval_lua", {}))
  registry.set_active_scope(raising)
  assert.is_nil(after(raising, "eval_lua", {}))
end)

it("does not treat another tool's name argument as a loaded skill", function()
  local buf = session()
  assert.is_nil(after(buf, "registry_get", { name = "inspecting_editor" }))
  assert.are.equal(line_for("skill.inspecting_editor"), after(buf, "eval_lua", {}))
end)

it("names a skill when the session's tool filter is an empty list", function()
  local buf = session()
  vim.b[buf].straps_tool_filter = {}
  assert.are.equal(line_for("skill.inspecting_editor"), after(buf, "eval_lua", {}))
end)
