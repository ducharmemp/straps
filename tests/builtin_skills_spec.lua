-- tests/builtin_skills_spec.lua — the built-in skills registered by straps.skills.
--   busted tests/builtin_skills_spec.lua
-- No network. Each skill is registered, listed and loadable in full, and its snake_case words name registered entries,
-- hooks or allowlisted fields. skill.self_extension catalogs exactly the hooks the code calls or registers, with
-- Fan-out/Single-entry labels and "No default" claims that match the code, its formatter reload call keeps the next
-- edit working with noautoread, and its editor-events section has one entry per User autocmd that lua/ fires.
-- skill.managing_context states rollover.THRESHOLD and the predecessor marker. The skill.guards outline names every
-- command tool, and skill.guards' claim that a guard defined after setup() installs
-- holds. Each doc/straps.txt skill entry starts with the registered doc line; doc/straps.txt lists every skill and
-- states the count. DESIGN.md states the skill count. Every vim.fn and vim.api function the three Neovim skills name
-- exists.
-- skill.inspecting_editor states max_tool_result_bytes' default, eval_lua's category and the child sessions where
-- straps refuses it. Its queries run; the context tool prints an unnamed buffer as "buffer N"; win_findbuf returns
-- every window of a split buffer; its tab expression reads the jumplist of a window on another tab page; nvim_win_call
-- reads another window's option and buffer-local mapping; the scratch buffer fires the events it names and holds global
-- option values; vim.fn.has returns 1 or 0. The verbose-set query names the sourced script for a nested require and an
-- autocmd callback, and "Lua" for a scheduled callback.
-- skill.editing_neovim_config's startup command runs in a nested Neovim with its own XDG directories and environment.
-- MYVIMRC is nil under -u, under VIMINIT and with no init file. Both syntax checks return "ok" or the error without
-- running the code, the load check keeps a long path's file name, and its long string holds text that contains ]]. The
-- startup command exits 0, prints errors from init.lua, VimEnter and a 500 ms callback, prints nothing for a clean
-- startup, writes no shada file and skips straps/init.lua, which runs once per Neovim process. Sourcing an init file
-- reruns its top-level code and leaves required modules loaded. A module reload reruns only that module and duplicates
-- autocmds outside a clearing group.
-- skill.running_checks' compiler snippet returns cargo's errorformat and makeprg and leaves global options and the
-- buffer list unchanged and fires OptionSet, :compiler! changes them, only cargo and decada add autocmds and decada's
-- runs mksession! and changes v:this_session, the makeprg flags and compiler plugins it names exist, spotbugs returns
-- an empty errorformat, and its tool source works from a registered tool with an errorformat that a quoted Lua string
-- rejects. run_quickfix returns no raw output, adds the mismatch note only when the call passes no errorformat, reads
-- the global errorformat, marks timeouts and signals, reports 128+N when the shell survives a killed child, parses
-- stdout first, lists at most 100 entries, resolves existing relative paths against the global cwd and missing ones
-- against the window's. The stream cap, the timeout defaults and the after_write settings match the code.
-- Single-word tool names are checked only against SINGLE_WORD_TOOLS, so a new single-word mention needs an entry there.

local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local straps = require("straps")
straps.config.skill_discovery = false

local registry = require("straps.registry")
require("straps.tools").register()
require("straps.provider").register()
require("straps.editor").register()
require("straps.ui").setup()

