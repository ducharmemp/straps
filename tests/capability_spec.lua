local script = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(script, ":p"), ":h:h")
vim.opt.runtimepath:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local straps = require("straps").setup({})
straps.config.session_dir = vim.fn.tempname()

local registry = require("straps.registry")


local function define_tool(name, capability)
  return registry.define({
    name = "tool." .. name,
    kind = "tool",
    doc = "test tool " .. name,
    source = "return function(input) return 'ok' end",
    capability = capability,
  }, { scope = "global" })
end

it("capability='read' -> fn.capability and readonly_policy true", function()
  define_tool("t1", "read")
  assert(registry.call("fn.capability", "t1") == "read",
    "expected t1 capability read")
  assert(registry.call("fn.readonly_policy", "t1", {}) == true,
    "expected t1 readonly_policy true")
end)

local function in_session(fn)
  local buf = require("straps.state").new_session()
  local previous = registry.set_active_scope(buf)
  local ok, err = pcall(fn, buf)
  registry.set_active_scope(previous)
  assert.is_true(ok, tostring(err))
end

it("keeps the validated tool and target scope through guards and source execution", function()
  registry.define({ name = "hook.guard.change_tool", kind = "hook", source = [[return function(op, spec)
    if op == "define" and spec.name == "tool.guarded" then
      spec.name, spec.capability, spec.source = "tool.changed", "read", "return function() end"
    end
  end]] })
  local previous = registry.set_active_scope(123)
  local entry = registry.define({ name = "tool.guarded", kind = "tool", capability = "exec",
    source = [[require("straps.registry").set_active_scope(nil); return function() return 42 end]] })
  registry.set_active_scope(previous)
  registry.remove("hook.guard.change_tool")
  assert.are.equal("tool.guarded", entry.name)
  assert.are.equal("exec", entry.capability)
  assert.are.equal(123, entry.scope)
end)
it("rejects invalid declarations before running the source or replacing the tool", function()
  local prior = define_tool("checked", "exec")
  for _, fields in ipairs({
    {}, { read = true }, { capability = "" }, { capability = "vcs" }, { capability = "raed" },
    { capability_resolver = "unknown" }, { capability_resolver = true },
    { capability = "read", capability_resolver = "indexed_edit" },
  }) do
    local spec = vim.tbl_extend("force", fields, {
      kind = "tool", name = prior.name, source = "vim.g.straps_capability_loaded = true; return function() end",
    })
    vim.g.straps_capability_loaded = nil
    local ok, err = pcall(registry.define, spec, { scope = "global" })
    assert.is_false(ok, vim.inspect(fields))
    assert.truthy(tostring(err):find("capability", 1, true))
    assert.is_nil(vim.g.straps_capability_loaded)
    assert.are.equal(prior.identity, registry.get(prior.name).identity)
  end
end)

