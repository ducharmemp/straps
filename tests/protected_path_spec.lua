-- tests/protected_path_spec.lua — edit, delete and move calls that name a protected path prompt under every grant,
-- a gated child is refused them, and pipe shows their full arguments before the prompt.
--   busted tests/protected_path_spec.lua
-- No network. XDG_CONFIG_HOME, XDG_DATA_HOME and XDG_STATE_HOME point into one temporary directory, and every
-- fixture path lives under it. vim.fn.confirm is stubbed; no tool body runs except in the pipe cases.

local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
tmp = assert(vim.uv.fs_realpath(tmp))
vim.env.XDG_CONFIG_HOME = tmp .. "/config"
vim.env.XDG_DATA_HOME = tmp .. "/data"
vim.env.XDG_STATE_HOME = tmp .. "/state"
local work = tmp .. "/work"
vim.fn.mkdir(work .. "/src", "p")

local straps = require("straps").setup({})
straps.config.gzip = false
straps.config.permission_review = "modal"
local registry = require("straps.registry")
local state = require("straps.state")
local pipeline = require("straps.pipeline")
local protected_paths = require("straps.protected_paths")

local config_dir = vim.fn.stdpath("config")
local data_dir = vim.fn.stdpath("data")
local state_dir = vim.fn.stdpath("state")
local ordinary = work .. "/src/ordinary.lua"
local other = work .. "/src/other.lua"

local classes = {
  { "Neovim config directory", config_dir .. "/lua/plugin.lua", "inside the Neovim config directory" },
  { "global corpus file", config_dir .. "/straps/init.lua", "inside the Neovim config directory" },
  { "credential directory", tmp .. "/config/straps/auth.json", "inside the straps credential directory" },
  { "trust store", data_dir .. "/straps/trusted.json", "the straps trust store" },
  { "session tool store", state_dir .. "/straps/session-tools/abc", "inside the straps session tool store" },
  { "data site directory", data_dir .. "/site/plugin/start.lua", "inside the Neovim data site directory" },
  { ".git component", work .. "/repo/.git/hooks/pre-commit", "inside a .git directory" },
  { ".jj component", work .. "/repo/.jj/repo/config.toml", "inside a .jj directory" },
  { ".straps.lua", work .. "/repo/.straps.lua", "a file named .straps.lua" },
  { ".nvim.lua", work .. "/repo/.nvim.lua", "a file named .nvim.lua" },
  { ".nvimrc", work .. "/repo/.nvimrc", "a file named .nvimrc" },
  { ".exrc", work .. "/repo/.exrc", "a file named .exrc" },
  { ".envrc", work .. "/repo/.envrc", "a file named .envrc" },
}

local tools = {
  { "write_file", "edit", true, function(path) return { path = path, content = "x" } end },
  { "edit_file", "edit", true, function(path) return { path = path, old_string = "a", new_string = "b" } end },
  { "patch_file", "edit", true, function(path) return { path = path, hunks = {} } end },
  { "format", "edit", false, function(path) return { path = path } end },
  { "rename_symbol", "edit", false, function(path) return { path = path, line = 1, col = 1, new_name = "renamed" } end },
  { "undo_edit", "edit", false, function(path) return { path = path, steps = 1 } end },
  { "code_action", "edit", false, function(path) return { path = path, line = 1, col = 1, index = 1 } end },
  { "fix_diagnostic", "edit", false, function(path) return { path = path, line = 1, col = 1, index = 1 } end },
  { "delete_file", "delete", false, function(path) return { path = path } end },
  { "delete_files", "delete", false, function(path) return { paths = { other, path } } end },
  { "move_file", "edit", false, function(path) return { from = other, to = path } end },
  { "move_files", "edit", false, function(path)
    return { moves = { { from = other, to = work .. "/src/moved.lua" }, { from = other, to = path } } }
  end },
}

local function parent(path) return vim.fn.fnamemodify(path, ":h") end

local function grant_kinds(name, path)
  return {
    { "cap:edit" }, { "cap:delete" }, { "editfiles:*" }, { "editdir:" .. parent(path) }, { "editdir:/" },
    { registry.tool_grant_key(name) },
    { "cap:edit", "cap:delete", "editfiles:*", "editdir:" .. parent(path), "editdir:/", registry.tool_grant_key(name) },
  }
end