local SKILLS = {}
do
  local real = registry.define_default
  registry.define_default = function(spec)
    SKILLS[#SKILLS + 1] = spec.name
    return real(spec)
  end
  local ok, err = pcall(require("straps.skills").register)
  registry.define_default = real
  assert(ok, err)
end

local NOT_TOOLS = {
  call_id = true, find_buf = true, input_schema = true, max_turns = true, no_force_push = true, notify_parent = true,
  on_cancel = true, reply_refs = true, revert_seq = true, steer_queued = true, tool_done = true,
  defer_fn = true, max_tool_result_bytes = true, nvim_buf_call = true, nvim_buf_delete = true,
  nvim_create_buf = true, nvim_get_hl = true, nvim_get_runtime_file = true, nvim_buf_is_valid = true,
  permission_review = true, after_write_diagnostics = true, after_write_diagnostics_ms = true,
  nvim_create_augroup = true, nvim_win_call = true,
  nvim_tabpage_get_number = true, this_session = true, nvim_win_get_tabpage = true, win_findbuf = true, timeout_ms = true,
}

local SINGLE_WORD_TOOLS = {
  ["skill.self_extension"] = { "glob" },
  ["skill.managing_context"] = { "grep" },
  ["skill.choosing_edit_tools"] = { "format", "grep" },
  ["skill.guards"] = { "bash" },
  ["skill.writing_skills"] = { "skill" },
  ["skill.inspecting_editor"] = { "bash", "context", "grep" },
  ["skill.editing_neovim_config"] = { "bash", "grep" },
  ["skill.running_checks"] = { "bash", "diagnostics" },
}

local function read(path)
  local f = assert(io.open(path, "rb"))
  local text = f:read("*a")
  f:close()
  return text
end

local function lua_sources()
  local out = {}
  for _, path in ipairs(vim.fn.globpath(root .. "/lua", "**/*.lua", false, true)) do
    if not path:find("/straps/skills%.lua$") then out[path] = read(path) end
  end
  return out
end

local function hook_bases(text)
  local set = {}
  for base in text:gmatch("hook%.([a-z_]+)") do set[base] = true end
  return set
end

local function sorted_keys(set)
  local list = vim.tbl_keys(set)
  table.sort(list)
  return list
end

local KNOWN_HOOKS = {}
for _, text in pairs(lua_sources()) do
  for base in text:gmatch("[\"']hook%.([a-z_]+)") do KNOWN_HOOKS[base] = true end
end
for _, n in ipairs(registry.names("hook")) do KNOWN_HOOKS[n:match("^hook%.([a-z_]+)")] = true end

it("straps.skills registers eight skills", function()
  assert.are.same({ "skill.self_extension", "skill.managing_context", "skill.choosing_edit_tools", "skill.guards",
    "skill.writing_skills", "skill.inspecting_editor", "skill.editing_neovim_config", "skill.running_checks" }, SKILLS)
end)

for _, name in ipairs(SKILLS) do
  describe(name, function()
    local entry = registry.get(name)

    it("is registered as a skill with a one-line doc", function()
      assert(entry and entry.kind == "skill", name .. " not registered")
      assert(type(entry.doc) == "string" and entry.doc ~= "", name .. " has no doc")
      assert(not entry.doc:find("\n", 1, true), name .. " doc spans lines")
    end)

    it("appears with its doc in the skill tool listing and the # Skills prompt section", function()
      local line = name .. ": " .. entry.doc
      local listing = registry.call("tool.skill", {}, {})
      assert(listing:find(line, 1, true), name .. " missing from listing: " .. listing)
      local prompt = registry.call("fn.system_prompt_skills")
      assert(prompt:find("- " .. line, 1, true), name .. " missing from # Skills: " .. prompt)
    end)

    it("loads its whole prose through tool.skill", function()
      local out = registry.call("tool.skill", { name = name }, {})
      assert(out:find(entry.source, 1, true), name .. " load did not return its prose: " .. out)
    end)

    it("names only registered entries among its snake_case words", function()
      local hooks = hook_bases(entry.source)
      local unknown = {}
      for word in entry.source:gmatch("%f[%w_]([a-z]+_[a-z_]+)%f[^%w_]") do
        local registered = registry.get("tool." .. word) or registry.get("fn." .. word)
          or registry.get("skill." .. word)
        if not registered and not hooks[word] and not NOT_TOOLS[word] then
          unknown[word] = true
        end
      end
      assert.are.same({}, sorted_keys(unknown))
    end)

    it("names only hooks the code calls or registers", function()
      local unknown = {}
      for base in pairs(hook_bases(entry.source)) do
        if not KNOWN_HOOKS[base] and base ~= "guard" then unknown[base] = true end
      end
      assert.are.same({}, sorted_keys(unknown))
    end)

    it("names registered single-word tools", function()
      for _, word in ipairs(SINGLE_WORD_TOOLS[name]) do
        assert(entry.source:find("%f[%w_]" .. word .. "%f[^%w_]"), name .. " no longer mentions " .. word)
        assert(registry.get("tool." .. word), name .. " mentions unregistered tool " .. word)
      end
    end)
  end)
end

it("every NOT_TOOLS word appears in some skill", function()
  local all = {}
  for _, name in ipairs(SKILLS) do all[#all + 1] = registry.get(name).source end
  local text = table.concat(all, "\n")
  local dead = {}
  for word in pairs(NOT_TOOLS) do
    if not text:find("%f[%w_]" .. word .. "%f[^%w_]") then dead[word] = true end
  end
  assert.are.same({}, sorted_keys(dead))
end)

describe("skill.self_extension hook catalog", function()
  local source = registry.get("skill.self_extension").source
  local catalog, current = {}, nil
  for line in (source .. "\n"):gmatch("([^\n]*)\n") do
    local base = line:match("^%- hook%.([a-z_]+)")
    if base then
      current = base
      catalog[base] = line:sub(3)
    elseif current and line:find("^  %S") then
      catalog[current] = catalog[current] .. " " .. line:sub(3)
    else
      current = nil
    end
  end

  it("lists exactly the hooks the code calls or registers", function()
    assert.are.same(sorted_keys(KNOWN_HOOKS), sorted_keys(catalog))
  end)

  it("labels a hook Fan-out exactly when the code fans it out", function()
    local fan = {}
    for _, text in pairs(lua_sources()) do
      for base in text:gmatch("call_hooks[^\"\n]-\"hook%.([a-z_]+)\"") do fan[base] = true end
      for base in text:gmatch("hook_entries%(\"hook%.([a-z_]+)\"") do fan[base] = true end
    end
    local labeled = {}
    for base, line in pairs(catalog) do
      if base ~= "guard" then
        local label = line:match("^hook%.[%w_]+%b()[^.]*%. ([%a-]+)")
        assert(label == "Fan-out" or label == "Single-entry", "no label: " .. base)
        if label == "Fan-out" then labeled[base] = true end
      end
    end
    assert.are.same(sorted_keys(fan), sorted_keys(labeled))
  end)

  it("says No default exactly for hooks without a default entry", function()
    for base, line in pairs(catalog) do
      if base ~= "guard" then
        local says_none = line:find("No default%.") ~= nil
        assert.are.equal(says_none, registry.get("hook." .. base) == nil, "hook." .. base .. ": " .. line)
      end
    end
  end)
end)

it("skill.self_extension catalogs exactly the User autocmds lua/ fires", function()
  local fired, calls, matches = {}, 0, 0
  for _, text in pairs(lua_sources()) do
    for _ in text:gmatch("nvim_exec_autocmds") do calls = calls + 1 end
    for event in text:gmatch("nvim_exec_autocmds[,(]%s*[\"'](%w+)[\"']") do
      if event:lower() ~= "user" then calls = calls - 1 end
    end
    for name in text:gmatch('nvim_exec_autocmds,%s*"User",%s*{%s*pattern%s*=%s*"(Straps%a+)"') do
      fired[name] = true
      matches = matches + 1
    end
  end
  assert.are.equal(calls, matches, "an nvim_exec_autocmds call in lua/ is not in the pcall User form the scan reads")
  local source = registry.get("skill.self_extension").source
  local head = "\nEditor events and harness channels\n"
  local first = source:find(head, 1, true)
  assert(first, "skill.self_extension has no Editor events and harness channels section")
  local last = source:find("\nAsync tools\n", first, true)
  assert(last, "skill.self_extension has no Async tools section after the editor events")
  local catalog = {}
  for name in source:sub(first, last):gmatch("%f[%w](Straps%a+) {") do catalog[name] = true end
  assert.are.same(sorted_keys(fired), sorted_keys(catalog))
end)

it("skill.self_extension lists the run reasons that hook.on_run_end's doc lists", function()
  local source = registry.get("skill.self_extension").source
  local line = source:match("%- hook%.on_run_end%(ctx, reason%).-The default")
  local count = 0
  for reason in registry.get("hook.on_run_end").doc:match('reason is the ending.-%. This base'):gmatch('"([%w_]+)"') do
    count = count + 1
    assert.matches('"' .. reason .. '"', line, 1, true)
  end
  assert.equals(9, count)
end)

it("skill.managing_context states the rollover threshold and predecessor marker the code uses", function()
  local source = registry.get("skill.managing_context").source
  local rollover = require("straps.rollover")
  local pct = ("%d%%"):format(math.floor(rollover.THRESHOLD * 100 + 0.5))
  assert(source:find(pct, 1, true), "skill does not state " .. pct)
  local marker = require("straps.state").PREDECESSOR_LABEL
  assert(source:find(marker, 1, true), "skill does not quote " .. marker)
end)

it("the skill.guards outline names every command tool except capture, pipe, tee and peek, which gate as bash", function()
  local line = registry.get("skill.guards").source:match("and name is ([^\n]+)")
  assert(line, "outline tool list not found")
  local listed = {}
  for tool in line:gmatch("[%w_]+") do
    if tool ~= "or" then listed[tool] = true end
  end
  local with_command = {}
  for _, n in ipairs(registry.names("tool")) do
    local entry = registry.get(n)
    local props = type(entry.input_schema) == "table" and entry.input_schema.properties
    if props and props.command and n ~= "tool.capture" and n ~= "tool.pipe" and n ~= "tool.tee" and n ~= "tool.peek" then with_command[n:sub(6)] = true end
  end
  assert.are.same(sorted_keys(with_command), sorted_keys(listed))
end)

it("each doc/straps.txt skill entry starts with its registered doc line, and DESIGN.md states the count", function()
  local doc = read(root .. "/doc/straps.txt")
  local function squash(s) return vim.trim((s:gsub("%s+", " "))) end
  local rows, current = {}, nil
  for _, line in ipairs(vim.split(doc, "\n", { plain = true })) do
    local name, rest = line:match("^\t`(skill%.[%w_]+)`(.*)$")
    if name then
      current = name
      rows[name] = rest
    elseif current and line:match("^\t\t") then
      rows[current] = rows[current] .. " " .. line
    else
      current = nil
    end
  end
  for name, body in pairs(rows) do rows[name] = squash(body) end
  local expected = {}
  for _, n in ipairs(registry.names("skill")) do expected[n] = squash(registry.get(n).doc) end
  assert.are.same(sorted_keys(expected), sorted_keys(rows))
  for name, line in pairs(expected) do
    assert.are.equal(line, rows[name]:sub(1, #line), name .. " entry does not start with its doc line")
  end
  local words = { "Five", "Six", "Seven", "Eight", "Nine", "Ten", "Eleven", "Twelve" }
  local count = words[#sorted_keys(expected) - 4]
  assert(count, "no count word for " .. #sorted_keys(expected) .. " skills")
  assert.are.equal(count:lower(), read(root .. "/DESIGN.md"):match("defines (%a+) `skill%.%*` entries"))
end)

it("doc/straps.txt's builtin skill table lists every registered skill and states their count", function()
  local doc = read(root .. "/doc/straps.txt")
  local listed = {}
  for name in doc:gmatch("\n\t`(skill%.[%w_]+)`") do listed[name] = true end
  local expected = {}
  for _, n in ipairs(registry.names("skill")) do expected[n] = true end
  assert.are.same(sorted_keys(expected), sorted_keys(listed))
  local words = { "Five", "Six", "Seven", "Eight", "Nine", "Ten", "Eleven", "Twelve" }
  local count = doc:match("\n(%a+) skills ship as builtins")
  assert(count and words[#sorted_keys(expected) - 4], "doc/straps.txt states no count, or no word fits")
  assert.are.equal(words[#sorted_keys(expected) - 4], count)
end)

it("skill.guards: a guard defined after setup() with no session open is installed", function()
  straps.setup({ skill_discovery = false })
  assert.is_false(registry.guards_frozen())
  registry.define({ name = "hook.guard.builtin_skills_probe", kind = "hook", source = "return function() end" })
  local names = vim.tbl_map(function(g) return g.name end, registry.guard_entries())
  registry.remove("hook.guard.builtin_skills_probe")
  assert.is_true(vim.tbl_contains(names, "hook.guard.builtin_skills_probe"))
end)

describe("a formatter subscriber that follows skill.self_extension", function()
  local reload = registry.get("skill.self_extension").source
    :match('(local buf = require%("straps%.state"%)%.find_buf%(path%)\n%s*if buf then [^\n]- end)')
  local ctx = {
    on_cancel = function() end,
    cancelled = function() return false end,
    await = function(start)
      local done, value = false, nil
      start(function(v) done, value = true, v end)
      vim.wait(5000, function() return done end, 5)
      return value
    end,
  }

  local function two_edits(path)
    local saved = vim.o.autoread
    vim.o.autoread = false
    local ok, err = pcall(function()
      registry.define({ name = "hook.after_write.builtin_skills_fmt", kind = "hook", source = ([[
return function(path, ctx)
  ctx.await(function(done) vim.system({ "sed", "-i", "s/=  */= /", path }, { text = true }, done) end)
  %s
  return "reformatted"
end]]):format(reload) })
      registry.call("tool.edit_file", { path = path, old_string = "local x = 1", new_string = "local x =    10" }, ctx)
      registry.call("tool.edit_file", { path = path, old_string = "local y = 2", new_string = "local y = 20" }, ctx)
    end)
    pcall(registry.remove, "hook.after_write.builtin_skills_fmt")
    vim.o.autoread = saved
    return ok, err
  end

  it("gives the reload call", function()
    assert(reload, "skill.self_extension no longer gives the reload call")
  end)

  it("keeps the next edit working with noautoread", function()
    local path = vim.fn.tempname() .. ".lua"
    vim.fn.writefile({ "local x = 1", "local y = 2" }, path)
    local ok, err = two_edits(path)
    local lines = vim.fn.readfile(path)
    os.remove(path)
    assert(ok, tostring(err))
    assert.are.same({ "local x = 10", "local y = 20" }, lines)
  end)

  it("reloads the edited buffer for a relative path while a buffer with the same suffix is open", function()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir .. "/x/lib", "p")
    vim.fn.mkdir(dir .. "/lib", "p")
    vim.fn.writefile({ "decoy" }, dir .. "/x/lib/foo.lua")
    vim.fn.writefile({ "local x = 1", "local y = 2" }, dir .. "/lib/foo.lua")
    local cwd = vim.fn.getcwd()
    vim.cmd.cd(dir)
    vim.cmd.edit("x/lib/foo.lua")
    local ok, err = two_edits("lib/foo.lua")
    vim.cmd.cd(cwd)
    local lines = vim.fn.readfile(dir .. "/lib/foo.lua")
    vim.fn.delete(dir, "rf")
    assert(ok, tostring(err))
    assert.are.same({ "local x = 10", "local y = 20" }, lines)
  end)
end)

local function await_ctx()
  return {
    on_cancel = function() end,
    cancelled = function() return false end,
    await = function(start)
      local done, value = false, nil
      start(function(v) done, value = true, v end)
      vim.wait(10000, function() return done end, 5)
      return value
    end,
  }
end

local function nested_nvim(command, files, extra)
  local home = vim.fn.tempname()
  vim.fn.mkdir(home, "p")
  for rel, lines in pairs(files) do
    local path = home .. "/config/nvim/" .. rel
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    vim.fn.writefile(lines, path)
  end
  local env = {
    HOME = home .. "/home", PATH = os.getenv("PATH"), XDG_CONFIG_HOME = home .. "/config",
    XDG_DATA_HOME = home .. "/data", XDG_STATE_HOME = home .. "/state", XDG_CACHE_HOME = home .. "/cache",
    XDG_CONFIG_DIRS = home .. "/config-dirs", XDG_DATA_DIRS = home .. "/data-dirs",
  }
  local prefix, rest = command:gsub("\\\n%s*", ""):match("^(.-)nvim (.*)$")
  local shell = prefix .. vim.fn.shellescape(vim.v.progpath) .. " " .. rest:gsub(" 2>&1$", (extra or "") .. " 2>&1")
  local opts = { text = true, env = env, clear_env = true, cwd = home, stdin = false }
  local res = vim.system({ "bash", "-c", shell }, opts):wait(40000)
  local shada = vim.fn.glob(home .. "/state/**/*.shada", false, true)
  local created = {}
  for name in vim.fs.dir(home) do
    if not vim.tbl_contains({ "config", "data", "state", "cache", "home" }, name) then created[#created + 1] = name end
  end
  vim.fn.delete(home, "rf")
  return res, home, shada, created
end

local function wipe_quickfix()
  local current = vim.api.nvim_get_current_buf()
  for _, it in ipairs(vim.fn.getqflist()) do
    if it.bufnr > 0 and it.bufnr ~= current and vim.api.nvim_buf_is_valid(it.bufnr) then
      vim.api.nvim_buf_delete(it.bufnr, { force = true })
    end
  end
  vim.fn.setqflist({}, "f")
end

local function run_quickfix(input, expect_failure)
  local ok, out = pcall(registry.call, "tool.run_quickfix", vim.tbl_extend("force", { open = false }, input),
    await_ctx())
  local names = vim.tbl_map(function(it) return vim.api.nvim_buf_get_name(it.bufnr) end, vim.fn.getqflist())
  wipe_quickfix()
  assert.equals(not expect_failure, ok, out)
  return out, names
end

local function skill_sources()
  local out = {}
  for _, name in ipairs({ "skill.inspecting_editor", "skill.editing_neovim_config", "skill.running_checks" }) do
    out[name] = registry.get(name).source
  end
  return out
end

it("names only vim.fn and vim.api functions that exist, in the three Neovim skills", function()
  local missing = {}
  for name, source in pairs(skill_sources()) do
    for ns, fn in source:gmatch("vim%.(%a+)%.([%w_]+)") do
      if (ns == "fn" and vim.fn.exists("*" .. fn) == 0) or (ns == "api" and not vim.api[fn]) then
        missing[#missing + 1] = name .. ": vim." .. ns .. "." .. fn
      end
    end
  end
  assert.are.same({}, missing)
end)

describe("skill.inspecting_editor", function()
  local source = registry.get("skill.inspecting_editor").source
  local flat = source:gsub("%s+", " ")

  it("states the default of max_tool_result_bytes", function()
    local default = read(root .. "/lua/straps/init.lua"):match("max_tool_result_bytes = (%d+)")
    assert(default, "init.lua no longer sets max_tool_result_bytes")
    assert(source:find("max_tool_result_bytes (default " .. default .. ")", 1, true),
      "skill does not state " .. default)
  end)

  it("states eval_lua's permission category", function()
    assert(source:find("eval_lua is in the lua category", 1, true), "skill no longer names the category")
    assert.are.equal("lua", registry.call("fn.capability", "eval_lua", { code = "return 1" }))
  end)

  it("names the children that straps refuses eval_lua", function()
    assert(flat:find("Straps refuses eval_lua in a child spawned with readonly, or with an allow list that names"
      .. " neither lua nor eval_lua", 1, true), "skill no longer states which children are refused")
    local input = { code = "return 1" }
    local function allowed(keys)
      local buf = vim.api.nvim_create_buf(false, true)
      for _, key in ipairs(keys) do registry.grant(buf, key) end
      local ok = registry.child_permission("eval_lua", input, { bufnr = buf })
      registry.clear_grants(buf)
      vim.api.nvim_buf_delete(buf, { force = true })
      return ok
    end
    assert.is_true(allowed({}))
    assert.is_false(allowed({ "spawn:gated" }))
    assert.is_false(allowed({ "spawn:gated", "cap:exec" }))
    assert.is_true(allowed({ "spawn:gated", "cap:lua" }))
    assert.is_true(allowed({ "spawn:gated", registry.tool_grant_key("eval_lua") }))
  end)

  it("lists read-only queries that run on this Neovim", function()
    local queries = {
      [[vim.fn.getreginfo('"')]], "vim.fn.getmarklist()", "vim.fn.getmarklist(bufnr)",
      "vim.fn.getjumplist(winid, tabnr)", "vim.fn.getqflist({ title = 1, items = 1 })",
      'vim.api.nvim_exec2("messages", { output = true }).output',
      'vim.api.nvim_exec2("verbose set number?", { output = true }).output',
      'vim.api.nvim_exec2("verbose nmap <lhs>", { output = true }).output', "vim.fn.maparg(lhs, mode, false, true)",
      'vim.api.nvim_get_hl(0, { name = "Normal" })',
    }
    local failed = {}
    for _, q in ipairs(queries) do
      if not source:find(q, 1, true) then
        failed[#failed + 1] = "missing: " .. q
      else
        local code = q:gsub("<lhs>", "<F13>"):gsub("%f[%w_]bufnr%f[^%w_]", "0"):gsub("%f[%w_]winid%f[^%w_]",
          tostring(vim.api.nvim_get_current_win())):gsub("%f[%w_]tabnr%f[^%w_]", tostring(vim.fn.tabpagenr()))
          :gsub("lhs, mode", '"<F13>", "n"')
        local ok, err = pcall(assert(load("return " .. code)))
        if not ok then failed[#failed + 1] = q .. ": " .. tostring(err) end
      end
    end
    assert.are.same({}, failed)
  end)

  it("finds every window of a buffer, and a window's jumplist on another tab page", function()
    local find = source:match("(vim%.fn%.win_findbuf%(bufnr%))")
    local tab = source:match("(vim%.api%.nvim_tabpage_get_number%(vim%.api%.nvim_win_get_tabpage%(winid%)%))")
    assert(find and tab, "skill no longer gives the window and tab expressions")
    assert(source:gsub("%s+", " "):find('prints a buffer without a name as "buffer N", where N is the buffer number',
      1, true), "skill no longer names the unnamed-buffer form")
    local editor = read(root .. "/lua/straps/editor.lua")
    assert(editor:find('return "buffer " .. tostring(buf)', 1, true), "the context tool no longer prints buffer N")
    local path = vim.fn.tempname() .. ".txt"
    vim.fn.writefile({ "1", "2", "3", "4", "5" }, path)
    local home_tab = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabedit " .. vim.fn.fnameescape(path))
    local user_win, user_buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
    vim.cmd("normal! Ggg")
    vim.cmd("split")
    local split_win = vim.api.nvim_get_current_win()
    vim.api.nvim_set_current_tabpage(home_tab)
    local env = setmetatable({ bufnr = user_buf }, { __index = _G })
    local ok, got = pcall(function()
      local wins = assert(load("return " .. find, "=find", "t", env))()
      table.sort(wins)
      assert.are.same({ user_win, split_win }, wins)
      local winid = user_win
      env.winid = winid
      local tabnr = assert(load("return " .. tab, "=tab", "t", env))()
      return { winid = winid, one = #vim.fn.getjumplist(winid), two = #vim.fn.getjumplist(winid, tabnr)[1],
        bufwinid = vim.fn.bufwinid(path) }
    end)
    vim.api.nvim_win_close(split_win, true)
    vim.api.nvim_win_close(user_win, true)
    vim.api.nvim_buf_delete(user_buf, { force = true })
    vim.fn.delete(path)
    assert(ok, got)
    assert.are.same({ winid = user_win, one = 0, bufwinid = -1 }, { winid = got.winid, one = got.one,
      bufwinid = got.bufwinid })
    assert.is_true(got.two > 0)
  end)

  it("reads another window's local option and buffer-local mapping through nvim_win_call", function()
    assert(flat:find("Run option and mapping queries inside vim.api.nvim_win_call(winid, fn)", 1, true),
      "skill no longer gives nvim_win_call")
    local user = vim.api.nvim_get_current_win()
    local user_buf = vim.api.nvim_create_buf(false, true)
    local saved_buf = vim.api.nvim_win_get_buf(user)
    vim.api.nvim_win_set_buf(user, user_buf)
    vim.wo[user].conceallevel = 0
    vim.keymap.set("n", "<F14>", "<Nop>", { buffer = user_buf })
    vim.cmd("split")
    local dock = vim.api.nvim_get_current_win()
    local dock_buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_win_set_buf(dock, dock_buf)
    vim.wo[dock].conceallevel = 2
    local outside = vim.api.nvim_exec2("verbose nmap <F14>", { output = true }).output
    local ok, out = pcall(vim.api.nvim_win_call, user, function()
      return vim.api.nvim_exec2("verbose set conceallevel?", { output = true }).output
        .. vim.api.nvim_exec2("verbose nmap <F14>", { output = true }).output
    end)
    local current = vim.api.nvim_get_current_win()
    vim.api.nvim_win_close(dock, true)
    vim.api.nvim_win_set_buf(user, saved_buf)
    vim.api.nvim_buf_delete(dock_buf, { force = true })
    vim.api.nvim_buf_delete(user_buf, { force = true })
    assert(ok, out)
    assert.are.equal(dock, current)
    assert(out:find("conceallevel=0", 1, true), out)
    assert(out:find("<F14>", 1, true), out)
    assert(outside:find("No mapping found", 1, true), outside)
  end)

  it("says the scratch buffer fires BufNew, BufUnload and BufWipeout and holds global values, which holds", function()
    assert(source:gsub("%s+", " "):find("Creating and deleting the scratch buffer fires BufNew, BufUnload and"
      .. " BufWipeout, and runs the user's autocmds for those events.", 1, true),
      "skill no longer names the events")
    assert(source:find("Its local options hold the global values", 1, true), "skill no longer states the option values")
    local seen = {}
    local group = vim.api.nvim_create_augroup("skills_scratch_probe", {})
    vim.api.nvim_create_autocmd({ "BufNew", "BufAdd", "BufEnter", "BufLeave", "BufWinEnter", "BufUnload", "BufDelete",
      "BufWipeout", "WinEnter", "WinLeave" }, {
      group = group, callback = function(ev) seen[#seen + 1] = ev.event end,
    })
    local sw = vim.go.shiftwidth
    vim.go.shiftwidth = 3
    local ok, got = pcall(function()
      local buf = vim.api.nvim_create_buf(false, true)
      local value
      vim.api.nvim_buf_call(buf, function() value = vim.bo.shiftwidth end)
      vim.api.nvim_buf_delete(buf, { force = true })
      return value
    end)
    vim.go.shiftwidth = sw
    vim.api.nvim_del_augroup_by_id(group)
    assert(ok, got)
    assert.are.same({ "BufNew", "BufUnload", "BufWipeout" }, seen)
    assert.are.equal(3, got)
  end)

  it("says vim.fn.has returns a number to compare with 1", function()
    assert(source:find('vim.fn.has("nvim-0.12") == 1', 1, true), "skill no longer compares has() with 1")
    assert.are.equal(1, vim.fn.has("nvim-0.12"))
    assert.are.equal(0, vim.fn.has("nvim-99.0"))
  end)

  describe("verbose-set query", function()
    local query = source:match('(vim%.api%.nvim_exec2%("verbose set number%?", { output = true }%)%.output)')
    local dir = vim.fn.tempname()
    local script = dir .. "/setter.lua"

    local function verbose_after(lines, wait)
      assert(query, "skill no longer gives the verbose set query")
      local saved_number, saved_rtp, saved_verbose = vim.o.number, vim.o.runtimepath, vim.o.verbose
      vim.fn.mkdir(dir .. "/lua", "p")
      vim.fn.writefile({ 'require("skills_verbose_inner")' }, dir .. "/lua/skills_verbose_outer.lua")
      vim.fn.writefile({ "vim.o.number = not vim.o.number" }, dir .. "/lua/skills_verbose_inner.lua")
      vim.fn.writefile(lines, script)
      vim.opt.runtimepath:prepend(dir)
      package.loaded.skills_verbose_outer, package.loaded.skills_verbose_inner = nil, nil
      vim.o.verbose = 0
      local ok, out = pcall(function()
        vim.cmd.source(script)
        if wait then wait() end
        return assert(load("return " .. query))()
      end)
      vim.o.number, vim.o.runtimepath, vim.o.verbose = saved_number, saved_rtp, saved_verbose
      package.loaded.skills_verbose_outer, package.loaded.skills_verbose_inner = nil, nil
      vim.g.skills_verbose_done = nil
      pcall(vim.api.nvim_del_augroup_by_name, "skills_verbose_probe")
      vim.fn.delete(dir, "rf")
      assert(ok, out)
      return out
    end

    it("names the sourced script that set the option", function()
      local out = verbose_after({ "vim.o.number = not vim.o.number" })
      assert(out:find("Last set from " .. vim.fn.fnamemodify(script, ":~"), 1, true), out)
    end)

    it("names the sourced script, not a requiring module, for an option set in a nested require", function()
      assert(flat:find("it names the sourced script that started the chain of requires", 1, true),
        "skill no longer states the limit")
      local out = verbose_after({ 'require("skills_verbose_outer")' })
      assert(out:find("Last set from " .. vim.fn.fnamemodify(script, ":~"), 1, true), out)
      assert.is_nil(out:find("skills_verbose_", 1, true))
    end)

    it("names the sourced script that ran when the autocmd was created, for an option set in its callback", function()
      assert(flat:find("For a value set in an autocmd callback, it names the sourced script that was running when the"
        .. " autocmd was created, by the rule above.", 1, true), "skill no longer states the autocmd case")
      local out = verbose_after({
        'vim.api.nvim_create_autocmd("User", { group = vim.api.nvim_create_augroup("skills_verbose_probe", {}),',
        '  pattern = "SkillsVerboseProbe", callback = function() vim.o.number = not vim.o.number end })',
      }, function() vim.api.nvim_exec_autocmds("User", { pattern = "SkillsVerboseProbe" }) end)
      assert(out:find("Last set from " .. vim.fn.fnamemodify(script, ":~"), 1, true), out)
    end)

    it('says "Lua" for an option set in a scheduled callback', function()
      assert(flat:find('For a value set in a scheduled callback, it says "Lua".', 1, true),
        "skill no longer states the scheduled-callback case")
      local out = verbose_after({
        "vim.schedule(function() vim.o.number = not vim.o.number vim.g.skills_verbose_done = true end)",
      }, function() assert(vim.wait(2000, function() return vim.g.skills_verbose_done end, 5)) end)
      assert(out:find("Last set from Lua", 1, true), out)
    end)
  end)
end)

describe("skill.editing_neovim_config", function()
  local source = registry.get("skill.editing_neovim_config").source
  local joined = source:gsub("\\\n%s*", "")
  local flat = source:gsub("%s+", " ")
  local startup = joined:match("\n%s*(env %-u NVIM timeout 30 nvim %-%-headless %-i NONE \"%+lua "
    .. "vim%.defer_fn%(function%(%) vim%.cmd%('qa!'%) end, 1000%)\" 2>&1)")

  it("says MYVIMRC is nil under -u and VIMINIT and -u is in vim.v.argv, which holds", function()
    assert(flat:find("MYVIMRC is nil when Neovim started with -u <file>, took its init commands from $VIMINIT, or"
      .. " found no init file.", 1, true), "skill no longer covers -u and VIMINIT")
    local probe = [["+lua io.stdout:write(tostring(vim.env.MYVIMRC), ' ', ]]
      .. [[tostring(vim.tbl_contains(vim.v.argv, 'config/nvim/alt.lua')))" +qa! 2>&1]]
    local u = nested_nvim("nvim --headless -i NONE -u config/nvim/alt.lua " .. probe, { ["alt.lua"] = {} })
    local viminit = nested_nvim("VIMINIT='set nocompatible' nvim --headless -i NONE " .. probe, { ["init.lua"] = {} })
    local none = nested_nvim("nvim --headless -i NONE " .. probe, {})
    assert.are.equal("nil false", none.stdout)
    assert.are.equal("nil true", u.stdout)
    assert.are.equal("nil false", viminit.stdout)
  end)

  describe("syntax checks", function()
    local load_check = source:match('return (select%(2, load%(text, "@" %.%. path%)%) or "ok")')
    local file_check = source:match('return (select%(2, loadfile%(path%)%) or "ok")')
    local dir = vim.fn.tempname()

    local function check(expr, vars)
      local env = setmetatable(vars, { __index = _G })
      return assert(load("return " .. expr, "=check", "t", env))()
    end

    it("returns ok for valid proposed text and the error for broken text, without running it", function()
      assert(load_check, "skill no longer gives the load check")
      assert.are.equal("ok", check(load_check, { text = 'error("ran")', path = "/x/init.lua" }))
      assert(tostring(check(load_check, { text = "local = 1", path = "/x/init.lua" })):find("^/x/init.lua:1:"))
      local long = ("/x"):rep(40) .. "/init.lua"
      assert(tostring(check(load_check, { text = "local = 1", path = long })):find("/init.lua:1:", 1, true))
    end)

    it("checks proposed text that contains ]] through the long string it names", function()
      local wrapper = source:match("such as (local text = %[=%[ %.%.%. %]=%])")
      assert(wrapper, "skill no longer names the long string")
      local chunk = wrapper:gsub("%.%.%.", function() return 'vim.cmd [[set number]] error("ran")' end)
        .. " return " .. load_check
      local env = setmetatable({ path = "/x/init.lua" }, { __index = _G })
      assert.are.equal("ok", assert(load(chunk, "=wrapped", "t", env))())
    end)

    it("returns ok for a valid file and the error for a broken or missing file, without running it", function()
      assert(file_check, "skill no longer gives the loadfile check")
      vim.fn.mkdir(dir, "p")
      vim.fn.writefile({ 'error("ran")' }, dir .. "/good.lua")
      vim.fn.writefile({ "local = 1" }, dir .. "/bad.lua")
      local good = check(file_check, { path = dir .. "/good.lua" })
      local bad = check(file_check, { path = dir .. "/bad.lua" })
      local missing = check(file_check, { path = dir .. "/missing.lua" })
      vim.fn.delete(dir, "rf")
      assert.are.equal("ok", good)
      assert(tostring(bad):find("bad.lua:1:", 1, true), bad)
      assert(tostring(missing):find("cannot open", 1, true), missing)
    end)
  end)

  describe("startup command", function()
    it("exits 0 and prints the error for an init.lua that raises", function()
      assert(startup, "skill no longer gives the startup command")
      assert(flat:find("Neovim exits 0 even when init.lua raises", 1, true), "skill no longer states the exit code")
      local res = nested_nvim(startup, { ["init.lua"] = { 'error("startup probe failure")' } })
      assert.are.equal(0, res.code)
      assert(res.stdout:find("startup probe failure", 1, true), res.stdout)
    end)

    it("prints the errors raised by a VimEnter handler and by a callback 500 ms after startup", function()
      local res = nested_nvim(startup, { ["init.lua"] = {
        'vim.api.nvim_create_autocmd("VimEnter", { callback = function()',
        '  vim.defer_fn(function() error("late probe failure") end, 500)',
        '  error("vimenter probe failure")',
        "end })",
      } })
      assert(res.stdout:find("vimenter probe failure", 1, true), res.stdout)
      assert(res.stdout:find("late probe failure", 1, true), res.stdout)
    end)

    it("prints nothing for an init.lua that raises nothing, and writes no shada file", function()
      assert(flat:find("-i NONE keeps the run from writing the user's shada file", 1, true),
        "skill no longer states the shada claim")
      local res, _, shada = nested_nvim(startup, { ["init.lua"] = { "vim.o.number = true" } })
      assert.are.equal(0, res.code)
      assert.are.equal("", res.stdout)
      assert.are.same({}, shada)
    end)
  end)

  describe("straps/init.lua", function()
    local init = {
      "vim.opt.runtimepath:prepend(" .. vim.inspect(root) .. ")",
      "require('straps').setup({ skill_discovery = false })",
      "io.stdout:write('init ran\\n')",
    }
    local raising = { 'error("global probe failure")' }

    it("runs once per Neovim process, so an edit after the first load waits for a restart", function()
      assert(flat:find('stdpath("config")/straps/init.lua runs once per Neovim process', 1, true),
        "skill no longer states it")
      local cmd = "nvim --headless -i NONE \"+lua local s = require('straps') io.stdout:write(select(2,"
        .. " s.load_global_registry()), '\\n') vim.fn.writefile({ '_G.probe = 2' }, vim.fn.stdpath('config') .."
        .. " '/straps/init.lua') io.stdout:write(select(2, s.load_global_registry()), '\\n', tostring(_G.probe))\""
        .. " +qa! 2>&1"
      local res = nested_nvim(cmd, { ["init.lua"] = init, ["straps/init.lua"] = { "_G.probe = 1" } })
      assert(res.stdout:find("\nloaded: [^\n]*\nalready loaded: [^\n]*\n1$"), res.stdout)
    end)

    it("is not run by the startup command", function()
      assert(flat:find("The startup check does not run it, and this session has already run it.", 1, true),
        "skill no longer states the reason")
      local res = nested_nvim(startup, { ["init.lua"] = init, ["straps/init.lua"] = raising })
      assert.are.equal(0, res.code)
      assert(res.stdout:find("init ran", 1, true), res.stdout)
      assert.is_nil(res.stdout:find("global probe failure", 1, true))
    end)
  end)

  it("says sourcing init.lua reruns its top-level code and leaves required modules loaded, which holds", function()
    assert(source:gsub("%s+", " "):find("Sourcing reruns its top-level code, including any setup() call written there,"
      .. " while the modules it loaded with require keep their old state.", 1, true), "skill no longer states it")
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir .. "/lua", "p")
    vim.fn.writefile({ "vim.g.skills_source_mod = (vim.g.skills_source_mod or 0) + 1" }, dir .. "/lua/skills_source_mod.lua")
    vim.fn.writefile({ "vim.g.skills_source_top = (vim.g.skills_source_top or 0) + 1", 'require("skills_source_mod")' },
      dir .. "/init.lua")
    local rtp = vim.o.runtimepath
    vim.opt.runtimepath:prepend(dir)
    local ok, err = pcall(function()
      vim.cmd.source(dir .. "/init.lua")
      vim.cmd.source(dir .. "/init.lua")
    end)
    local got = { top = vim.g.skills_source_top, mod = vim.g.skills_source_mod }
    vim.g.skills_source_top, vim.g.skills_source_mod, package.loaded.skills_source_mod = nil, nil, nil
    vim.o.runtimepath = rtp
    vim.fn.delete(dir, "rf")
    assert(ok, err)
    assert.are.same({ top = 2, mod = 1 }, got)
  end)

  it("says a reload reruns only the named module and duplicates autocmds outside a clearing group, which holds",
    function()
      assert(flat:find("Only that module reruns; the modules it requires stay loaded.", 1, true)
        and flat:find("one made with nvim_create_augroup, whose clear option defaults to true, or a Vimscript augroup"
          .. " that starts with autocmd!", 1, true), "skill no longer states the reload limits")
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir .. "/lua", "p")
      vim.fn.writefile({ "vim.g.skills_reload_inner = (vim.g.skills_reload_inner or 0) + 1" },
        dir .. "/lua/skills_reload_inner.lua")
      vim.fn.writefile({
        'require("skills_reload_inner")',
        'vim.api.nvim_create_autocmd("User", { pattern = "SkillsReloadProbe", callback = function() end })',
        'local g = vim.api.nvim_create_augroup("skills_reload_probe", {})',
        'vim.api.nvim_create_autocmd("User", { group = g, pattern = "SkillsReloadProbe", callback = function() end })',
        'vim.cmd("augroup skills_reload_vim | autocmd! | autocmd User SkillsReloadProbe let g:x = 1 | augroup END")',
      }, dir .. "/lua/skills_reload_probe.lua")
      local rtp = vim.o.runtimepath
      vim.opt.runtimepath:prepend(dir)
      local function counts()
        local got = { lua_group = 0, vim_group = 0, loose = 0 }
        for _, a in ipairs(vim.api.nvim_get_autocmds({ event = "User", pattern = "SkillsReloadProbe" })) do
          local key = ({ skills_reload_probe = "lua_group", skills_reload_vim = "vim_group" })[a.group_name] or "loose"
          got[key] = got[key] + 1
        end
        return got
      end
      local ok, err = pcall(function()
        require("skills_reload_probe")
        package.loaded.skills_reload_probe = nil
        require("skills_reload_probe")
      end)
      local got, inner = counts(), vim.g.skills_reload_inner
      package.loaded.skills_reload_probe, package.loaded.skills_reload_inner = nil, nil
      vim.g.skills_reload_inner = nil
      vim.api.nvim_clear_autocmds({ event = "User", pattern = "SkillsReloadProbe" })
      pcall(vim.api.nvim_del_augroup_by_name, "skills_reload_probe")
      pcall(vim.api.nvim_del_augroup_by_name, "skills_reload_vim")
      vim.o.runtimepath = rtp
      vim.fn.delete(dir, "rf")
      assert(ok, err)
      assert.are.same({ lua_group = 1, vim_group = 1, loose = 2 }, got)
      assert.are.equal(1, inner)
    end)
end)

describe("skill.running_checks", function()
  local source = registry.get("skill.running_checks").source
  local flat = source:gsub("%s+", " ")
  local snippet = source:match("(local b = vim%.api%.nvim_create_buf.-return ok and got or err)")

  local function compiler(name)
    assert(snippet, "skill no longer gives the compiler snippet")
    local efm, makeprg, bufs = vim.go.errorformat, vim.go.makeprg, #vim.api.nvim_list_bufs()
    local ok, got = pcall(assert(load((snippet:gsub('"compiler cargo"', '"compiler ' .. name .. '"')))))
    local after = { efm = vim.go.errorformat, makeprg = vim.go.makeprg, bufs = #vim.api.nvim_list_bufs() }
    vim.go.errorformat, vim.go.makeprg = efm, makeprg
    pcall(vim.api.nvim_del_augroup_by_name, "RustCargoQuickFixHooks")
    vim.g.current_compiler = nil
    assert(ok, got)
    assert.are.same({ efm = efm, makeprg = makeprg, bufs = bufs }, after)
    return got
  end

  it("gives a compiler snippet that returns the compiler's errorformat and makeprg, firing OptionSet", function()
    assert(flat:find("it fires the user's OptionSet autocmds for cpoptions, errorformat and makeprg", 1, true),
      "skill no longer names OptionSet")
    local fired = {}
    local id = vim.api.nvim_create_autocmd("OptionSet", { callback = function(ev) fired[ev.match] = true end })
    local ok, got = pcall(compiler, "cargo")
    vim.api.nvim_del_autocmd(id)
    assert(ok, got)
    assert.are.same({ cpoptions = true, errorformat = true, makeprg = true }, fired)
    assert(type(got) == "table", "snippet returned " .. vim.inspect(got))
    assert(got.errorformat:find("panicked at", 1, true), got.errorformat)
    assert(got.makeprg:find("^cargo"), got.makeprg)
  end)

  it("names makeprg output flags and other flags that the compilers set", function()
    local failed = {}
    local flags = {
      { "shellcheck", "-f gcc" }, { "eslint", "--format stylish" }, { "mypy", "--show-column-numbers" },
      { "ruff", "--output-format=concise" }, { "mypy", "--strict" }, { "ruff", "--preview" },
    }
    for _, pair in ipairs(flags) do
      local name, flag = pair[1], pair[2]
      if not flat:find(name .. " " .. flag, 1, true) then failed[#failed + 1] = "omits " .. name .. " " .. flag end
      local got = compiler(name)
      if not got.makeprg:find(flag, 1, true) then failed[#failed + 1] = name .. " makeprg: " .. got.makeprg end
    end
    assert.are.same({}, failed)
  end)

  it("says an empty errorformat can come from a plugin that checks the buffer, and then the global one applies",
    function()
      assert(flat:find("spotbugs, for example, sets none for an unnamed buffer. run_quickfix then uses the global"
        .. " errorformat.", 1, true), "skill no longer states the empty-errorformat case")
      assert.are.equal("", compiler("spotbugs").errorformat)
      local efm = vim.go.errorformat
      vim.go.errorformat = "%f|%l|%m"
      local ok, out = pcall(run_quickfix, { command = "echo a.c\\|3\\|boom", errorformat = "" })
      vim.go.errorformat = efm
      assert(ok, out)
      assert(out:find("1 entry", 1, true), out)
    end)

  it("says :compiler! sets the global errorformat and makeprg, which it does", function()
    assert(flat:find("because :compiler! sets the global errorformat and makeprg", 1, true),
      "skill no longer warns about :compiler!")
    local efm, makeprg, local_efm = vim.go.errorformat, vim.go.makeprg, vim.bo.errorformat
    vim.cmd("compiler! cargo")
    local changed_efm, changed_makeprg = vim.go.errorformat ~= efm, vim.go.makeprg ~= makeprg
    vim.go.errorformat, vim.go.makeprg, vim.bo.errorformat = efm, makeprg, local_efm
    vim.g.current_compiler, vim.b.current_compiler = nil, nil
    pcall(vim.api.nvim_del_augroup_by_name, "RustCargoQuickFixHooks")
    assert.is_true(changed_efm)
    assert.is_true(changed_makeprg)
  end)

  it("names the compiler plugins that add autocmds, and decada's exit handler", function()
    assert(flat:find("cargo and decada add autocmds. decada also changes v:this_session and adds a VimLeavePre autocmd"
      .. " that runs mksession! when the user quits, so do not run the snippet for decada.", 1, true),
      "skill no longer names them")
    assert(snippet, "skill no longer gives the compiler snippet")
    local added, session_writer, session_changers = {}, false, {}
    local this_session, efm, makeprg = vim.v.this_session, vim.go.errorformat, vim.go.makeprg
    local function key(a)
      return table.concat({ a.event, tostring(a.group_name), a.pattern, tostring(a.command), tostring(a.callback) }, "|")
    end
    for _, file in ipairs(vim.api.nvim_get_runtime_file("compiler/*.vim", true)) do
      local name = vim.fn.fnamemodify(file, ":t:r")
      local before = {}
      for _, a in ipairs(vim.api.nvim_get_autocmds({})) do before[key(a)] = true end
      pcall(assert(load((snippet:gsub('"compiler cargo"', '"compiler ' .. name .. '"')))))
      for _, a in ipairs(vim.api.nvim_get_autocmds({})) do
        if not before[key(a)] then
          added[name] = true
          if a.event == "VimLeavePre" and (a.command or ""):find("mksession", 1, true) then session_writer = name end
          if a.id then
            pcall(vim.api.nvim_del_autocmd, a.id)
          else
            vim.api.nvim_clear_autocmds({ event = a.event, group = a.group, pattern = a.pattern })
          end
        end
      end
      vim.g.current_compiler = nil
      if vim.v.this_session ~= this_session then
        session_changers[name] = true
        vim.v.this_session = this_session
      end
    end
    vim.v.this_session, vim.go.errorformat, vim.go.makeprg = this_session, efm, makeprg
    pcall(vim.api.nvim_del_augroup_by_name, "RustCargoQuickFixHooks")
    assert.are.same({ cargo = true, decada = true }, added)
    assert.are.equal("decada", session_writer)
    assert.are.same({ decada = true }, session_changers)
  end)

  it("lists compiler plugins this Neovim ships", function()
    local list = source:match("including ([^;]+);")
    assert(list, "skill no longer lists compiler plugins")
    local missing = {}
    for name in list:gsub("%s+and%s+", ", "):gmatch("[%w_-]+") do
      if #vim.api.nvim_get_runtime_file("compiler/" .. name .. ".vim", false) == 0 then missing[#missing + 1] = name end
    end
    assert.are.same({}, missing)
  end)

  it("gives a tool source whose run_quickfix call works from a registered tool", function()
    local tool_source = source:match('(return function%(input, ctx%)%s+return require%("straps%.registry"%)%.call%('
      .. '"tool%.run_quickfix",%s+{ command = %[=%[<command>%]=%], errorformat = %[=%[<errorformat>%]=%] }, ctx%)%s+end)')
    assert(tool_source, "skill no longer gives the tool source")
    assert(flat:find("add open = false to leave the window layout unchanged", 1, true), "skill no longer names open")
    local cargo = compiler("cargo").errorformat
    assert(cargo:find("\\", 1, true), cargo)
    assert.is_nil(load('return "' .. cargo .. '"'))
    local efm = "%-G%\\s%#Checking%.%#," .. "%f:%l:%m"
    local body = tool_source:gsub("<command>", function() return "echo '  Checking x'; echo a.c:3:boom; exit 1" end)
      :gsub("<errorformat>", function() return efm end):gsub("}, ctx%)", ", open = false }, ctx)")
    registry.define({ name = "tool.skills_check_probe", kind = "tool", capability = "agent_tool", doc = "probe",
      input_schema = { type = "object" }, source = body })
    local ok, out = pcall(registry.call, "tool.skills_check_probe", {}, await_ctx())
    registry.remove("tool.skills_check_probe")
    wipe_quickfix()
    assert.is_false(ok, out)
    assert(out:find("exit code: 1", 1, true), out)
    assert(out:find("1 entry", 1, true), out)
  end)

  describe("run_quickfix", function()
    it("omits the raw output and the note when an explicit errorformat matches nothing", function()
      assert(flat:find("run_quickfix never returns the raw output", 1, true)
        and flat:find("only when you passed none", 1, true), "skill no longer states the zero-entries behavior")
      local out = run_quickfix({ command = "echo raw-probe-line; exit 1", errorformat = "%f|%l|%m" }, true)
      assert(out:find("exit code: 1", 1, true), out)
      assert(out:find("no entries parsed", 1, true), out)
      assert.is_nil(out:find("raw-", 1, true))
      assert.is_nil(out:find("note:", 1, true))
    end)

    it("adds the note when no errorformat was passed", function()
      local efm = vim.go.errorformat
      vim.go.errorformat = "%f|%l|%m"
      local ok, out = pcall(run_quickfix, { command = "echo raw-probe-line; exit 1" }, true)
      vim.go.errorformat = efm
      assert(ok, out)
      assert(out:find("note:", 1, true), out)
      assert.is_nil(out:find("raw-", 1, true))
    end)

    it("reads the global errorformat and ignores a buffer-local one", function()
      assert(flat:find("run_quickfix reads the global errorformat when you pass none. A buffer-local errorformat has"
        .. " no effect on it", 1, true), "skill no longer states the global errorformat claim")
      local buf, efm = vim.api.nvim_get_current_buf(), vim.go.errorformat
      vim.bo[buf].errorformat = "BUF%f|%l|%m"
      vim.go.errorformat = "%f|%l|%m"
      local ok, out = pcall(run_quickfix, { command = "echo BUFa.c\\|3\\|boom; echo b.c\\|4\\|bang" })
      vim.go.errorformat = efm
      vim.bo[buf].errorformat = ""
      assert(ok, out)
      assert(out:find("2 entries", 1, true), out)
      assert(out:find("BUFa.c:3", 1, true), out)
    end)

    it("marks a run killed by its timeout or by a signal", function()
      assert(flat:find('ends its first line with "(killed: exceeded timeout of N ms)"', 1, true)
        and flat:find('a run killed by a signal ends it with "(killed by signal N)"', 1, true),
        "skill no longer states the timeout and signal results")
      local timeout = run_quickfix({ command = "sleep 5", timeout_ms = 300, errorformat = "%f:%l:%m" }, true)
      local signal = run_quickfix({ command = "kill -USR1 $$", errorformat = "%f:%l:%m" }, true)
      assert(timeout:find("^exit code: 0 %(killed: exceeded timeout of 300 ms%)\n"), timeout)
      assert(signal:find("^exit code: 0 %(killed by signal 10%)\n"), signal)
      assert(flat:find("When the shell survives a child that a signal killed, the result shows exit 128+N without a"
        .. " note.", 1, true), "skill no longer states the surviving-shell case")
      local child = run_quickfix({ command = "sh -c 'kill -USR1 $$' 2>&1", errorformat = "%f:%l:%m" }, true)
      assert(child:find("^exit code: 138\n"), child)
    end)

    it("parses all of stdout before stderr", function()
      assert(flat:find("run_quickfix parses all of stdout, then all of stderr", 1, true),
        "skill no longer states the parse order")
      local out = run_quickfix({ command = "echo b.c:2:err >&2; echo a.c:1:out", errorformat = "%f:%l:%m" })
      local a, b = out:find("\na.c:1", 1, true), out:find("\nb.c:2", 1, true)
      assert(a and b and a < b, out)
    end)

    it("lists at most 100 entries", function()
      assert(flat:find("It lists at most 100 entries", 1, true), "skill no longer states the cap")
      local out = run_quickfix({ command = "for i in $(seq 105); do echo f.c:$i:m; done", errorformat = "%f:%l:%m" })
      assert(out:find("f.c:100:", 1, true), out)
      assert.is_nil(out:find("f.c:101:", 1, true))
      assert(out:find("[... 5 more", 1, true), out)
    end)

    it("states the per-stream cap and the timeout defaults that exec.lua sets", function()
      local exec = read(root .. "/lua/straps/layers/exec.lua")
      local cap = exec:match("stream_cap = (%d+)")
      local bash_default = exec:match("timeout_ms%) or (%d+)")
      local quickfix_default = exec:match("timeout_ms = tonumber%(input%.timeout_ms%) or (%d+)\n  local release = "
        .. "require")
      assert(cap and bash_default and quickfix_default, "exec.lua no longer sets the values")
      assert(flat:find("Each stream is parsed up to " .. cap .. " bytes", 1, true), "skill does not state " .. cap)
      assert(flat:find("bash's timeout defaults to " .. bash_default .. " ms and run_quickfix's to " .. quickfix_default
        .. " ms", 1, true), "skill does not state the timeout defaults")
    end)

    it("runs in the global working directory and resolves existing relative paths there, ignoring a tab-local one",
      function()
        assert(flat:find("The command runs in Neovim's global working directory, and relative paths to existing files"
          .. " in its output resolve against that directory.", 1, true), "skill no longer states the cwd claim")
        local saved = vim.fn.getcwd(-1, -1)
        local global, dir = vim.fn.resolve(vim.fn.tempname()), vim.fn.resolve(vim.fn.tempname())
        vim.fn.mkdir(global, "p")
        vim.fn.mkdir(dir, "p")
        vim.fn.writefile({ "x" }, global .. "/x.c")
        vim.fn.writefile({ "x" }, dir .. "/x.c")
        vim.cmd.cd(global)
        vim.cmd("tabnew")
        local tabbuf = vim.api.nvim_get_current_buf()
        vim.cmd.tcd(dir)
        vim.cmd.lcd(dir)
        local ok, out, names = pcall(run_quickfix, { command = 'echo "x.c:1:pwd=$PWD"', errorformat = "%f:%l:%m" })
        vim.cmd("tabclose")
        vim.api.nvim_buf_delete(tabbuf, { force = true })
        vim.cmd.cd(saved)
        vim.fn.delete(global, "rf")
        vim.fn.delete(dir, "rf")
        assert(ok, out)
        assert(out:find("pwd=" .. vim.pesc(global) .. "%f[%s%z]"), out)
        assert.are.same({ global .. "/x.c" }, names)
      end)

    it("resolves a relative path to a missing file against the current window's directory", function()
      assert(flat:find("A relative path to a missing file resolves against the current window's directory.", 1, true),
        "skill no longer states the missing-file case")
      local saved = vim.fn.getcwd(-1, -1)
      local global, dir = vim.fn.resolve(vim.fn.tempname()), vim.fn.resolve(vim.fn.tempname())
      vim.fn.mkdir(global, "p")
      vim.fn.mkdir(dir, "p")
      vim.cmd.cd(global)
      vim.cmd("tabnew")
      local tabbuf = vim.api.nvim_get_current_buf()
      vim.cmd.lcd(dir)
      local ok, out, names = pcall(run_quickfix, { command = "echo missing.c:1:boom", errorformat = "%f:%l:%m" })
      vim.cmd("tabclose")
      vim.api.nvim_buf_delete(tabbuf, { force = true })
      vim.cmd.cd(saved)
      vim.fn.delete(global, "rf")
      vim.fn.delete(dir, "rf")
      assert(ok, out)
      assert.are.same({ dir .. "/missing.c" }, names)
    end)

  end)

  it("states hook.after_write's diagnostics settings and their defaults", function()
    local init = read(root .. "/lua/straps/init.lua")
    local ms = init:match("after_write_diagnostics_ms = (%d+)")
    assert(ms and init:find("after_write_diagnostics = true", 1, true), "init.lua no longer sets the settings")
    assert(flat:find("after_write_diagnostics_ms (default " .. ms .. ")", 1, true), "skill does not state " .. ms)
    assert(flat:find("after_write_diagnostics may be false", 1, true), "skill no longer names the switch")
  end)
end)