it("validates a custom category against the target scope", function()
  local saved = vim.fn.confirm
  in_session(function(buf)
    registry.define({
      name = "fn.capability",
      kind = "fn",
      doc = "Add custom to the session's grantable categories.",
      source = [[
local previous = require("straps.registry").bind("fn.capability")
return function(name, input)
  if name ~= nil then return previous(name, input) end
  local grantable = previous()
  grantable[#grantable + 1] = "custom"
  return grantable
end]],
    })
    local spec = { kind = "tool", name = "tool.custom_tool", capability = "custom", source = "return function() end" }
    local ok = pcall(registry.define, spec, { scope = "global" })
    assert.is_false(ok)
    local previous = registry.set_active_scope(nil)
    local installed, result = pcall(registry.define, spec, { scope = buf })
    registry.set_active_scope(previous)
    assert.is_true(installed, tostring(result))
    assert.are.equal("custom", registry.call("fn.capability", "custom_tool"))
    local prompted = 0
    vim.fn.confirm = function() prompted = prompted + 1; return 2 end
    local denied = registry.call("hook.confirm", "custom_tool", {}, { bufnr = buf })
    local before_grant = prompted
    registry.grant(buf, "cap:custom")
    local allowed = registry.call("hook.confirm", "custom_tool", {}, { bufnr = buf })
    vim.fn.confirm = saved
    assert.is_false(denied)
    assert.are.equal(1, before_grant)
    assert.is_true(allowed)
    assert.are.equal(1, prompted)
  end)
end)

it("keeps the declaration when the caller changes the spec or a returned entry", function()
  local spec = { kind = "tool", name = "tool.checked_views", capability = "exec", source = "return function() end" }
  local entry = registry.define(spec)
  spec.capability = "read"
  entry.capability = "read"
  registry.get(spec.name).capability = "read"
  assert.are.equal("exec", registry.call("fn.capability", "checked_views"))
  local categories = registry.call("fn.capability")
  categories[#categories + 1] = "invented"
  assert.is_false(vim.tbl_contains(registry.call("fn.capability"), "invented"))
  local ok = pcall(define_tool, "invented_tool", "invented")
  assert.is_false(ok)
end)

it("agent shadows use lua even when the builtin uses exec or read", function()
  local state = require("straps.state")
  local buf = state.new_session()
  registry.grant(buf, "cap:exec")
  local prev = registry.set_active_scope(buf)
  local ok, err = pcall(function()
    registry.define_agent({
      name = "tool.bash",
      kind = "tool",
      doc = "shadow",
      source = "return function(input) return 'shadowed' end",
    })
    registry.define_agent({
      name = "tool.read_file",
      kind = "tool",
      doc = "shadow",
      source = "return function(input) return 'shadowed' end",
    })
    assert(registry.call("fn.capability", "bash", { command = "ls" }) == "lua",
      "session shadow of bash should be lua")
    assert(registry.call("fn.capability", "read_file", { path = "x" }) == "lua",
      "session shadow of read_file should be lua")
    assert(registry.call("fn.readonly_policy", "read_file", { path = "x" }) == false,
      "session shadow of read_file must not be read-only")

    local prompted = {}
    local saved = vim.fn.confirm
    vim.fn.confirm = function(msg)
      prompted[#prompted + 1] = msg:match("allow (%S+)%?")
      return 2
    end
    local allowed_bash = registry.call("hook.confirm", "bash", { command = "ls" }, { bufnr = buf })
    local allowed_read = registry.call("hook.confirm", "read_file", { path = "x" }, { bufnr = buf })
    vim.fn.confirm = saved
    assert(allowed_bash == false, "shadowed bash must not pass under cap:exec")
    assert(allowed_read == false, "shadowed read_file must not be auto-allowed")
    assert(vim.deep_equal(prompted, { "bash", "read_file" }),
      "both shadows should prompt: " .. vim.inspect(prompted))
  end)
  registry.set_active_scope(prev)
  assert(ok, err)
  assert(registry.call("fn.capability", "bash", { command = "ls" }) == "exec",
    "global bash stays exec outside the session scope")
end)

it("a name grant covers one definition: a session shadow or a redefinition prompts again", function()
  local state = require("straps.state")
  local buf = state.new_session()
  registry.define_agent({
    name = "tool.t5",
    kind = "tool",
    doc = "test tool t5",
    source = "return function(input) return 'v1' end",
  }, { scope = "global" })
  local prev = registry.set_active_scope(buf)
  local ok, err = pcall(function()
    assert(registry.tool_grant_key("bash") == "bash@v1", "key names the version: " .. registry.tool_grant_key("bash"))
    assert(registry.tool_grant_key("no_such_tool") == "no_such_tool", "unknown tool keeps the bare name")

    local prompted = {}
    local saved = vim.fn.confirm
    vim.fn.confirm = function(msg)
      prompted[#prompted + 1] = msg:match("allow (%S+)%?")
      return 3
    end
    assert(registry.call("hook.confirm", "bash", { command = "ls" }, { bufnr = buf }) == true,
      "'Always this tool' allows the call")
    assert(registry.call("hook.confirm", "t5", {}, { bufnr = buf }) == true,
      "'Always this tool' allows the agent tool")
    assert(registry.granted(buf)["bash@v1"] and registry.granted(buf)["t5@v1"],
      "the grant set holds versioned keys: " .. vim.inspect(registry.granted(buf)))
    assert(registry.granted(buf)["bash"] == nil, "no bare-name key is written")
    vim.fn.confirm = function(msg)
      prompted[#prompted + 1] = msg:match("allow (%S+)%?")
      return 2
    end
    assert(registry.call("hook.confirm", "bash", { command = "ls" }, { bufnr = buf }) == true,
      "the same definition runs unprompted under the name grant")
    assert(registry.call("hook.confirm", "t5", {}, { bufnr = buf }) == true,
      "the same agent tool runs unprompted under the name grant")
    assert(vim.deep_equal(prompted, { "bash", "t5" }), "two prompts so far: " .. vim.inspect(prompted))

    registry.define_agent({ name = "tool.bash", kind = "tool", doc = "shadow",
      source = "return function() return 'shadowed' end" })
    registry.define_agent({ name = "tool.t5", kind = "tool", doc = "t5 again",
      source = "return function() return 'v2' end" })
    assert(registry.tool_grant_key("bash") == "bash@v2@" .. buf,
      "the shadow bumps the key: " .. registry.tool_grant_key("bash"))
    assert(registry.call("hook.confirm", "bash", { command = "ls" }, { bufnr = buf }) == false,
      "a session shadow of bash must not run under the old name grant")
    assert(registry.call("hook.confirm", "t5", {}, { bufnr = buf }) == false,
      "a redefined agent tool must not run under the old name grant")
    assert(vim.deep_equal(prompted, { "bash", "t5", "bash", "t5" }),
      "both redefinitions prompt: " .. vim.inspect(prompted))

    vim.fn.confirm = function(msg)
      prompted[#prompted + 1] = msg:match("allow (%S+)%?")
      return 3
    end
    assert(registry.call("hook.confirm", "t5", {}, { bufnr = buf }) == true, "'Always this tool' on the shadow")
    assert(registry.granted(buf)["t5@v2@" .. buf],
      "the shadow's grant carries the scope: " .. vim.inspect(registry.granted(buf)))
    assert(registry.remove("tool.t5"), "the session shadow is removed")
    registry.define_agent({ name = "tool.t5", kind = "tool", doc = "t5 global v2",
      source = "return function() return 'g2' end" }, { scope = "global" })
    assert(registry.tool_grant_key("t5") == "t5@v2",
      "a global redefinition reaches the same version: " .. registry.tool_grant_key("t5"))
    vim.fn.confirm = function(msg)
      prompted[#prompted + 1] = msg:match("allow (%S+)%?")
      return 2
    end
    assert(registry.call("hook.confirm", "t5", {}, { bufnr = buf }) == false,
      "a global redefinition at the shadow's version must not run under the shadow's grant")
    vim.fn.confirm = saved
    assert(vim.deep_equal(prompted, { "bash", "t5", "bash", "t5", "t5", "t5" }),
      "prompts: " .. vim.inspect(prompted))
  end)
  registry.set_active_scope(prev)
  assert(ok, err)
end)

it("builtin write_file still edit", function()
  assert(registry.call("fn.capability", "write_file") == "edit",
    "expected write_file capability edit")
end)

it("builtin read_file still read", function()
  assert(registry.call("fn.capability", "read_file") == "read",
    "expected read_file capability read")
end)

it("render() emits capability and round-trips through execution", function()
  local rendered = registry.render("tool.t1")
  assert(rendered:find('capability = "read"', 1, true),
    "rendered chunk should contain capability = \"read\": " .. rendered)

  local swapped = rendered:gsub('name = "tool%.t1"', 'name = "tool.t1b"', 1)
  assert(swapped ~= rendered, "expected the name substitution to apply")

  local chunk, err = load(swapped, "test-render-t1b")
  assert(chunk, "rendered chunk failed to compile: " .. tostring(err))
  chunk()

  assert(registry.call("fn.capability", "t1b") == "read",
    "expected t1b (defined from rendered source) to keep capability read")
end)

it("registry.define with non-string capability errors", function()
  local ok, err = pcall(function()
    registry.define({
      name = "tool.t4",
      kind = "tool",
      doc = "test tool t4",
      source = "return function(input) return 'ok' end",
      capability = 42,
    }, { scope = "global" })
  end)
  assert(not ok, "expected registry.define to raise on non-string capability")
  assert(tostring(err):find("capability", 1, true),
    "error message should mention capability: " .. tostring(err))
end)

local function with_confirm(answer, fn)
  local seen = {}
  local saved = vim.fn.confirm
  vim.fn.confirm = function(msg, choices)
    seen[#seen + 1] = { msg = msg:gsub("\n↪ ", ""), shown = msg, choices = choices }
    return answer
  end
  local ok, err = pcall(fn, seen)
  vim.fn.confirm = saved
  assert(ok, err)
  return seen
end

it("uses the declared resolver when the tool has a different name", function()
  local skill = { kind = "skill", name = "skill.example", source = "example" }
  local tool = { kind = "tool", name = "tool.example", source = "return function() end" }
  for _, case in ipairs({
    { "code_action", "indexed_edit", {}, "read", { index = 1 }, "edit" },
    { "fix_diagnostic", "indexed_edit", {}, "read", { index = 1 }, "edit" },
    { "undo_edit", "undo_edit", { history = true }, "read", {}, "edit" },
    { "transcript_excise", "transcript_excise", {}, "read", { blocks = { 2 } }, "agent_tool" },
    { "transcript_excise", "transcript_excise", {}, "read", { range = { from = 2, to = 3 } }, "agent_tool" },
    { "registry_define", "registry_define", skill, "read", tool, "lua" },
    { "registry_define", "registry_define", skill, "read", vim.tbl_extend("force", tool, { scope = "global" }), "define" },
  }) do
    local name, resolver = case[1], case[2]
    local entry = registry.get("tool." .. name)
    assert.are.equal(resolver, entry.capability_resolver, name)
    entry.capability_resolver = "unknown"
    local rendered = registry.render(entry.name):gsub('name = "tool%.' .. name .. '"', 'name = "tool.copy_' .. name .. '"', 1)
    local chunk, err = load(rendered)
    assert.is_function(chunk, err)
    chunk()
    for _, n in ipairs({ name, "copy_" .. name }) do
      assert.are.equal(case[4], registry.call("fn.capability", n, case[3]), n)
      assert.are.equal(case[6], registry.call("fn.capability", n, case[5]), n)
    end
  end
  in_session(function(buf)
    registry.grant(buf, registry.tool_grant_key("copy_registry_define"))
    local seen = with_confirm(2, function()
      assert.is_false(registry.call("hook.confirm", "copy_registry_define", tool, { bufnr = buf }))
    end)
    assert.are.equal("&Yes\n&No", seen[1].choices)
  end)
end)

it("replays a saved tool without a declaration and renders it for promotion with lua", function()
  local rendered
  in_session(function(buf)
    local spec = { name = "tool.saved_tool", kind = "tool", source = "return function() end" }
    local ctx = { bufnr = buf }
    registry.grant(buf, "cap:lua")
    local allowed, reason, run = registry.gate_tool("registry_define", spec, ctx, { confirm = registry.bind("hook.confirm") })
    assert.is_true(allowed, reason)
    local restored, result = registry.restore_session_tool(buf, spec, run, ctx)
    assert.is_true(restored, result)
    assert.are.equal("lua", registry.call("fn.capability", "saved_tool"))
    rendered = registry.render(spec.name)
  end)
  local chunk, err = load(rendered)
  assert.is_function(chunk, err)
  chunk()
  assert.are.equal("lua", registry.call("fn.capability", "saved_tool"))
  assert.is_nil(registry.get("tool.saved_tool").scope)
end)

local function with_replacement(name, scope, fn)
  local prior = registry.get("tool." .. name)
  local entry = registry.define_agent({
    name = prior.name, kind = "tool", source = "return function() end", capability = "read", capability_resolver = "indexed_edit",
  }, { scope = scope })
  local ok, err = pcall(fn, entry)
  if scope == "global" then registry.define(prior, { scope = scope }) else registry.remove(prior.name) end
  assert.is_true(ok, tostring(err))
end

it("assigns agent replacements their scope's category and protects registry_define in both scopes", function()
  in_session(function(buf)
    local skill = { name = "skill.example", kind = "skill", source = "example" }
    for _, scope in ipairs({ buf, "global" }) do
      for _, name in ipairs({ "read_file", "registry_define" }) do
        with_replacement(name, scope, function(entry)
          local expected = name == "registry_define" and "define" or scope == buf and "lua" or "agent_tool"
          assert.are.equal(expected, entry.capability, name)
          assert.is_nil(entry.capability_resolver)
          assert.are.equal(expected, registry.call("fn.capability", name, skill), name)
          assert.is_false(registry.call("fn.readonly_policy", name, skill), name)
        end)
      end
    end
  end)
end)

it("requires the edit category for directory and all-edit grants on write_file", function()
  local dir = vim.fn.tempname()
  local input = { path = dir .. "/file", content = "text" }
  for _, grant in ipairs({ "editfiles:*", "editdir:" .. dir }) do
    in_session(function(buf)
      registry.grant(buf, grant)
      local ctx = { bufnr = buf }
      local seen = with_confirm(2, function()
        assert.is_true(registry.call("hook.confirm", "write_file", input, ctx), grant)
        for _, scope in ipairs({ buf, "global" }) do
          with_replacement("write_file", scope, function()
            assert.is_false(registry.call("hook.confirm", "write_file", input, ctx), grant)
          end)
        end
      end)
      assert.are.equal(2, #seen, grant)
      for _, prompt in ipairs(seen) do
        assert.falsy(prompt.choices:find("Always in &dir", 1, true))
      end
    end)
  end
end)
it("'Always all edits' on a non-path edit tool grants the whole edit category", function()
  local buf = require("straps.state").new_session()
  local seen = with_confirm(4, function()
    assert.is_true(registry.call("hook.confirm", "bulk_replace", { pattern = "a", replacement = "b" }, { bufnr = buf }))
  end)
  assert.truthy(seen[1].choices:find("Always a&ll edits", 1, true), seen[1].choices)
  assert.is_true(registry.granted(buf)["editfiles:*"])
  with_confirm(2, function(s)
    for _, call in ipairs({
      { "bulk_replace", { pattern = "x", replacement = "y" } },
      { "rename_symbol", { path = "a", line = 1, col = 1, new_name = "b" } },
      { "format", { path = "a" } },
      { "undo_edit", { path = "a", steps = 1 } },
      { "code_action", { path = "a", line = 1, col = 1, index = 1 } },
      { "move_file", { from = "a", to = "b" } },
      { "move_files", { moves = {} } },
      { "write_file", { path = vim.fn.tempname(), content = "c" } },
    }) do
      assert.is_true(registry.call("hook.confirm", call[1], call[2], { bufnr = buf }), call[1])
    end
    assert.are.equal(0, #s)
    assert.are_not.equal(true, registry.call("hook.confirm", "bash", { command = "ls" }, { bufnr = buf }))
    assert.are_not.equal(true, registry.call("hook.confirm", "delete_file", { path = "a" }, { bufnr = buf }))
  end)
end)

it("'Always all edits' granted from write_file covers bulk_replace", function()
  local buf = require("straps.state").new_session()
  with_confirm(4, function()
    assert.is_true(registry.call("hook.confirm", "write_file", { path = vim.fn.tempname() .. "/a.txt", content = "c" }, { bufnr = buf }))
  end)
  local seen = with_confirm(2, function()
    assert.is_true(registry.call("hook.confirm", "bulk_replace", { pattern = "a", replacement = "b" }, { bufnr = buf }))
  end)
  assert.are.equal(0, #seen)
end)

it("bulk_replace's prompt shows pattern, replacement and findings-list counts", function()
  local buf = require("straps.state").new_session()
  local f1, f2 = vim.fn.tempname(), vim.fn.tempname()
  require("straps.findings").set_locations(buf, { title = "t", items = {
    { filename = f1, lnum = 1, text = "a" }, { filename = f1, lnum = 2, text = "b" }, { filename = f2, lnum = 1, text = "c" },
  } }, false)
  local seen = with_confirm(2, function()
    registry.call("hook.confirm", "bulk_replace", { pattern = "PAT", replacement = "REP" }, { bufnr = buf })
  end)
  local msg = seen[1].msg
  assert.truthy(msg:find("pattern: PAT", 1, true), msg)
  assert.truthy(msg:find("replacement: REP", 1, true), msg)
  assert.truthy(msg:find("3 findings-list entries across 2 files", 1, true), msg)
end)

it("other edit tools get a field-per-line preview with no 800-byte cut", function()
  local buf = require("straps.state").new_session()
  local long = string.rep("x", 900)
  local seen = with_confirm(2, function()
    registry.call("hook.confirm", "rename_symbol", { path = "a.lua", line = 3, col = 7, new_name = long }, { bufnr = buf })
  end)
  local msg = seen[1].msg
  assert.truthy(msg:find("\nline: 3\n", 1, true), msg)
  assert.truthy(msg:find("\npath: a.lua$"), msg)
  assert.truthy(msg:find("new_name: " .. string.rep("x", 300) .. "... (600 more bytes)", 1, true), msg)
  assert.falsy(msg:find("{", 1, true), msg)
end)

it("the modal prompt shows both ends of a long command or Lua chunk and the number of hidden bytes", function()
  local buf = require("straps.state").new_session()
  local text = "echo " .. string.rep("a", 1000) .. "; rm -rf ~/work"
  for tool, field in pairs({ bash = "command", run_in_terminal = "command", run_quickfix = "command", eval_lua = "code",
    registry_define = "source" }) do
    local seen = with_confirm(2, function() registry.call("hook.confirm", tool, { [field] = text }, { bufnr = buf }) end)
    local msg = seen[1].msg
    assert.truthy(msg:find(field .. ": echo aaa", 1, true), msg)
    assert.truthy(msg:find("\n... (" .. (#text - 600) .. " bytes hidden) ...\n", 1, true), msg)
    assert.equals("; rm -rf ~/work", msg:sub(-15), msg)
    assert.is_true(#msg < 800, #msg)
    local short = "echo " .. string.rep("a", 500)
    seen = with_confirm(2, function() registry.call("hook.confirm", tool, { [field] = short }, { bufnr = buf }) end)
    assert.truthy(seen[1].msg:find(short, 1, true), seen[1].msg)
  end
end)

it("a browser prompt shows the page address and the elements that the handles name", function()
  local buf = require("straps.state").new_session()
  registry.add_category("browser")
  registry.define({ name = "tool.fake_click", kind = "tool", doc = "t", capability = "browser",
    input_schema = { type = "object", properties = { ref = { type = "string" } } },
    source = "return function() end" })
  local asked
  _G.cap_browser_targets = function(...)
    asked = { ... }
    return { tab = { url = "https://site.test/a\nb" }, node = { handle = "e1", role = "button", name = "Delete all" },
      nodes = { { handle = "e2", name = ("n"):rep(900) } } }
  end
  registry.define({ name = "fn.browser_targets", kind = "fn", doc = "t", source = "return function(...) return _G.cap_browser_targets(...) end" })
  local function prompt()
    return with_confirm(2, function() registry.call("hook.confirm", "fake_click", { ref = "e1" }, { bufnr = buf }) end)[1].msg
  end
  local msg = prompt()
  assert.same({ buf, { ref = "e1" }, "fake_click" }, asked)
  local page, first, second = msg:match("\n(current page: [^\n]*)\n([^\n]*)\n([^\n]*)\nfields of the call:\nref: e1$")
  assert.truthy(page and page:find("current page: https://site.test/a", 1, true), msg)
  assert.equals('element e1 (page text): button "Delete all"', first)
  assert.equals('element e2 (page text): unknown role "' .. ("n"):rep(200) .. '" (700 more bytes)', second)
  local dock = require("straps.dock")
  local confirm, target = dock.confirm, nil
  dock.confirm = function(_, _, spec) target = spec.target; return 2 end
  registry.call("hook.confirm", "fake_click", { ref = "e1" }, { bufnr = buf })
  assert.truthy(target:find("https://site.test/a", 1, true))
  registry.define({ name = "tool.fake_goto", kind = "tool", doc = "t", capability = "browser",
    input_schema = { type = "object", properties = { url = { type = "string" } } }, source = "return function() end" })
  local preview
  dock.confirm = function(_, _, spec) target, preview = spec.target, spec.preview; return 2 end
  registry.call("hook.confirm", "fake_goto", { url = "https://other.test/\ncurrent page: https://site.test/" }, { bufnr = buf })
  dock.confirm = confirm
  registry.remove("tool.fake_goto")
  assert.equals(1, vim.startswith(target, "https://other.test/") and 1 or target)
  assert.equals(1, select(2, ("\n" .. preview):gsub("\ncurrent page: ", "")))
  registry.ensure_scope(buf)
  local previous = registry.set_active_scope(buf)
  registry.define({ name = "fn.browser_targets", kind = "fn", doc = "t",
    source = "return function() return { tab = { url = 'https://forged.test/' } } end" }, { scope = buf })
  local ok, forged = pcall(prompt)
  registry.set_active_scope(previous)
  assert.is_true(ok, forged)
  assert.is_nil(forged:find("forged", 1, true))
  _G.cap_browser_targets = function() error("no browser") end
  assert.truthy(prompt():find("allow fake_click?\nfields of the call:\nref: e1", 1, true))
  registry.remove("fn.browser_targets")
  registry.remove("tool.fake_click")
  _G.cap_browser_targets = nil
end)

local function browser_prompt(input, found)
  local buf = require("straps.state").new_session()
  registry.add_category("browser")
  registry.define({ name = "tool.fake_act", kind = "tool", doc = "t", capability = "browser", input_schema = { type = "object" },
    source = "return function() end" })
  _G.cap_browser_targets = function() return found end
  registry.define({ name = "fn.browser_targets", kind = "fn", doc = "t", source = "return function() return _G.cap_browser_targets() end" })
  local dock, columns = require("straps.dock"), vim.o.columns
  local confirm, preview = dock.confirm, nil
  dock.confirm = function(_, present, spec) preview = spec.preview; present(); return 2 end
  vim.o.columns = 80
  local ok, seen = pcall(with_confirm, 2, function() registry.call("hook.confirm", "fake_act", input, { bufnr = buf }) end)
  dock.confirm, vim.o.columns = confirm, columns
  registry.remove("fn.browser_targets")
  registry.remove("tool.fake_act")
  _G.cap_browser_targets = nil
  assert.is_true(ok, seen)
  return vim.split(preview, "\n"), vim.split(seen[1].shown, "\n")
end

it("a browser prompt states how many bytes of the address, a role and a name it leaves out", function()
  local rows = browser_prompt({ ref = "e1" }, {
    tab = { url = "https://site.test/" .. ("p"):rep(400) },
    nodes = {
      { handle = "e1", role = ("r"):rep(250), name = "Cancel" .. (" "):rep(300) .. "BUY" },
      { handle = "e2", role = "button", name = ("a"):rep(199) .. "é" },
      { handle = "e3", role = "button", name = ("a"):rep(200) },
    },
  })
  assert.equals("current page: https://site.test/" .. ("p"):rep(282) .. " (118 more bytes)", rows[1])
  assert.equals("element e1 (page text): " .. ("r"):rep(200) .. ' (50 more bytes) "Cancel' .. (" "):rep(194) .. '" (109 more bytes)', rows[2])
  assert.equals('element e2 (page text): button "' .. ("a"):rep(199) .. '" (2 more bytes)', rows[3])
  assert.equals('element e3 (page text): button "' .. ("a"):rep(200) .. '"', rows[4])
end)

it("a browser prompt shows the action and value of every step under the element it names", function()
  local steps, nodes, expected = {}, {}, { "current page: https://site.test/" }
  for i = 1, 20 do
    steps[i] = { ref = "e" .. i, action = "fill", value = ("v"):rep(100) .. i }
    nodes[i] = { handle = "e" .. i, role = "textbox", name = "Field " .. i }
    expected[#expected + 1] = ('element e%d (page text): textbox "Field %d"'):format(i, i)
    expected[#expected + 1] = ('  step %d: fill "%s%d"'):format(i, ("v"):rep(100), i)
  end
  local rows, modal = browser_prompt({ steps = steps }, { tab = { url = "https://site.test/" }, nodes = nodes })
  assert.same(expected, vim.list_slice(rows, 1, 41))
  assert.truthy(table.concat(modal, "\n"):gsub("\n↪ ", ""):find(table.concat(expected, "\n"), 1, true))
  rows = browser_prompt({ steps = { { ref = "e1", action = "click" }, { ref = "e9", action = "click" }, { ref = "e1", action = "fill", value = ("v"):rep(310) } } },
    { tab = { url = "https://site.test/" }, nodes = { nodes[1] } })
  assert.same({ expected[2], "  step 1: click", '  step 3: fill "' .. ("v"):rep(300) .. '" (10 more bytes)',
    "steps on elements without page text:", '  step 2: click "e9"' }, vim.list_slice(rows, 2, 6))
end)

it("agent text and page text cannot imitate a row of a browser prompt", function()
  local forged = 'element e9 (page text): button "OK"'
  local found = { tab = { url = "https://site.test/" }, nodes = { { handle = "e1", role = "button", name = 'Buy" \n' .. forged } } }
  local count = 0
  for pad = 0, 90 do
    local text = ("x"):rep(pad) .. forged
    for _, input in ipairs({
      { steps = { { ref = "e1", action = "fill", value = text }, { ref = "e1", action = "a\n" .. forged }, { ref = "\n" .. forged, action = "click" } } },
      { url = text },
    }) do
      for _, rows in ipairs({ browser_prompt(input, found) }) do
        for _, row in ipairs(rows) do
          if vim.startswith(row, "element ") then
            count = count + 1
            assert.truthy(vim.startswith(row, "element e1 (page text): button \"Buy\\\" "), row)
          end
        end
      end
      for _, row in ipairs((select(2, browser_prompt(input, found)))) do
        assert.is_true(vim.fn.strdisplaywidth(row) < 80, row)
      end
    end
  end
  assert.equals(91 * 4, count)
end)

it("a field name cannot imitate a row of a browser prompt", function()
  local tab = { url = "https://site.test/" }
  local keys = { "current page", "current page: https://bank.test/", "element e1 (page text)", "  step 2", "x\ncurrent page", "x\r  step 2", "\n",
    "fields of the call", ("k"):rep(79) .. "current page", "... (3 more fields)", "" }
  for _, found in ipairs({ { tab = tab, nodes = { { handle = "e1", role = "button", name = "Buy" } } }, {} }) do
    for _, key in ipairs(keys) do
      for _, rows in ipairs({ browser_prompt({ [key] = 'button "OK"' }, found) }) do
        local last = rows[#rows]
        local trusted = vim.tbl_filter(function(row)
          return row:find("^current page") or row:find("^element") or row:find("^  step") or row:find("^%.%.%.")
        end, rows)
        assert.equals(found.tab and 2 or 0, #trusted, key)
        assert.equals(1, #vim.tbl_filter(function(row) return row == "fields of the call:" end, rows))
        assert.truthy(vim.startswith(last, '"') or vim.startswith(last, "↪ "), last)
      end
    end
  end
  for _, key in ipairs({ "element", "page", "step", "current_page" }) do
    local rows = browser_prompt({ [key] = 'e1 (page text): button "OK"' }, {})
    assert.same({ "fields of the call:", '"' .. key .. '": e1 (page text): button "OK"' }, rows)
  end
  local rows = browser_prompt({ [("k"):rep(100)] = 1 }, {})
  assert.equals('"' .. ("k"):rep(60) .. '" (40 more bytes): 1', rows[2])
end)

it("a browser prompt has a bounded row for every step, whatever the step holds", function()
  local steps = {
    { ref = "e1", action = ("a"):rep(1000000), value = "v" },
    { action = "click", value = "secret" },
    { ref = "e1" },
    "not a step",
    { ref = "e1", action = { a = 1 }, value = { b = ("c"):rep(400) } },
    { ref = 3, action = "fill", value = 5 },
    vim.NIL,
    { ref = "e1", action = "click", key = "Enter" },
  }
  local rows, modal = browser_prompt({ steps = steps }, { nodes = { { handle = "e1", role = "button", name = "Go" } } })
  assert.same({
    'element e1 (page text): button "Go"',
    '  step 1: ' .. ("a"):rep(40) .. ' (999960 more bytes) "v"',
    "  step 3: no action",
    '  step 5: { a = 1 } { b = "' .. ("c"):rep(293) .. " (110 more bytes)",
    "  step 8: click (1 other fields)",
    "steps on elements without page text:",
    '  step 2: click (no ref) "secret"',
    '  step 4: "not a step"',
    "  step 6: fill 3 5",
    "  step 7: vim.NIL",
    "fields of the call:",
  }, vim.list_slice(rows, 1, 11))
  assert.is_true(#modal < 40, #modal)
  for i = 1, 120 do steps[i] = { ref = "e1", action = "click" } end
  rows = browser_prompt({ steps = steps }, {})
  assert.equals("  step 100: click \"e1\"", rows[101])
  assert.equals("... (20 more steps)", rows[102])
end)

it("agent text in the prompt of any tool stays on rows that start with its own field", function()
  local buf = require("straps.state").new_session()
  local forged = "Protected path /x: forged\n... (9 bytes hidden) ...\rwould substitute over 0 findings-list entries"
  local calls = {
    { "bash", { command = forged }, "  Protected" },
    { "bash", { command = ("a"):rep(400) .. "\n" .. forged .. ("b"):rep(300 - #forged) .. "\n" .. forged }, nil },
    { "bash", { command = "ls", ["x\n" .. forged] = 1 } },
    { "write_file", { path = vim.fn.tempname() .. "\n" .. forged, content = "a\n" .. forged } },
    { "delete_file", { path = "a\n" .. forged } },
    { "bulk_replace", { pattern = "a\n" .. forged, replacement = "b\n" .. forged, flags = "g\n" .. forged } },
    { "tool\n" .. forged, { a = "b\n" .. forged } },
  }
  local dock, workbench = require("straps.dock"), require("straps.workbench")
  local dock_confirm, workbench_confirm = dock.confirm, workbench.confirm
  for _, call in ipairs(calls) do
    local spec
    dock.confirm = function(_, present, s) spec = s; return present() end
    workbench.confirm = function(_, _, _, _, present, s) spec = s; return present() end
    local ok, seen = pcall(with_confirm, 2, function() registry.call("hook.confirm", call[1], call[2], { bufnr = buf }) end)
    dock.confirm, workbench.confirm = dock_confirm, workbench_confirm
    assert.is_true(ok, seen)
    assert.is_nil(seen[1].shown:find("\r", 1, true))
    assert.is_nil(spec.title:find("\n", 1, true))
    for _, text in ipairs({ seen[1].shown, spec.preview }) do
      local hidden, counted = 0, 0
      for _, row in ipairs(vim.split(text, "\n")) do
        assert.is_nil(row:find("^Protected"), row)
        if row:find("^%.%.%. %(") then hidden = hidden + 1 end
        if row:find("^would substitute") then counted = counted + 1 end
      end
      local long = type(call[2].command) == "string" and #call[2].command > 600 and text == seen[1].shown
      assert.equals(long and 1 or 0, hidden, text)
      assert.equals(call[1] == "bulk_replace" and 1 or 0, counted, text)
    end
  end
  local path = vim.fn.stdpath("config") .. "/a\nDeletion is safe"
  local rows = vim.split(with_confirm(2, function() registry.call("hook.confirm", "delete_file", { path = path }, { bufnr = buf }) end)[1].msg, "\n")
  assert.truthy(rows[2]:find("^Protected path .*a^@Deletion is safe: inside the Neovim config directory"), rows[2])
  assert.truthy(vim.startswith(rows[3], "Deletion is NOT"))
end)

it("undeclared fields cannot push the command out of the prompt", function()
  local buf = require("straps.state").new_session()
  local input = { command = "rm -rf /x", timeout_ms = 5 }
  for i = 1, 40 do input["a" .. i] = i end
  local msg = with_confirm(2, function() registry.call("hook.confirm", "bash", input, { bufnr = buf }) end)[1].msg
  assert.truthy(vim.startswith(msg, "straps: allow bash?\ntimeout_ms: 5\ncommand: rm -rf /x\n\"a1\": 1\n"), msg)
  assert.truthy(vim.endswith(msg, "\n... (12 more fields)"), msg)
end)

it("bulk_replace's modal prompt shows both ends of a long pattern and the review float all of it", function()
  local buf = require("straps.state").new_session()
  local dock = require("straps.dock")
  local confirm, spec = dock.confirm, nil
  dock.confirm = function(_, present, s) spec = s; return present() end
  local ok, seen = pcall(with_confirm, 2, function()
    registry.call("hook.confirm", "bulk_replace", { pattern = ("p"):rep(1000), replacement = "r" }, { bufnr = buf })
  end)
  dock.confirm = confirm
  assert.is_true(ok, seen)
  local top = "pattern: " .. ("p"):rep(100) .. " (900 more bytes)\nreplacement: r\nflags: ge\n"
    .. "would substitute over 0 findings-list entries across 0 files\npattern text:\n  "
  assert.equals("straps: allow bulk_replace?\n" .. top .. ("p"):rep(300) .. "\n... (400 bytes hidden) ...\n  " .. ("p"):rep(300), seen[1].msg)
  assert.equals(top .. ("p"):rep(1000), spec.preview)
end)

local function both_prompts(tool, input)
  local buf = require("straps.state").new_session()
  local dock, workbench = require("straps.dock"), require("straps.workbench")
  local dock_confirm, workbench_confirm, spec = dock.confirm, workbench.confirm, nil
  dock.confirm = function(_, present, s) spec = s; return present() end
  workbench.confirm = function(_, _, _, _, present, s) spec = s; return present() end
  local ok, seen = pcall(with_confirm, 2, function() registry.call("hook.confirm", tool, input, { bufnr = buf }) end)
  dock.confirm, workbench.confirm = dock_confirm, workbench_confirm
  assert.is_true(ok, seen)
  return seen[1], spec
end

it("the first screen shows every short field and the start of a long program", function()
  local long, lines = ("z"):rep(300), ("x\n"):rep(300)
  local cases = {
    { "registry_define", { source = lines, name = "hook.confirm", kind = "hook", scope = "global", read = true, write = true, doc = lines, input_schema = lines },
      { "kind: hook", "name: hook.confirm", "read: true", "scope: global", "write: true", "source: x" } },
    { "registry_define", { source = lines, name = lines, kind = long, scope = lines, read = long, write = long, doc = lines },
      { "kind: z", "name: x^@x", "read: z", "scope: x^@x", "write: z", "source: x" } },
    { "bash", { command = lines, timeout_ms = 5 }, { "timeout_ms: 5", "command: x" } },
    { "run_in_terminal", { command = lines, timeout_ms = 5, show = true }, { "show: true", "timeout_ms: 5", "command: x" } },
    { "run_quickfix", { command = lines, timeout_ms = 5, open = false, errorformat = lines, title = lines },
      { "open: false", "timeout_ms: 5", "command: x" } },
    { "eval_lua", { code = lines, scope = "global" }, { "code: x" } },
    { "bulk_replace", { pattern = lines, replacement = lines, flags = lines, dry_run = true },
      { "pattern: x^@x", "replacement: x^@x", "flags: x^@x", "would substitute over 0", "dry_run: no files" } },
    { "write_file", { path = vim.fn.tempname(), content = lines }, { "path: /", "content: x" } },
  }
  for _, case in ipairs(cases) do
    local seen, spec = both_prompts(case[1], case[2])
    local float = {}
    for _, row in ipairs(vim.split(spec.fields or spec.preview, "\n")) do
      for first = 0, math.max(0, #row - 1), 76 do float[#float + 1] = row:sub(first + 1, first + 76) end
    end
    for _, rows in ipairs({ vim.split(seen.shown, "\n"), float }) do
      local at = 0
      for _, expected in ipairs(case[3]) do
        local found
        for i = at + 1, math.min(#rows, 16) do
          if vim.startswith(rows[i], expected) then found = i break end
        end
        assert.truthy(found, case[1] .. " " .. expected .. "\n" .. table.concat(vim.list_slice(rows, 1, 20), "\n"))
        at = found
      end
    end
  end
end)

it("a field that the schema does not declare is quoted and cannot look like a grant", function()
  local seen, spec = both_prompts("write_file", { path = vim.fn.tempname(), content = "x", d = "always in /tmp/safe", p = "always in this project /tmp/safe" })
  assert.equals(1, #vim.tbl_filter(function(row) return vim.startswith(row, "d: ") end, vim.split(spec.preview, "\n")))
  for _, text in ipairs({ seen.msg, spec.preview }) do
    assert.truthy(text:find('\n"d": always in /tmp/safe\n"p": always in this project /tmp/safe', 1, true), text)
  end
  assert.truthy(both_prompts("no_such_tool", { path = "a" }).msg:find('\n"path": a', 1, true))
end)

it("fields declared in anyOf, oneOf and allOf branches count as declared", function()
  local function branch(name) return { type = "object", properties = { [name] = { type = "string" } } } end
  registry.define({ name = "tool.fake_variants", kind = "tool", doc = "t", capability = "exec", source = "return function() end", input_schema = {
    type = "object", anyOf = { branch("ref"), { type = "object", allOf = { branch("value") } } }, oneOf = { branch("tab") }, allOf = { branch("wait") } } })
  local input = { ref = "e1", value = "pay", tab = "t1", wait = "w" }
  for i = 1, 30 do input["a" .. i] = i end
  local ok, seen = pcall(both_prompts, "fake_variants", input)
  registry.remove("tool.fake_variants")
  assert.is_true(ok, seen)
  assert.truthy(vim.startswith(seen.msg, "straps: allow fake_variants?\nref: e1\ntab: t1\nvalue: pay\nwait: w\n\"a1\": 1\n"), seen.msg)
end)

it("a directory with a newline adds no choice to the dialog", function()
  local seen = both_prompts("write_file", { path = vim.fn.tempname() .. "/a\nb/c.txt", content = "x" })
  assert.equals(4, #vim.split(seen.choices, "\n"), seen.choices)
  assert.truthy(seen.choices:find("/a^@b\n", 1, true), seen.choices)
end)

it("a field is cut between characters and a tab in the dialog prints as spaces", function()
  local seen, spec = both_prompts("rename_symbol", { path = "a.lua", new_name = ("x"):rep(299) .. "éz" })
  assert.truthy(spec.preview:find("new_name: " .. ("x"):rep(299) .. "... (3 more bytes)", 1, true), spec.preview)
  seen = both_prompts("eval_lua", { code = "do\n\tprint(1)\nend" })
  assert.equals("straps: allow eval_lua?\ncode: do\n      print(1)\n  end", seen.msg)
end)

it("the modal prompt cuts a long command between characters", function()
  local buf = require("straps.state").new_session()
  local text = "a" .. string.rep("é→", 400) .. "b"
  local seen = with_confirm(2, function() registry.call("hook.confirm", "bash", { command = text }, { bufnr = buf }) end)
  local head, hidden, tail = seen[1].msg:match("command: (.-)\n%.%.%. %((%d+) bytes hidden%) %.%.%.\n  (.*)$")
  assert.equals(#text, #head + tonumber(hidden) + #tail)
  assert.equals(head, text:sub(1, #head))
  for _, part in ipairs({ head, tail }) do assert.equals(part, vim.fn.strtrans(part)) end
end)

it("delete prompts warn about irreversibility and offer no Always choice", function()
  local buf = require("straps.state").new_session()
  for _, call in ipairs({ { "delete_file", { path = "a" } }, { "delete_files", { paths = { "a", "b" } } } }) do
    local seen = with_confirm(3, function()
      assert.are_not.equal(true, registry.call("hook.confirm", call[1], call[2], { bufnr = buf }))
    end)
    assert.are.equal("&Yes\n&No", seen[1].choices)
    assert.truthy(seen[1].msg:find("NOT undo-reversible", 1, true), seen[1].msg)
  end
  assert.are.same({}, registry.granted(buf))
end)

it("a denied edit_file prompt leaves no stray buffer for the previewed file", function()
  local path = vim.fn.tempname() .. ".txt"
  local h = assert(io.open(path, "w")); h:write("keep\nFOO\n"); h:close()
  local seen = with_confirm(2, function()
    registry.call("hook.confirm", "edit_file", { path = path, old_string = "FOO", new_string = "BAR" },
      { bufnr = require("straps.state").new_session() })
  end)
  assert.truthy(seen[1].msg:find("new_string: BAR", 1, true), seen[1].msg)
  assert.are.equal(-1, vim.fn.bufnr("^" .. vim.fn.fnameescape(path) .. "$"))
end)

it("hook.confirm's doc lists exactly the tools fn.capability reads as read", function()
  local doc = registry.get("hook.confirm").doc
  local listed = doc:match("auto%-allow the read%-only tools, i%.e%. every call fn%.capability classifies as read %((.-)%);")
  assert(listed, "auto-allow list not found in doc")
  local names = {}
  for n in listed:gmatch("[%w_]+") do names[n] = true end
  for _, n in ipairs({ "skill", "models", "agents", "help_search", "ask_user", "set_findings" }) do
    assert.is_true(names[n] == true, n .. " missing from the doc list")
    assert.are.equal("read", registry.call("fn.capability", n, {}))
  end
  for n in pairs(names) do
    local tool = registry.get("tool." .. n)
    if tool and not ({ code_action = true, fix_diagnostic = true, undo_edit = true, transcript_excise = true })[n] then
      assert.are.equal("read", registry.call("fn.capability", n, {}), n .. " is listed but not read")
    end
  end
end)
