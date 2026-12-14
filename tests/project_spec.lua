-- Project registry tests: .straps.lua discovery, direnv-style trust
-- (confirm gate, sha256 trust store, in-memory once-per-content guard),
-- append-only seq ordering of project-defined tools, and the
-- ui.open_session() auto-load path. Also the GLOBAL corpus
-- (stdpath("config")/straps/init.lua): cwd-independent, trusted implicitly,
-- loaded once per session.
-- Run: busted tests/project_spec.lua

-- :p makes root absolute: this suite cd's into tempdirs before some modules
-- (straps.state) are first required, so a cwd-relative package.path would
-- break resolution mid-test.
local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(here, ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

-- Runs `fn` at test time, in document order with the surrounding `it`s (the
-- old runner executed cases inline; busted collects first, then runs).
local function step(fn)
  local info = debug.getinfo(fn, "S")
  describe("step@" .. info.short_src .. ":" .. info.linedefined, function() setup(fn) end)
end


local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
-- Canonicalize: macOS tempname() returns /var/... but load_project_registry
-- finds .straps.lua upward from getcwd(), which resolves the /var ->
-- /private/var symlink, so the trust store is keyed by canonical paths.
tmp = assert(vim.uv.fs_realpath(tmp))

-- Redirect the data dir so the ui case's DEFAULT trust store lands in the
-- tempdir, never in the user's real stdpath("data").
vim.env.XDG_DATA_HOME = tmp .. "/xdg"
assert(vim.fn.stdpath("data"):find(tmp, 1, true) == 1,
  "stdpath('data') did not follow XDG_DATA_HOME; refusing to touch the real data dir")

local straps = require("straps").setup({})
-- Hermetic: durable sessions write under a throwaway dir (independent of the
-- XDG_DATA_HOME redirect above), never the real data dir.
straps.config.session_dir = vim.fn.tempname()
local registry = require("straps.registry")

local orig_cwd = vim.fn.getcwd()
local function cd(dir)
  vim.cmd("cd " .. vim.fn.fnameescape(dir))
end

local function write_file(path, text)
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end

local function read_file(path)
  local f = assert(io.open(path, "r"))
  local text = f:read("*a")
  f:close()
  return text
end

local store = tmp .. "/store/trusted.json"

-- The project file: a counter global (proves how many times it executed)
-- plus a marker fn and a marker tool.
local MARKER_SRC = [[
_G.STRAPS_PROJ_COUNT = (_G.STRAPS_PROJ_COUNT or 0) + 1
require("straps.registry").define({
  name = "fn.project_marker", kind = "fn", doc = "test: project marker",
  source = "return function() return 'project-marker' end",
})
require("straps.registry").define({
  name = "tool.project_tool", kind = "tool", capability = "agent_tool", doc = "test: project tool",
  source = "return function() return 'project-tool' end",
})
]]

-- ---------------------------------------------------------------- no file
it("no .straps.lua anywhere upward: false, 'none', no error", function()
  local bare = tmp .. "/bare/deep/inside"
  vim.fn.mkdir(bare, "p")
  cd(bare)
  local ok, loaded, info = pcall(straps.load_project_registry, { store_path = store })
  cd(orig_cwd)
  assert(ok, "load_project_registry threw: " .. tostring(loaded))
  assert(loaded == false, "expected loaded=false, got " .. tostring(loaded))
  assert(type(info) == "string" and info:find("none", 1, true),
    "expected 'none'-ish info, got " .. tostring(info))
end)

-- ------------------------------------------------------- untrusted headless
local proj
step(function()
  proj = tmp .. "/proj"
  vim.fn.mkdir(proj, "p")
  write_file(proj .. "/.straps.lua", MARKER_SRC)
end)

it("untrusted file + headless confirm (0): not executed, no error", function()
  cd(proj)
  local ok, loaded, info = pcall(straps.load_project_registry, { store_path = store })
  cd(orig_cwd)
  assert(ok, "load_project_registry threw: " .. tostring(loaded))
  assert(loaded == false, "untrusted content must not load, info: " .. tostring(info))
  assert(registry.get("fn.project_marker") == nil, "marker entry defined despite no trust")
  assert((_G.STRAPS_PROJ_COUNT or 0) == 0, "project file executed despite no trust")
end)

-- ---------------------------------------------------------------- trust_all
it("opts.trust_all executes and records path + hash in the store", function()
  cd(proj)
  local loaded, info = straps.load_project_registry({ trust_all = true, store_path = store })
  cd(orig_cwd)
  assert(loaded == true, "trust_all load failed: " .. tostring(info))
  assert(registry.get("fn.project_marker"), "marker entry missing after trusted load")
  assert(_G.STRAPS_PROJ_COUNT == 1,
    "expected exactly 1 execution, got " .. tostring(_G.STRAPS_PROJ_COUNT))
  local decoded = vim.json.decode(read_file(store))
  local abs = vim.fn.fnamemodify(proj .. "/.straps.lua", ":p")
  assert(decoded[abs], "store has no entry for " .. abs .. ": " .. vim.inspect(decoded))
  assert(decoded[abs] == vim.fn.sha256(MARKER_SRC),
    "stored hash does not match the file content's sha256")
end)

-- ------------------------------------------------------- once-per-content
it("second call without trust_all: trusted via store, once-guard skips re-exec", function()
  cd(proj)
  local loaded, info = straps.load_project_registry({ store_path = store })
  cd(orig_cwd)
  assert(loaded == true, "hash matches the store; expected loaded=true, got: " .. tostring(info))
  assert(_G.STRAPS_PROJ_COUNT == 1,
    "same content must execute at most once per session, got "
      .. tostring(_G.STRAPS_PROJ_COUNT) .. " executions")
end)

-- ------------------------------------------------------------ changed file
it("changed content is untrusted again: not executed", function()
  write_file(proj .. "/.straps.lua", MARKER_SRC .. "\n-- edited after trust\n")
  cd(proj)
  local ok, loaded, info = pcall(straps.load_project_registry, { store_path = store })
  cd(orig_cwd)
  assert(ok, "load_project_registry threw: " .. tostring(loaded))
  assert(loaded == false, "changed content must not load silently, info: " .. tostring(info))
  assert(_G.STRAPS_PROJ_COUNT == 1,
    "changed content executed without confirmation; count = " .. tostring(_G.STRAPS_PROJ_COUNT))
end)

it("trust_all does not record a hash when .straps.lua fails to execute", function()
  local bad = tmp .. "/badproj"
  vim.fn.mkdir(bad, "p")
  local bad_src = "error('boom during project load')\n"
  write_file(bad .. "/.straps.lua", bad_src)
  cd(bad)
  local loaded = straps.load_project_registry({ trust_all = true, store_path = store })
  cd(orig_cwd)
  assert(loaded == false, "broken project file should not load")
  local decoded = vim.json.decode(read_file(store))
  local abs = vim.fn.fnamemodify(bad .. "/.straps.lua", ":p")
  assert(decoded[abs] == nil, "failed project file was recorded as trusted")
end)

-- ------------------------------------------------------------ seq ordering
it("project-defined tool lands AFTER builtins in names_by_seq order", function()
  local names = registry.names_by_seq("tool")
  local idx_read, idx_proj
  for i, name in ipairs(names) do
    if name == "tool.read_file" then idx_read = i end
    if name == "tool.project_tool" then idx_proj = i end
  end
  assert(idx_read, "builtin tool.read_file missing from names_by_seq")
  assert(idx_proj, "tool.project_tool missing from names_by_seq")
  assert(idx_proj > idx_read, "project tool must come after builtins (append-only)")
  assert(names[#names] == "tool.project_tool",
    "project tool should be LAST, got order: " .. table.concat(names, ","))
end)

-- --------------------------------------------------------------- ui path
it("ui.open_session() loads a trusted .straps.lua from cwd", function()
  local uiproj = tmp .. "/uiproj"
  vim.fn.mkdir(uiproj, "p")
  local ui_src = [[
_G.STRAPS_UI_COUNT = (_G.STRAPS_UI_COUNT or 0) + 1
require("straps.registry").define({
  name = "fn.ui_marker", kind = "fn", doc = "test: ui marker",
  source = "return function() return 'ui-marker' end",
})
]]
  write_file(uiproj .. "/.straps.lua", ui_src)
  -- Pre-seed the DEFAULT trust store (under the redirected XDG_DATA_HOME)
  -- with this content's hash, so open_session loads without a confirm.
  local default_store = vim.fn.stdpath("data") .. "/straps/trusted.json"
  vim.fn.mkdir(vim.fn.fnamemodify(default_store, ":h"), "p")
  local abs = vim.fn.fnamemodify(uiproj .. "/.straps.lua", ":p")
  write_file(default_store, vim.json.encode({ [abs] = vim.fn.sha256(ui_src) }))

  cd(uiproj)
  local ok, err = pcall(function()
    local bufnr = require("straps.ui").open_session()
    assert(vim.api.nvim_buf_is_valid(bufnr), "open_session returned an invalid buffer")
  end)
  cd(orig_cwd)
  assert(ok, "open_session threw: " .. tostring(err))
  assert(registry.get("fn.ui_marker"), "ui marker entry missing after open_session")
  assert(_G.STRAPS_UI_COUNT == 1,
    "expected exactly 1 execution via open_session, got " .. tostring(_G.STRAPS_UI_COUNT))
end)

-- ==================================================================
-- Global corpus (stdpath("config")/straps/init.lua): cwd-independent,
-- trusted implicitly (user's own config dir), loaded once per session.
-- ==================================================================

local GLOBAL_SRC
step(function()
  GLOBAL_SRC = [[
_G.STRAPS_GLOBAL_COUNT = (_G.STRAPS_GLOBAL_COUNT or 0) + 1
require("straps.registry").define({
  name = "skill.global_marker", kind = "skill", doc = "test: global skill",
  source = "the global corpus skill body",
})
require("straps.registry").define({
  name = "tool.global_tool", kind = "tool", capability = "agent_tool", doc = "test: global tool",
  source = "return function() return 'global-tool' end",
})
]]
end)

it("missing global file: false, 'none', no error, no execution", function()
  local ok, loaded, info = pcall(straps.load_global_registry,
    { path = tmp .. "/nope/straps/init.lua" })
  assert(ok, "load_global_registry threw: " .. tostring(loaded))
  assert(loaded == false, "expected loaded=false for missing file, got " .. tostring(loaded))
  assert(type(info) == "string" and info:find("none", 1, true),
    "expected 'none'-ish info, got " .. tostring(info))
  assert(registry.get("skill.global_marker") == nil, "marker defined despite missing file")
end)

local gpath
step(function()
  gpath = tmp .. "/globalcfg/straps/init.lua"
  vim.fn.mkdir(vim.fn.fnamemodify(gpath, ":h"), "p")
  write_file(gpath, GLOBAL_SRC)
end)

it("present global file loads without any trust prompt", function()
  local loaded, info = straps.load_global_registry({ path = gpath })
  assert(loaded == true, "global load failed: " .. tostring(info))
  assert(registry.get("skill.global_marker"), "global skill missing after load")
  assert(registry.get("tool.global_tool"), "global tool missing after load")
  assert(_G.STRAPS_GLOBAL_COUNT == 1,
    "expected exactly 1 execution, got " .. tostring(_G.STRAPS_GLOBAL_COUNT))
end)

it("global corpus does not depend on cwd (loads from a bare dir)", function()
  local bare = tmp .. "/bare2/deep"
  vim.fn.mkdir(bare, "p")
  -- Reset the once-guard by pointing at a fresh copy at a new path.
  local gpath2 = tmp .. "/globalcfg2/straps/init.lua"
  vim.fn.mkdir(vim.fn.fnamemodify(gpath2, ":h"), "p")
  write_file(gpath2, GLOBAL_SRC)
  cd(bare)
  local loaded = straps.load_global_registry({ path = gpath2 })
  cd(orig_cwd)
  assert(loaded == true, "global corpus must load regardless of cwd")
  assert(_G.STRAPS_GLOBAL_COUNT == 2,
    "fresh path should execute again, got " .. tostring(_G.STRAPS_GLOBAL_COUNT))
end)

it("once-per-session guard: same path does not re-execute", function()
  local loaded, info = straps.load_global_registry({ path = gpath })
  assert(loaded == true, "expected loaded=true from once-guard, got " .. tostring(info))
  assert(info:find("already loaded", 1, true), "expected 'already loaded' info, got " .. tostring(info))
  assert(_G.STRAPS_GLOBAL_COUNT == 2,
    "same path must execute at most once per session, got " .. tostring(_G.STRAPS_GLOBAL_COUNT))
end)

it("broken global file: no throw, not marked loaded (retried next session)", function()
  local bad = tmp .. "/badglobal/straps/init.lua"
  vim.fn.mkdir(vim.fn.fnamemodify(bad, ":h"), "p")
  write_file(bad, "error('boom during global load')\n")
  local ok, loaded = pcall(straps.load_global_registry, { path = bad })
  assert(ok, "load_global_registry threw on a broken file: " .. tostring(loaded))
  assert(loaded == false, "broken global file should not report loaded")
  -- Fix the file and confirm the once-guard did NOT swallow the retry.
  write_file(bad, "_G.STRAPS_GLOBAL_FIXED = true\n")
  local loaded2 = straps.load_global_registry({ path = bad })
  assert(loaded2 == true, "fixed global file must load on retry (not blocked by the guard)")
  assert(_G.STRAPS_GLOBAL_FIXED == true, "fixed global file did not execute on retry")
end)

-- ==================================================================
-- Load order: ui.open_session loads both registries BEFORE
-- state.new_session builds the system prompt, so entries from either file
-- reach the FIRST session's prompt. A fresh headless Neovim gives clean
-- once-guards and a real stdpath("config").
-- ==================================================================
it("open_session's system prompt includes skills from init.lua and .straps.lua", function()
  local base = tmp .. "/order"
  local cfg = base .. "/xdg_config"
  local proj = base .. "/proj"
  vim.fn.mkdir(cfg .. "/nvim/straps", "p")
  vim.fn.mkdir(proj, "p")
  write_file(cfg .. "/nvim/straps/init.lua", [[
require("straps.registry").define({ name = "skill.order_global", kind = "skill",
  doc = "order-global-doc", source = "g" })
require("straps.registry").define({ name = "skill.order_both", kind = "skill",
  doc = "order-both-from-global", source = "g" })
]])
  local proj_src = [[
require("straps.registry").define({ name = "skill.order_project", kind = "skill",
  doc = "order-project-doc", source = "p" })
require("straps.registry").define({ name = "skill.order_both", kind = "skill",
  doc = "order-both-from-project", source = "p" })
]]
  write_file(proj .. "/.straps.lua", proj_src)
  local data = base .. "/xdg_data"
  vim.fn.mkdir(data .. "/nvim/straps", "p")
  write_file(data .. "/nvim/straps/trusted.json",
    vim.json.encode({ [vim.fn.fnamemodify(proj .. "/.straps.lua", ":p")] = vim.fn.sha256(proj_src) }))
  local out_file = base .. "/prompt.txt"
  write_file(base .. "/run.lua", ([[
local ok, err = pcall(function()
  require("straps").setup({ session_dir = %q, skill_discovery = false })
  local b = require("straps.ui").open_session()
  local f = assert(io.open(%q, "w"))
  f:write(table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n"))
  f:close()
end)
if not ok then
  io.stderr:write(tostring(err) .. "\n")
  vim.cmd("cquit 1")
end
vim.cmd("qall!")
]]):format(base .. "/sessions", out_file))
  vim.fn.mkdir(base .. "/home", "p")
  local res = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE",
    "--cmd", "set rtp^=" .. vim.fn.fnameescape(root),
    "-c", "luafile " .. vim.fn.fnameescape(base .. "/run.lua") },
    { cwd = proj, text = true,
      env = { HOME = base .. "/home", NVIM_APPNAME = "nvim", XDG_CONFIG_HOME = cfg, XDG_DATA_HOME = data,
        XDG_STATE_HOME = base .. "/xdg_state" } }):wait(30000)
  assert(res.code == 0, "child nvim failed (code " .. tostring(res.code) .. "): " .. tostring(res.stderr))
  local prompt = read_file(out_file)
  assert(prompt:find("- skill.order_both: order-both-from-project", 1, true),
    ".straps.lua must load after init.lua so its entry wins")
  assert(prompt:find("- skill.order_global: order-global-doc", 1, true),
    "init.lua skill missing from the first session's prompt")
  assert(prompt:find("- skill.order_project: order-project-doc", 1, true),
    ".straps.lua skill missing from the first session's prompt")
end)

local promote_root, promote_store, session_buf
local function promote_tool(name, body)
  registry.define({ name = name, kind = "tool", capability = "lua", doc = "test: promoted", source = body }, { scope = session_buf })
end
local function yes() return true end

step(function()
  promote_root = tmp .. "/promote"
  vim.fn.mkdir(promote_root .. "/.git", "p")
  vim.fn.mkdir(promote_root .. "/sub", "p")
  promote_store = tmp .. "/promote-store/trusted.json"
  session_buf = vim.api.nvim_create_buf(false, true)
  vim.b[session_buf].straps_session = true
end)

it("promote creates .straps.lua at the project root, trusts it, and defines the tool globally", function()
  promote_tool("tool.promo_one", "return function() return 'promo-one' end")
  cd(promote_root .. "/sub")
  local seen
  local ok, msg = straps.promote(session_buf, "tool.promo_one", {
    store_path = promote_store, confirm = function(target, rendered) seen = { target, rendered }; return true end,
  })
  cd(orig_cwd)
  local target = promote_root .. "/.straps.lua"
  assert.is_true(ok, msg)
  assert.are.equal(target, seen[1])
  assert.truthy(seen[2]:find('name = "tool.promo_one"', 1, true))
  local text = read_file(target)
  assert.truthy(text:find("return 'promo-one'", 1, true))
  assert.are.equal(vim.fn.sha256(text), vim.json.decode(read_file(promote_store))[target])
  local global = registry.get("tool.promo_one")
  assert.is_nil(global.scope)
  assert.are.equal("promo-one", registry.call("tool.promo_one", {}, {}))
  cd(promote_root)
  local loaded, info = straps.load_project_registry({ store_path = promote_store })
  cd(orig_cwd)
  assert.is_true(loaded, info)
  assert.truthy(info:find("already loaded", 1, true), info)
end)

it("a second promotion appends after the first, re-trusts the file, and the file redefines both tools", function()
  promote_tool("tool.promo_two", "return function() return 'promo-two' end")
  cd(promote_root)
  local ok, msg = straps.promote(session_buf, "tool.promo_two", { store_path = promote_store, confirm = yes })
  cd(orig_cwd)
  assert.is_true(ok, msg)
  local text = read_file(promote_root .. "/.straps.lua")
  local a, b = text:find('name = "tool.promo_one"', 1, true), text:find('name = "tool.promo_two"', 1, true)
  assert.truthy(a and b and a < b, text)
  assert.are.equal(vim.fn.sha256(text), vim.json.decode(read_file(promote_store))[promote_root .. "/.straps.lua"])
  local chunk = assert(load(text))
  registry.remove("tool.promo_one", { scope = "global" })
  registry.remove("tool.promo_two", { scope = "global" })
  chunk()
  assert.are.equal("promo-one", registry.call("tool.promo_one", {}, {}))
  assert.are.equal("promo-two", registry.call("tool.promo_two", {}, {}))
end)

it("promote refuses a file that already defines the name, an untrusted file, and a cancelled review", function()
  cd(promote_root)
  local ok, msg = straps.promote(session_buf, "tool.promo_two", { store_path = promote_store, confirm = yes })
  assert.is_false(ok)
  assert.truthy(msg:find("tool.promo_two already has a global definition", 1, true), msg)
  local path = promote_root .. "/.straps.lua"
  local trusted = read_file(path)
  write_file(path, trusted .. "\n-- name='tool.promo_hand'\n"
    .. "require('straps.registry').define{ name='tool.promo_hand', kind='tool', capability='agent_tool', source='return function() end' }\n")
  local store = vim.json.decode(read_file(promote_store))
  store[path] = vim.fn.sha256(read_file(path))
  write_file(promote_store, vim.json.encode(store))
  promote_tool("tool.promo_hand", "return function() end")
  ok, msg = straps.promote(session_buf, "tool.promo_hand", { store_path = promote_store, confirm = yes })
  assert.is_false(ok)
  assert.truthy(msg:find("already defines tool.promo_hand", 1, true), msg)
  promote_tool("tool.promo_three", "return function() return 3 end")
  ok, msg = straps.promote(session_buf, "tool.promo_three", { store_path = promote_store, confirm = function() return false end })
  assert.is_false(ok)
  assert.are.equal("cancelled", msg)
  local before = read_file(path)
  write_file(path, before .. "\n-- hand edit\n")
  ok, msg = straps.promote(session_buf, "tool.promo_three", { store_path = promote_store, confirm = yes })
  cd(orig_cwd)
  assert.is_false(ok)
  assert.truthy(msg:find("is not trusted in its current content", 1, true), msg)
  assert.are.equal(before .. "\n-- hand edit\n", read_file(path))
end)

it("promote refuses names that are not this session's tool or skill", function()
  registry.define({ name = "tool.promo_global", kind = "tool", capability = "agent_tool", source = "return function() end" }, { scope = "global" })
  registry.define({ name = "fn.promo_fn", kind = "fn", source = "return function() end" }, { scope = session_buf })
  local ok, msg = straps.promote(session_buf, "tool.promo_global", { store_path = promote_store, confirm = yes })
  assert.is_false(ok)
  assert.are.equal("tool.promo_global is not defined in this session", msg)
  ok, msg = straps.promote(session_buf, "fn.promo_fn", { store_path = promote_store, confirm = yes })
  assert.is_false(ok)
  assert.truthy(msg:find("tool.* or skill.*", 1, true), msg)
  local names = straps.promotable(session_buf)
  assert.truthy(vim.tbl_contains(names, "tool.promo_three"), vim.inspect(names))
  assert.falsy(vim.tbl_contains(names, "tool.promo_global"), vim.inspect(names))
  assert.falsy(vim.tbl_contains(names, "fn.promo_fn"), vim.inspect(names))
end)

it("promote with global appends a session skill to the global corpus without a trust record", function()
  registry.define({ name = "skill.promo_skill", kind = "skill", doc = "test: skill", source = "skill body" }, { scope = session_buf })
  local corpus = tmp .. "/promote-config/straps/init.lua"
  local ok, msg = straps.promote(session_buf, "skill.promo_skill",
    { global = true, path = corpus, store_path = promote_store, confirm = yes })
  assert.is_true(ok, msg)
  assert.truthy(read_file(corpus):find('name = "skill.promo_skill"', 1, true))
  assert.is_nil(vim.json.decode(read_file(promote_store))[corpus])
  assert.are.equal("skill body", registry.call("skill.promo_skill"))
end)

it("promote shows the exact text it appends", function()
  promote_tool("tool.promo_exact", "return function() return 'exact' end")
  local root = tmp .. "/promote-exact"
  vim.fn.mkdir(root .. "/.git", "p")
  cd(root)
  local shown
  local ok, msg = straps.promote(session_buf, "tool.promo_exact",
    { store_path = promote_store, confirm = function(_, r) shown = r; return true end })
  cd(orig_cwd)
  assert.is_true(ok, msg)
  assert.are.equal(shown .. "\n", read_file(root .. "/.straps.lua"))
end)

it("promote refuses protected names and names with a global definition, writing nothing", function()
  local root = tmp .. "/promote-builtin"
  vim.fn.mkdir(root .. "/.git", "p")
  cd(root)
  promote_tool("tool.registry_define", "return function() return 'x' end")
  local ok, msg = straps.promote(session_buf, "tool.registry_define", { store_path = promote_store, confirm = yes })
  assert.is_false(ok)
  assert.truthy(msg:find("is protected", 1, true), msg)
  registry.define({ name = "tool.promo_shadowed", kind = "tool", capability = "agent_tool", source = "return function() return 'g' end" }, { scope = "global" })
  promote_tool("tool.promo_shadowed", "return function() return 's' end")
  ok, msg = straps.promote(session_buf, "tool.promo_shadowed", { store_path = promote_store, confirm = yes })
  cd(orig_cwd)
  assert.is_false(ok)
  assert.truthy(msg:find("already has a global definition", 1, true), msg)
  assert.are.equal(0, vim.fn.filereadable(root .. "/.straps.lua"))
  registry.remove("tool.registry_define", { scope = session_buf })
end)

it("promote writes nothing when a define guard vetoes the global definition", function()
  local root = tmp .. "/promote-veto"
  vim.fn.mkdir(root .. "/.git", "p")
  promote_tool("tool.promo_vetoed", "return function() end")
  local real_define = registry.define
  registry.define = function(spec, o)
    if spec.name == "tool.promo_vetoed" and not (o and o.scope) then error("vetoed by test", 0) end
    return real_define(spec, o)
  end
  cd(root)
  local ok, msg = straps.promote(session_buf, "tool.promo_vetoed", { store_path = promote_store, confirm = yes })
  cd(orig_cwd)
  registry.define = real_define
  assert.is_false(ok)
  assert.truthy(msg:find("nothing written: vetoed by test", 1, true), msg)
  assert.are.equal(0, vim.fn.filereadable(root .. "/.straps.lua"))
end)

it("promote refuses an unreadable or symlinked target and a file changed during the review", function()
  local root = tmp .. "/promote-files"
  vim.fn.mkdir(root .. "/.git", "p")
  local path = root .. "/.straps.lua"
  promote_tool("tool.promo_files", "return function() end")
  write_file(root .. "/real.lua", "-- real\n")
  vim.uv.fs_symlink(root .. "/real.lua", path)
  cd(root)
  local ok, msg = straps.promote(session_buf, "tool.promo_files", { store_path = promote_store, confirm = yes })
  assert.is_false(ok)
  assert.truthy(msg:find("is not a regular file (link)", 1, true), msg)
  os.remove(path)
  write_file(path, "-- precious\n")
  local store = vim.json.decode(read_file(promote_store))
  store[path] = vim.fn.sha256("-- precious\n")
  write_file(promote_store, vim.json.encode(store))
  vim.uv.fs_chmod(path, 0)
  ok, msg = straps.promote(session_buf, "tool.promo_files", { store_path = promote_store, confirm = yes })
  vim.uv.fs_chmod(path, 384)
  assert.is_false(ok)
  assert.truthy(msg:find("cannot read", 1, true), msg)
  assert.are.equal("-- precious\n", read_file(path))
  ok, msg = straps.promote(session_buf, "tool.promo_files", { store_path = promote_store, confirm = function()
    write_file(path, "-- precious\n-- edited during review\n")
    return true
  end })
  cd(orig_cwd)
  assert.is_false(ok)
  assert.truthy(msg:find("changed during the review", 1, true), msg)
  assert.are.equal("-- precious\n-- edited during review\n", read_file(path))
  assert.is_nil(registry.get("tool.promo_files"))
end)

it("promote keeps the target's mode and leaves a trusted-but-unloaded file loadable", function()
  local root = tmp .. "/promote-unloaded"
  vim.fn.mkdir(root .. "/.git", "p")
  local path = root .. "/.straps.lua"
  local existing = 'require("straps.registry").define({ name = "skill.promo_existing", kind = "skill", doc = "d", source = "existing" })\n'
  write_file(path, existing)
  vim.uv.fs_chmod(path, 384)
  local store = vim.json.decode(read_file(promote_store))
  store[path] = vim.fn.sha256(existing)
  write_file(promote_store, vim.json.encode(store))
  promote_tool("tool.promo_unloaded", "return function() return 'u' end")
  cd(root)
  local ok, msg = straps.promote(session_buf, "tool.promo_unloaded", { store_path = promote_store, confirm = yes })
  assert.is_true(ok, msg)
  assert.are.equal(384, vim.uv.fs_stat(path).mode % 512)
  assert.is_nil(registry.get("skill.promo_existing"))
  local loaded, info = straps.load_project_registry({ store_path = promote_store })
  cd(orig_cwd)
  assert.is_true(loaded, info)
  assert.truthy(info:find("^loaded"), info)
  assert.are.equal("existing", registry.call("skill.promo_existing"))
end)

it("promote refuses a file that would not compile with the definition appended, and matches names only as a key", function()
  local root = tmp .. "/promote-return"
  vim.fn.mkdir(root .. "/.git", "p")
  local path = root .. "/.straps.lua"
  local existing = "local fullname = 'tool.promo_ret'\nreturn {}\n"
  write_file(path, existing)
  local store = vim.json.decode(read_file(promote_store))
  store[path] = vim.fn.sha256(existing)
  write_file(promote_store, vim.json.encode(store))
  promote_tool("tool.promo_ret", "return function() end")
  cd(root)
  local ok, msg = straps.promote(session_buf, "tool.promo_ret", { store_path = promote_store, confirm = yes })
  cd(orig_cwd)
  assert.is_false(ok)
  assert.truthy(msg:find("would not compile with the definition appended", 1, true), msg)
  assert.are.equal(existing, read_file(path))
  assert.is_nil(registry.get("tool.promo_ret"))
end)
