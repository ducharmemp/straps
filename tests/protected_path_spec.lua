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
  { "straps-org trust store", state_dir .. "/straps-org/trusted.json", "the straps-org trust store" },
  { "straps-org approval store", state_dir .. "/straps-org/approved.json", "the straps-org approval store" },
  { "straps-org schedule directory", state_dir .. "/straps-org/schedule/abc.json", "inside the straps-org schedule directory" },
  { "Neovim trust store", state_dir .. "/trust", "the Neovim trust store" },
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
    assert.are.equal("inside the straps-org schedule directory", protected_paths.match(state_dir .. "/straps-org/schedule"))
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

  describe("with protected files that are symlinks", function()
    local base = work .. "/linked"
    local store = base .. "/store"
    local made = {}
    local function place(target, name)
      link(target, name)
      made[#made + 1] = name
    end

    before_each(function()
      vim.fn.mkdir(store .. "/lua", "p")
      vim.fn.mkdir(store .. "/hooks", "p")
    end)
    after_each(function()
      for i = #made, 1, -1 do assert(vim.uv.fs_unlink(made[i])) end
      made = {}
      assert.are.equal("", vim.fn.system({ "rm", "-rf", base }))
    end)

    it("names a linked file and a file under a linked directory", function()
      place(store .. "/init.lua", config_dir .. "/linked.lua")
      place(store .. "/lua", config_dir .. "/linked")
      place(store .. "/auth", tmp .. "/config/straps/linked.json")
      place(store .. "/tool", state_dir .. "/straps/session-tools/linked")
      place(store .. "/site", data_dir .. "/site/linked")
      place(store .. "/trusted", data_dir .. "/straps/trusted.json")
      assert.are.equal("inside the Neovim config directory", protected_paths.match(config_dir .. "/linked.lua"))
      assert.are.equal("inside the Neovim config directory", protected_paths.match(config_dir .. "/linked/new.lua"))
      assert.are.equal("inside the straps credential directory", protected_paths.match(tmp .. "/config/straps/linked.json"))
      assert.are.equal("inside the straps session tool store", protected_paths.match(state_dir .. "/straps/session-tools/linked"))
      assert.are.equal("inside the Neovim data site directory", protected_paths.match(data_dir .. "/site/linked/plugin/a.lua"))
      assert.are.equal("the straps trust store", protected_paths.match(data_dir .. "/straps/trusted.json"))
    end)

    it("names a protected link that another link leads to", function()
      place(store .. "/init.lua", config_dir .. "/linked.lua")
      place(store .. "/hooks", base .. "/repo/.git")
      place(store .. "/environment", base .. "/repo/.envrc")
      place(config_dir .. "/linked.lua", base .. "/a")
      place("a", base .. "/b")
      place("repo/.git", base .. "/c")
      place("repo/.envrc", base .. "/d")
      place(config_dir, base .. "/e")
      assert.are.equal("inside the Neovim config directory", protected_paths.match(base .. "/b"))
      assert.are.equal("inside a .git directory", protected_paths.match(base .. "/c/pre-commit"))
      assert.are.equal("a file named .envrc", protected_paths.match(base .. "/d"))
      assert.are.equal("inside the Neovim config directory", protected_paths.match(base .. "/e/linked.lua"))
    end)

    it("names a linked .git and .envrc whatever . and .. the path has", function()
      place(store .. "/hooks", base .. "/repo/.git")
      place(store .. "/environment", base .. "/repo/.envrc")
      for _, middle in ipairs({ "/./repo/", "/repo/./", "/repo/../repo/", "/absent/../repo/", "//repo//" }) do
        assert.are.equal("inside a .git directory", protected_paths.match(base .. middle .. ".git/pre-commit"), middle)
        assert.are.equal("inside a .git directory", protected_paths.match(base .. middle .. ".git"), middle)
        assert.are.equal("a file named .envrc", protected_paths.match(base .. middle .. ".envrc"), middle)
      end
      local cwd = vim.fn.getcwd()
      vim.cmd.cd(vim.fn.fnameescape(base .. "/repo"))
      local relative = { protected_paths.match("./.git/pre-commit"), protected_paths.match("./.envrc") }
      vim.cmd.cd(vim.fn.fnameescape(cwd))
      assert.are.same({ "inside a .git directory", "a file named .envrc" }, relative)
    end)

    it("names a protected link that a path with /./, a relative path or ~ leads to", function()
      place(store .. "/hooks", base .. "/repo/.git")
      place(store .. "/init.lua", config_dir .. "/linked.lua")
      place("repo", base .. "/outer")
      place("repo/.git", base .. "/c")
      place(config_dir .. "/linked.lua", base .. "/a")
      for _, path in ipairs({ "/c/./pre-commit", "/./c/pre-commit", "/outer/./../c/./pre-commit" }) do
        assert.are.equal("inside a .git directory", protected_paths.match(base .. path), path)
      end
      local cwd, home = vim.fn.getcwd(), vim.env.HOME
      vim.cmd.cd(vim.fn.fnameescape(base))
      vim.env.HOME = base
      local found = {}
      for i, path in ipairs({ "./c/pre-commit", "c/./pre-commit", "~/c/./pre-commit", "~/./a" }) do found[i] = protected_paths.match(path) or "none" end
      vim.env.HOME = home
      vim.cmd.cd(vim.fn.fnameescape(cwd))
      local git, config = "inside a .git directory", "inside the Neovim config directory"
      assert.are.same({ git, git, git, config }, found)
    end)

    it("reports a path with more links than one lookup follows", function()
      place(store .. "/init.lua", config_dir .. "/linked.lua")
      place(config_dir .. "/linked.lua", base .. "/a")
      place(store, base .. "/x")
      local function after(count) return protected_paths.match(base .. "/" .. ("x/../"):rep(count) .. "a") end
      assert.are.equal("inside the Neovim config directory", after(38))
      assert.is_nil(protected_paths.match(base .. "/" .. ("x/../"):rep(40) .. "ordinary"))
      for _, count in ipairs({ 40, 41, 100 }) do assert.are.equal("a path that cannot be resolved", after(count), count) end
    end)

    it("names a protected link below a relative name that starts with ~", function()
      place(store .. "/init.lua", config_dir .. "/linked.lua")
      place(config_dir .. "/linked.lua", base .. "/~straps-link")
      place(config_dir .. "/linked.lua", base .. "/a")
      place(config_dir, base .. "/~straps-config")
      vim.fn.mkdir(base .. "/~straps-directory", "p")
      local cwd, found = vim.fn.getcwd(), {}
      vim.cmd.cd(vim.fn.fnameescape(base))
      for i, path in ipairs({ "~straps-link", "~straps-config/linked.lua", "~straps-directory/../a", "~straps-config/new.lua" }) do
        found[i] = protected_paths.match(path) or "none"
      end
      local ordinary_file = protected_paths.match("~straps-directory/x")
      vim.cmd.cd(vim.fn.fnameescape(cwd))
      local config = "inside the Neovim config directory"
      assert.are.same({ config, config, config, config }, found)
      assert.is_nil(ordinary_file)
    end)

    it("reports a path whose text the tool expands to another place", function()
      place(store .. "/init.lua", config_dir .. "/linked.lua")
      place(config_dir .. "/linked.lua", base .. "/a")
      local cwd, home = vim.fn.getcwd(), vim.env.HOME
      vim.env.HOME, vim.env.STRAPS_TEST_NAME = base, "a"
      local variable, plain = protected_paths.match("~/$STRAPS_TEST_NAME"), protected_paths.match("~/ordinary")
      vim.env.HOME, vim.env.STRAPS_TEST_NAME = home, nil
      vim.fn.mkdir(base .. "/ab:\\\\x", "p")
      vim.cmd.cd(vim.fn.fnameescape(base))
      local up = "ab:\\\\x/../../../"
      local created = { protected_paths.match(up .. "config/nvim/new.lua"), protected_paths.match(up .. "data/nvim/straps/trusted.json") }
      local ordinary_file = protected_paths.match("ab:\\\\x/new.lua")
      vim.cmd.cd(vim.fn.fnameescape(cwd))
      assert.are.equal("a path that cannot be resolved", variable)
      assert.is_nil(plain)
      assert.are.same({ "inside the Neovim config directory", "the straps trust store" }, created)
      assert.is_nil(ordinary_file)
    end)

    it("gives the file tools the place that it compares, when Neovim leaves a ~ in the expanded path", function()
      local cwd, home = vim.fn.getcwd(), vim.env.HOME
      vim.fn.mkdir(base .. "/home/target", "p")
      vim.fn.mkdir(base .. "/work", "p")
      vim.fn.writefile({ "text" }, base .. "/work/from.lua")
      vim.env.HOME, vim.env.STRAPS_TEST_NAME = base .. "/home", "/target"
      vim.cmd.cd(vim.fn.fnameescape(base .. "/work"))
      local path = "~$STRAPS_TEST_NAME/new.lua"
      local full, key, given = state.file_path(path), state.path_key(path), state.file_path("from.lua")
      local moved, err = pcall(registry.call, "tool.move_file", { from = "from.lua", to = path }, { bufnr = 0, await = function(start)
        local result, done
        start(function(...) result, done = { n = select("#", ...), ... }, true end)
        vim.wait(5000, function() return done end, 5)
        return unpack(result, 1, result.n)
      end })
      vim.cmd.cd(vim.fn.fnameescape(cwd))
      vim.env.HOME, vim.env.STRAPS_TEST_NAME = home, nil
      assert.are.equal(base .. "/work/~/target/new.lua", full)
      assert.are.equal(full, key)
      assert.are.equal(base .. "/work/from.lua", given)
      assert.is_true(moved, tostring(err))
      assert.is_nil(vim.uv.fs_stat(base .. "/home/target/new.lua"))
      assert.is_truthy(vim.uv.fs_stat(full))
    end)

    describe("with a path whose expansion keeps a ~", function()
      local path = "~$STRAPS_TEST_NAME/x.lua"
      local cwd, home, other
      before_each(function()
        cwd, home, other = vim.fn.getcwd(), vim.env.HOME, nil
        for place, text in pairs({ home = "wrong", ["work/~"] = "right" }) do
          vim.fn.mkdir(base .. "/" .. place .. "/target", "p")
          vim.fn.writefile({ text }, base .. "/" .. place .. "/target/x.lua")
        end
        vim.env.HOME, vim.env.STRAPS_TEST_NAME = base .. "/home", "/target"
        vim.cmd.cd(vim.fn.fnameescape(base .. "/work"))
      end)
      after_each(function()
        if other then vim.api.nvim_buf_delete(other, { force = true }) end
        vim.cmd.cd(vim.fn.fnameescape(cwd))
        vim.env.HOME, vim.env.STRAPS_TEST_NAME = home, nil
      end)

      local function buffer(place)
        other = vim.fn.bufadd(base .. "/" .. place .. "/target/x.lua")
        vim.fn.bufload(other)
        return other
      end

      it("grants the directory and the project of the file that is written", function()
        vim.fn.mkdir(base .. "/home/.git", "p")
        vim.fn.mkdir(base .. "/work/.git", "p")
        for _, case in ipairs({ { 3, "", "/work/~/target" }, { 4, "", "/work" }, { 3, "/new", "/work/~/target/new" }, { 4, "/new", "/work" } }) do
          local choice, below, directory = unpack(case)
          local before = {}
          local real = registry.grant
          registry.grant = function(buf, key) before[#before + 1] = key return real(buf, key) end
          local result = gate("write_file", { path = "~$STRAPS_TEST_NAME" .. below .. "/x.lua", content = "x" }, {}, choice)
          registry.grant = real
          assert.are.same({ "editdir:" .. vim.uv.fs_realpath(base) .. directory }, before)
          assert.is_true(result.allowed)
        end
      end)

      it("finds the text and the buffer of the file that is written", function()
        assert.are.equal("right", state.file_text(path))
        buffer("home")
        assert.is_nil(state.find_buf(path))
        assert.are.equal("right", state.file_text(path))
        vim.api.nvim_buf_delete(other, { force = true })
        assert.are.equal(buffer("work/~"), state.find_buf(path))
      end)

      it("moves the file that is named", function()
        for tool, input in pairs({
          move_file = { from = path, to = base .. "/one.lua" }, move_files = { moves = { { from = path, to = base .. "/two.lua" } } },
        }) do
          vim.fn.writefile({ "right" }, base .. "/work/~/target/x.lua")
          local moved, err = pcall(registry.call, "tool." .. tool, input, { bufnr = 0, await = function(start)
            local result, done
            start(function(...) result, done = { n = select("#", ...), ... }, true end)
            vim.wait(5000, function() return done end, 5)
            return unpack(result, 1, result.n)
          end })
          assert.is_true(moved, tostring(err))
          assert.are.same({ "right" }, vim.fn.readfile(input.to or input.moves[1].to), tool)
          assert.are.same({ "wrong" }, vim.fn.readfile(base .. "/home/target/x.lua"), tool)
        end
      end)
    end)

    it("offers no grant for a path that no tool can write", function()
      local cwd, gone = vim.fn.getcwd(), base .. "/gone-gate"
      vim.fn.mkdir(gone, "p")
      vim.cmd.cd(vim.fn.fnameescape(gone))
      vim.fn.delete(gone, "d")
      local result = gate("write_file", { path = "x.lua", content = "x" }, {}, 3)
      vim.cmd.cd(vim.fn.fnameescape(cwd))
      local remote = gate("write_file", { path = "oil:///x.lua", content = "x" }, {}, 3)
      for _, each in ipairs({ result, remote }) do
        assert.is_false(each.allowed)
        assert.is_true(each.grants_unchanged)
        assert.are.equal("&Yes\n&No", each.prompts[1].choices)
      end
    end)

    it("refuses a relative path in a working directory that was deleted", function()
      local cwd, gone = vim.fn.getcwd(), base .. "/gone"
      vim.fn.mkdir(gone, "p")
      vim.cmd.cd(vim.fn.fnameescape(gone))
      vim.fn.delete(gone, "d")
      vim.fn.mkdir(base .. "/home/target", "p")
      vim.fn.writefile({ "wrong" }, base .. "/home/target/x.lua")
      local ok, err = pcall(state.file_path, "x.lua", "write_file")
      local full = state.file_path("/a/x.lua")
      local text = state.file_text((vim.fn.fnamemodify(base, ":p") .. "home/target/x.lua"):sub(2))
      vim.cmd.cd(vim.fn.fnameescape(cwd))
      assert.is_false(ok)
      assert.are.equal("write_file: the working directory does not exist, so a full path is needed: x.lua", err)
      assert.are.equal("/a/x.lua", full)
      assert.are.equal("", text)
    end)

    it("names a path that enters .git and leaves it again", function()
      assert.are.equal("inside a .git directory", protected_paths.match(base .. "/repo/.git/../src/a.lua"))
    end)

    it("does not name a file reached through ordinary links, and reports a link loop", function()
      place(store, base .. "/a")
      place("a/lua", base .. "/b")
      place("loop2", base .. "/loop1")
      place("loop1", base .. "/loop2")
      assert.is_nil(protected_paths.match(base .. "/b/x.lua"))
      assert.are.equal("a path that cannot be resolved", protected_paths.match(base .. "/loop1/x"))
    end)

    it("reports a path that is too long to read", function()
      if vim.uv.os_uname().sysname == "Darwin" then return pending("macOS limits a path to 1024 bytes") end
      local step = ("d"):rep(200)
      local function deepen(path, count)
        for _ = 1, count do
          path = path .. "/" .. step
          assert(vim.uv.fs_mkdir(path, 448))
        end
        return path
      end
      vim.fn.mkdir(config_dir .. "/n1/n2/n3/n4", "p")
      vim.fn.mkdir(base .. "/near", "p")
      place(deepen(base .. "/near", 10), base .. "/far")
      local deep = deepen(base .. "/far", 12)
      place(config_dir .. "/n1/n2/n3/n4", deep .. "/out")
      assert.are.equal("a path that cannot be resolved", protected_paths.match(deep .. "/out/../../../../init.lua"))
    end)

    it("reports a link whose target cannot be read", function()
      place(store, base .. "/closed")
      local readlink = vim.uv.fs_readlink
      vim.uv.fs_readlink = function(path)
        if path:find("closed", 1, true) then return nil, "EACCES: permission denied", "EACCES" end
        return readlink(path)
      end
      local matched, found = pcall(protected_paths.match, base .. "/closed/new.lua")
      vim.uv.fs_readlink = readlink
      assert(matched, found)
      assert.are.equal("a path that cannot be resolved", found)
    end)

    it("reports a resolved path that reaches the length limit of the system", function()
      local real = vim.uv.fs_realpath(base)
      local function match(length)
        local path = real .. "/missing/" .. ("n/"):rep(2100)
        return protected_paths.match(path:sub(1, length - 1) .. "x")
      end
      assert.is_nil(match(4095))
      assert.are.equal("a path that cannot be resolved", match(4096))
    end)

    it("prompts under every grant", function()
      place(store .. "/init.lua", config_dir .. "/linked.lua")
      place(config_dir .. "/linked.lua", base .. "/a")
      for _, path in ipairs({ config_dir .. "/linked.lua", base .. "/a" }) do
        local result = gate("write_file", { path = path, content = "x" }, { "cap:edit", "editfiles:*", "editdir:/" })
        assert.are.equal(1, #result.prompts, path)
        assert.are.equal(false, result.allowed, path)
      end
    end)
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
    state_dir .. "/straps-org/other.json",
    state_dir .. "/straps-org/approved.json.bak",
    state_dir .. "/straps-org/schedule-other/abc.json",
    state_dir .. "/trust-other",
    data_dir .. "/straps/sessions/one.md.meta",
    state_dir .. "/straps/session-tools-old/abc",
  }) do
    it("does not name " .. path:sub(#tmp + 2), function()
      assert.is_nil(protected_paths.match(path))
    end)
  end

  it("returns nil for a value that is not a path", function()
    assert.is_nil(protected_paths.match("https://example.com/a"))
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

  it("refuses a link that leads to a linked protected file", function()
    vim.fn.mkdir(config_dir, "p")
    link(ordinary, config_dir .. "/child.lua")
    link(config_dir .. "/child.lua", work .. "/child_link")
    local allowed, reason = child("write_file", { path = work .. "/child_link", content = "x" })
    assert(vim.uv.fs_unlink(work .. "/child_link"))
    assert(vim.uv.fs_unlink(config_dir .. "/child.lua"))
    assert.are.equal(false, allowed)
    assert.are.equal("subagent: write_file names a protected path (" .. work .. "/child_link is inside the Neovim config directory)", reason)
  end)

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
