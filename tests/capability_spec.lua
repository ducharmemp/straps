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
    seen[#seen + 1] = { msg = msg, choices = choices }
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