local function covering_grants(tool, path)
  local name, category, path_scoped = tool[1], tool[2], tool[3]
  if category == "delete" then return { "cap:delete", registry.tool_grant_key(name) } end
  if path_scoped then return { "cap:edit", "editfiles:*", "editdir:" .. parent(path), "editdir:/" } end
  return { "cap:edit", "editfiles:*", registry.tool_grant_key(name) }
end

local function gate(name, input, keys, answer)
  local buf = state.new_session()
  for _, key in ipairs(keys) do registry.grant(buf, key) end
  local before = vim.deepcopy(registry.granted(buf))
  local prompts = {}
  local real = vim.fn.confirm
  vim.fn.confirm = function(message, choices)
    prompts[#prompts + 1] = { message = message:gsub("\n↪ ", ""), choices = choices }
    return answer or 2
  end
  local ok, allowed, reason = pcall(registry.call, "hook.confirm", name, input, { bufnr = buf })
  vim.fn.confirm = real
  local after = vim.deepcopy(registry.granted(buf))
  vim.api.nvim_buf_delete(buf, { force = true })
  assert(ok, tostring(allowed))
  return { allowed = allowed, reason = reason, prompts = prompts, grants_unchanged = vim.deep_equal(before, after) }
end

local function first_preview_line(prompt)
  return vim.split(prompt.message, "\n", { plain = true })[2]
end

local function link(target, name)
  vim.fn.mkdir(parent(name), "p")
  assert(vim.uv.fs_symlink(target, name))
end

describe("protected_paths.match", function()
  for _, class in ipairs(classes) do
    it("names " .. class[1], function()
      assert.are.equal(class[3], protected_paths.match(class[2]))
    end)
  end

  it("names the protected directories themselves", function()
    assert.are.equal("inside the Neovim config directory", protected_paths.match(config_dir))
    assert.are.equal("inside the straps credential directory", protected_paths.match(tmp .. "/config/straps"))
    assert.are.equal("inside the straps session tool store", protected_paths.match(state_dir .. "/straps/session-tools"))
    assert.are.equal("inside a .git directory", protected_paths.match(work .. "/repo/.git"))
    assert.are.equal("inside a .jj directory", protected_paths.match(work .. "/repo/.jj"))
  end)

  it("resolves a path that starts with a one-letter scheme form, which Neovim treats as relative", function()
    local path = "x://" .. ("../"):rep(40) .. config_dir:sub(2) .. "/init.lua"
    assert.are.equal("inside the Neovim config directory", protected_paths.match(path))
    local trusted = "C://" .. ("../"):rep(40) .. data_dir:sub(2) .. "/straps/trusted.json"
    assert.are.equal("the straps trust store", protected_paths.match(trusted))
  end)

  it("reports a path with a NUL byte as protected", function()
    assert.are.equal("a path with a NUL byte", protected_paths.match(work .. "/src/a\0b.lua"))
  end)

  it("follows a symlink that comes after a missing directory and ..", function()
    local link = work .. "/config_link"
    assert(vim.uv.fs_symlink(vim.fn.stdpath("config"), link))
    assert.are.equal("inside the Neovim config directory", protected_paths.match(work .. "/absent/../config_link/init.lua"))
    assert(vim.uv.fs_unlink(link))
  end)

  it("resolves .. and a relative path before it compares", function()
    assert.are.equal("inside the Neovim config directory", protected_paths.match(work .. "/missing/../../config/nvim/init.lua"))
    local cwd = vim.fn.getcwd()
    vim.cmd.cd(vim.fn.fnameescape(work))
    local relative = protected_paths.match("../config/nvim/init.lua")
    local startup = protected_paths.match(".envrc")
    vim.cmd.cd(vim.fn.fnameescape(cwd))
    assert.are.equal("inside the Neovim config directory", relative)
    assert.are.equal("a file named .envrc", startup)
  end)

  it("follows a symlink into a protected directory", function()
    vim.fn.mkdir(config_dir, "p")
    vim.fn.mkdir(work .. "/repo/.git/hooks", "p")
    link(config_dir, work .. "/links/config")
    link(work .. "/repo/.git/hooks", work .. "/links/hooks")
    link(work .. "/repo/.envrc", work .. "/links/environment")
    assert.are.equal("inside the Neovim config directory", protected_paths.match(work .. "/links/config/init.lua"))
    assert.are.equal("inside a .git directory", protected_paths.match(work .. "/links/hooks/pre-commit"))
    assert.are.equal("a file named .envrc", protected_paths.match(work .. "/links/environment"))
  end)

  it("names a path whose protected component is a symlink to an ordinary location", function()
    vim.fn.mkdir(work .. "/elsewhere", "p")
    link(work .. "/elsewhere", work .. "/worktree/.git")
    link(work .. "/src/ordinary.lua", work .. "/worktree/.envrc")
    assert.are.equal("inside a .git directory", protected_paths.match(work .. "/worktree/.git/hooks/pre-commit"))
    assert.are.equal("a file named .envrc", protected_paths.match(work .. "/worktree/.envrc"))
  end)

  for _, path in ipairs({
    ordinary,
    work .. "/repo/.gitignore",
    work .. "/repo/.github/workflows/ci.yml",
    work .. "/repo/git/hooks/pre-commit",
    work .. "/repo/.envrc.example",
    work .. "/repo/nvim.lua",
    config_dir .. "-other/init.lua",
    tmp .. "/config/straps-other/auth.json",
    data_dir .. "/straps/trusted.json.bak",
    data_dir .. "/straps/sessions/one.md.meta",
    state_dir .. "/straps/session-tools-old/abc",
  }) do
    it("does not name " .. path:sub(#tmp + 2), function()
      assert.is_nil(protected_paths.match(path))
    end)
  end

  it("returns nil for a value that is not a path", function()
    assert.is_nil(protected_paths.match(nil))
    assert.is_nil(protected_paths.match(""))
    assert.is_nil(protected_paths.match(7))
    assert.is_nil(protected_paths.match_tool_call("write_file", "text"))
    assert.is_nil(protected_paths.match_tool_call("delete_files", { paths = "text" }))
    assert.is_nil(protected_paths.match_tool_call("move_files", { moves = { "text" } }))
    assert.is_nil(protected_paths.match_tool_call("bash", { path = config_dir .. "/init.lua" }))
  end)
end)

describe("hook.confirm on a protected path", function()
  for _, tool in ipairs(tools) do
    for _, class in ipairs(classes) do
      it(tool[1] .. " on " .. class[1] .. " prompts once under each grant", function()
        local input = tool[4](class[2])
        local expected = "Protected path " .. class[2] .. ": " .. class[3] .. ". Grants do not cover it."
        for _, keys in ipairs(grant_kinds(tool[1], class[2])) do
          local label = tool[1] .. " under " .. table.concat(keys, " + ")
          local denied = gate(tool[1], input, keys)
          assert.are.equal(1, #denied.prompts, label)
          assert.are.equal(false, denied.allowed, label)
          assert.are.equal("denied by the user", denied.reason, label)
          assert.are.equal("&Yes\n&No", denied.prompts[1].choices, label)
          assert.are.equal(expected, first_preview_line(denied.prompts[1]), label)
          assert.is_true(denied.grants_unchanged, label)
        end
      end)
    end

    it(tool[1] .. " on an ordinary path prompts zero times under a grant that covers it", function()
      local input = tool[4](ordinary)
      for _, key in ipairs(covering_grants(tool, ordinary)) do
        local result = gate(tool[1], input, { key })
        assert.are.equal(0, #result.prompts, tool[1] .. " under " .. key)
        assert.are.equal(true, result.allowed, tool[1] .. " under " .. key)
      end
    end)

    it(tool[1] .. " on a protected path with no grant prompts once with Yes and No", function()
      local result = gate(tool[1], tool[4](work .. "/repo/.envrc"), {})
      assert.are.equal(1, #result.prompts)
      assert.are.equal("&Yes\n&No", result.prompts[1].choices)
      assert.are.equal(false, result.allowed)
    end)

    it(tool[1] .. " on a protected path runs after Yes and records no grant", function()
      local result = gate(tool[1], tool[4](work .. "/repo/.envrc"), { "cap:edit", "cap:delete" }, 1)
      assert.are.equal(1, #result.prompts)
      assert.are.equal(true, result.allowed)
      assert.is_true(result.grants_unchanged)
    end)

    it(tool[1] .. " on a protected path records no grant when the prompt returns a third or fourth choice", function()
      for _, answer in ipairs({ 3, 4, 5 }) do
        local result = gate(tool[1], tool[4](work .. "/repo/.envrc"), {}, answer)
        assert.are.equal(1, #result.prompts, "answer " .. answer)
        assert.are.equal(false, result.allowed, "answer " .. answer)
        assert.is_true(result.grants_unchanged, "answer " .. answer)
      end
    end)
  end

  it("an ordinary write_file with no grant still offers the directory and all-edits choices", function()
    local result = gate("write_file", { path = ordinary, content = "x" }, {})
    assert.are.equal(1, #result.prompts)
    assert.truthy(result.prompts[1].choices:find("Always &all edits", 1, true))
    assert.is_nil(result.prompts[1].message:find("Protected path", 1, true))
  end)

  it("gives the review float two choices, no grant lines and the reason on the first preview line", function()
    local dock = require("straps.dock")
    local real = dock.confirm
    local target = work .. "/repo/.envrc"
    for _, tool in ipairs(tools) do
      local buf = state.new_session()
      registry.grant(buf, "editfiles:*")
      local seen
      dock.confirm = function(_, _, spec) seen = spec return 2 end
      local ok, allowed = pcall(registry.call, "hook.confirm", tool[1], tool[4](target), { bufnr = buf })
      dock.confirm = real
      vim.api.nvim_buf_delete(buf, { force = true })
      assert(ok, tostring(allowed))
      assert.are.equal(false, allowed, tool[1])
      assert.are.same({ { label = "yes", key = "y", index = 1 }, { label = "no", key = "n", index = 2 } }, seen.choices, tool[1])
      assert.is_nil(seen.grants, tool[1])
      assert.is_nil(seen.fields, tool[1])
      assert.are.equal("Protected path " .. target .. ": a file named .envrc. Grants do not cover it.",
        vim.split(seen.preview, "\n", { plain = true })[1], tool[1])
    end
  end)

  it("prompts when the first of several delete_files paths is protected", function()
    local result = gate("delete_files", { paths = { work .. "/repo/.envrc", ordinary } }, { "cap:delete" })
    assert.are.equal(1, #result.prompts)
    assert.are.equal("Protected path " .. work .. "/repo/.envrc: a file named .envrc. Grants do not cover it.",
      first_preview_line(result.prompts[1]))
  end)

  it("prompts when the first of several move_files destinations is protected", function()
    local moves = { { from = other, to = work .. "/repo/.git/config" }, { from = other, to = ordinary } }
    local result = gate("move_files", { moves = moves }, { "cap:edit" })
    assert.are.equal(1, #result.prompts)
    assert.are.equal("Protected path " .. work .. "/repo/.git/config: inside a .git directory. Grants do not cover it.",
      first_preview_line(result.prompts[1]))
  end)

  it("prompts for a write through a symlink into the config directory", function()
    local result = gate("write_file", { path = work .. "/links/config/init.lua", content = "x" }, { "editfiles:*" })
    assert.are.equal(1, #result.prompts)
    assert.are.equal("&Yes\n&No", result.prompts[1].choices)
  end)

  it("does not check the from side of move_file and move_files", function()
    local single = gate("move_file", { from = work .. "/repo/.envrc", to = ordinary }, { "cap:edit" })
    assert.are.equal(0, #single.prompts)
    assert.are.equal(true, single.allowed)
    local several = gate("move_files", { moves = { { from = work .. "/repo/.envrc", to = ordinary } } }, { "cap:edit" })
    assert.are.equal(0, #several.prompts)
    assert.are.equal(true, several.allowed)
  end)

  for _, case in ipairs({
    { "undo_edit in history mode", "undo_edit", { path = work .. "/repo/.envrc", history = true } },
    { "code_action without an index", "code_action", { path = work .. "/repo/.envrc", line = 1, col = 1 } },
    { "fix_diagnostic without an index", "fix_diagnostic", { path = work .. "/repo/.envrc", line = 1, col = 1 } },
    { "read_file", "read_file", { path = work .. "/repo/.envrc" } },
  }) do
    it(case[1] .. " on a protected path prompts zero times", function()
      local result = gate(case[2], case[3], {})
      assert.are.equal(0, #result.prompts)
      assert.are.equal(true, result.allowed)
    end)
  end

  it("a .meta write in the default session directory prompts zero times under an edit grant", function()
    local buf = state.new_session()
    state.persist(buf)
    local meta = state.session_meta_path(vim.api.nvim_buf_get_name(buf))
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.are.equal(data_dir .. "/straps/sessions", parent(meta))
    for _, key in ipairs({ "cap:edit", "editfiles:*", "editdir:" .. parent(meta) }) do
      local result = gate("write_file", { path = meta, content = '{"title":"x"}' }, { key })
      assert.are.equal(0, #result.prompts, key)
      assert.are.equal(true, result.allowed, key)
    end
  end)
end)

describe("registry.child_permission in a gated child", function()
  local function child(name, input)
    local buf = vim.api.nvim_create_buf(false, true)
    for _, key in ipairs({ "spawn:gated", "cap:edit", "cap:delete", "editfiles:*", "editdir:/", registry.tool_grant_key(name) }) do
      registry.grant(buf, key)
    end
    local allowed, reason = registry.child_permission(name, input, { bufnr = buf })
    registry.clear_grants(buf)
    vim.api.nvim_buf_delete(buf, { force = true })
    return allowed, reason
  end

  for _, tool in ipairs(tools) do
    it("refuses " .. tool[1] .. " on each protected class", function()
      for _, class in ipairs(classes) do
        local allowed, reason = child(tool[1], tool[4](class[2]))
        assert.are.equal(false, allowed, class[1])
        assert.are.equal("subagent: " .. tool[1] .. " names a protected path (" .. class[2] .. " is " .. class[3] .. ")", reason, class[1])
      end
    end)

    it("allows " .. tool[1] .. " on an ordinary path", function()
      assert.are.equal(true, (child(tool[1], tool[4](ordinary))))
    end)
  end

  it("allows the read modes on a protected path", function()
    assert.are.equal(true, (child("undo_edit", { path = work .. "/repo/.envrc", history = true })))
    assert.are.equal(true, (child("code_action", { path = work .. "/repo/.envrc", line = 1, col = 1 })))
    assert.are.equal(true, (child("fix_diagnostic", { path = work .. "/repo/.envrc", line = 1, col = 1 })))
  end)

  it("does not refuse a session that is not a gated child", function()
    local buf = vim.api.nvim_create_buf(false, true)
    registry.grant(buf, "cap:edit")
    local allowed = registry.child_permission("write_file", { path = work .. "/repo/.envrc", content = "x" }, { bufnr = buf })
    registry.clear_grants(buf)
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.are.equal(true, allowed)
  end)

  it("gate_tool refuses the call before hook.confirm runs", function()
    local buf = state.new_session()
    for _, key in ipairs({ "spawn:gated", "cap:edit" }) do registry.grant(buf, key) end
    local confirms = 0
    local allowed, reason = registry.gate_tool("write_file", { path = work .. "/repo/.envrc", content = "x" }, { bufnr = buf },
      { confirm = function() confirms = confirms + 1 return true end })
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.are.equal(false, allowed)
    assert.are.equal("subagent: write_file names a protected path (" .. work .. "/repo/.envrc is a file named .envrc)", reason)
    assert.are.equal(0, confirms)
  end)
end)

describe("pipe into a tool that names a protected path", function()
  local real_view, real_confirm = pipeline.open_view, vim.fn.confirm
  after_each(function() pipeline.open_view, vim.fn.confirm = real_view, real_confirm end)

  local function await(fn)
    local result, done = nil, false
    fn(function(r) result, done = r, true end)
    vim.wait(20000, function() return done end, 5)
    return result
  end

  local function pipe(path)
    local buf = state.new_session()
    for _, key in ipairs({ "cap:exec", "cap:edit", "editfiles:*" }) do registry.grant(buf, key) end
    local views, prompts = {}, 0
    pipeline.open_view = function(title, sections)
      views[#views + 1] = { title = title, sections = sections }
      return function() end
    end
    vim.fn.confirm = function() prompts = prompts + 1 return 2 end
    local long = string.rep("z", 400)
    local ok, out = pcall(registry.call, "tool.pipe",
      { command = "printf " .. long, to = "write_file", field = "content", args = { path = path } }, { bufnr = buf, await = await })
    vim.api.nvim_buf_delete(buf, { force = true })
    return { ok = ok, out = out, views = views, prompts = prompts, long = long }
  end

  it("shows the full arguments and prompts once under an all-edits grant", function()
    local target = work .. "/repo/.envrc"
    local result = pipe(target)
    assert.is_false(result.ok)
    assert.are.equal(1, #result.views)
    assert.are.equal("write_file", result.views[1].title)
    assert.are.same({ { "content", result.long }, { "path", target } }, result.views[1].sections)
    assert.are.equal(1, result.prompts)
    assert.are.equal(0, vim.fn.filereadable(target))
  end)

  it("shows no view and prompts zero times for an ordinary path under the same grant", function()
    local target = work .. "/src/piped.txt"
    local result = pipe(target)
    assert(result.ok, tostring(result.out))
    assert.are.equal(0, #result.views)
    assert.are.equal(0, result.prompts)
    assert.are.equal(1, vim.fn.filereadable(target))
  end)
end)
