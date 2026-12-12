-- tests/editor_spec.lua — editor-native tools (straps.editor).
--   busted tests/editor_spec.lua
-- No network, no real LSP server. Covers: registration + schema; diagnostics
-- formatting (seeded via vim.diagnostic.set) and the empty case; tree-sitter
-- symbols/read_symbol on a Lua file (skipped-with-note if the lua parser is
-- unavailable headless); the graceful "no LSP client" fallback for
-- definition/references (driven through a real ctx.await); and that the five
-- names are in hook.confirm's auto-allow set.

local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path


-- Isolate any session writes (defensive; these tools don't create sessions).
require("straps").config.session_dir = vim.fn.tempname()

local registry = require("straps.registry")
require("straps.tools").register()  -- hook.confirm (with the auto-allow set)
require("straps.editor").register() -- editor-native tools

local unpack = unpack or table.unpack
local function pack(...) return { n = select("#", ...), ... } end

-- Minimal ctx.await driver: run a thunk that uses ctx.await inside a coroutine,
-- resolve resumes it via vim.schedule (as the loop does), then vim.wait for it.
local function drive(thunk, timeout_ms)
  local out, raised, finished, co
  local ctx = {
    bufnr = 0,
    await = function(start)
      local resolved = false
      start(function(...)
        if resolved then return end
        resolved = true
        local a = pack(...)
        vim.schedule(function()
          if coroutine.status(co) == "suspended" then
            local ok, e = coroutine.resume(co, unpack(a, 1, a.n))
            if not ok then finished = true; error(e) end
          end
        end)
      end)
      return coroutine.yield()
    end,
  }
  co = coroutine.create(function()
    local ok, r = pcall(thunk, ctx)
    if ok then out = r else raised = r end
    finished = true
  end)
  local ok, err = coroutine.resume(co)
  if not ok then error(err) end
  vim.wait(timeout_ms or 8000, function() return finished end, 20)
  assert(finished, "drive: thunk did not finish within timeout")
  return out, raised
end

local function drive_err(thunk, timeout_ms)
  local out, raised = drive(thunk, timeout_ms)
  assert(raised ~= nil, "expected the tool to raise, got: " .. tostring(out))
  return tostring(raised)
end

local function write_file(path, text)
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end

-- ---------------------------------------------------------------- registration

it("editor read-only tools registered as kind 'tool' with an input_schema", function()
  for _, n in ipairs({ "diagnostics", "diagnostic_at", "diagnostic_next", "lsp_status",
    "declaration", "definition", "type_definition", "implementation", "references",
    "tree_sitter_status", "node_at", "read_node", "symbols", "read_symbol",
    "fix_diagnostic", "read_findings" }) do
    local e = registry.get("tool." .. n)
    assert(e, "tool." .. n .. " not registered")
    assert(e.kind == "tool", "tool." .. n .. " wrong kind: " .. tostring(e.kind))
    assert(type(e.input_schema) == "table", "tool." .. n .. " missing input_schema")
    assert(e.input_schema.type == "object", "tool." .. n .. " schema not an object")
  end
end)

-- ------------------------------------------------------------------ diagnostics

it("diagnostics formats seeded diagnostics as file:line:col: SEVERITY message", function()
  local path = vim.fn.tempname() .. ".txt"
  write_file(path, "one\ntwo\nthree\n")
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  local ns = vim.api.nvim_create_namespace("straps_test_diag")
  vim.diagnostic.set(ns, buf, {
    { lnum = 0, col = 0, severity = vim.diagnostic.severity.ERROR, message = "boom", source = "tlint" },
    { lnum = 1, col = 2, severity = vim.diagnostic.severity.WARN, message = "careful" },
  })
  local out = registry.call("tool.diagnostics", { path = path }, { bufnr = 0 })
  assert(out:find(":1:1: ERROR boom [tlint]", 1, true), "error line missing:\n" .. out)
  assert(out:find(":2:3: WARN careful", 1, true), "warn line (1-based col) missing:\n" .. out)
end)

it("diagnostics with no diagnostics returns 'no diagnostics'", function()
  local path = vim.fn.tempname() .. ".txt"
  write_file(path, "clean\n")
  local out = registry.call("tool.diagnostics", { path = path }, { bufnr = 0 })
  assert(out == "no diagnostics", "expected 'no diagnostics', got: " .. tostring(out))
end)

it("diagnostic_at and diagnostic_next expose position-oriented diagnostics", function()
  local path = vim.fn.tempname() .. ".txt"
  write_file(path, "one\ntwo\nthree\n")
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  local ns = vim.api.nvim_create_namespace("straps_test_diag_nav")
  vim.diagnostic.set(ns, buf, {
    { lnum = 0, col = 0, end_lnum = 0, end_col = 3, severity = vim.diagnostic.severity.ERROR, message = "first" },
    { lnum = 2, col = 1, severity = vim.diagnostic.severity.WARN, message = "third" },
  })
  local at = registry.call("tool.diagnostic_at", { path = path, line = 1, col = 2 }, { bufnr = 0 })
  assert(at:find("ERROR first", 1, true), "diagnostic_at missed covering diagnostic: " .. at)
  local next_out = registry.call("tool.diagnostic_next", { path = path, line = 1, col = 3 }, { bufnr = 0 })
  assert(next_out:find(":3:2: WARN third", 1, true), "diagnostic_next wrong: " .. next_out)
  local prev_out = registry.call("tool.diagnostic_next", { path = path, line = 1, col = 1, direction = "prev" }, { bufnr = 0 })
  assert(prev_out:find("WARN third", 1, true), "diagnostic prev wrap wrong: " .. prev_out)
end)

it("fix_diagnostic reports no diagnostic before asking LSP", function()
  local path = vim.fn.tempname() .. ".txt"
  write_file(path, "clean\n")
  local out = drive(function(ctx)
    return registry.call("tool.fix_diagnostic", { path = path, line = 1, col = 1 }, ctx)
  end)
  assert(out == "fix_diagnostic: no diagnostic at that position", "unexpected: " .. tostring(out))
end)

-- --------------------------------------------------------- symbols / read_symbol

local lua_src = table.concat({
  "local M = {}",
  "",
  "local function alpha()",
  "  return 1",
  "end",
  "",
  "function M.beta(x)",
  "  return x + 1",
  "end",
  "",
  "return M",
}, "\n") .. "\n"

local lua_path = vim.fn.tempname() .. ".lua"
write_file(lua_path, lua_src)
local probe = vim.fn.bufadd(lua_path)
vim.fn.bufload(probe)
vim.bo[probe].filetype = "lua"
local has_lua_parser = pcall(vim.treesitter.get_parser, probe, "lua")

if not has_lua_parser then
  print("SKIP  symbols/read_symbol: no tree-sitter lua parser in this environment")
else
  it("symbols lists both functions with line ranges (tree-sitter)", function()
    local out = registry.call("tool.symbols", { path = lua_path }, { bufnr = 0 })
    assert(out:find("alpha", 1, true), "alpha missing from outline:\n" .. out)
    assert(out:find("M.beta", 1, true), "M.beta missing from outline:\n" .. out)
    assert(out:find("function", 1, true), "kind label missing:\n" .. out)
    assert(out:find("L%d+%-%d+"), "line range missing:\n" .. out)
  end)

  it("tree_sitter_status and node_at expose parser/node details", function()
    local status = registry.call("tool.tree_sitter_status", { path = lua_path }, { bufnr = 0 })
    assert(status:find("tree-sitter parser ready", 1, true), "status wrong:\n" .. status)
    assert(status:find("root=chunk", 1, true) or status:find("root=source_file", 1, true), "root missing:\n" .. status)
    local node = registry.call("tool.node_at", { path = lua_path, line = 3, col = 16 }, { bufnr = 0 })
    assert(node:find("function", 1, true) or node:find("identifier", 1, true), "node type missing:\n" .. node)
    assert(node:find("parents:", 1, true), "parent chain missing:\n" .. node)
  end)

  it("read_node returns an enclosing tree-sitter node with numbered lines", function()
    local out = registry.call("tool.read_node", {
      path = lua_path, line = 4, col = 9, ancestor = "function_declaration",
    }, { bufnr = 0 })
    assert(out:find("function_declaration", 1, true), "node header missing:\n" .. out)
    assert(out:find("local function alpha()", 1, true), "node text missing:\n" .. out)
    assert(out:match("\n%s*%d+\t"), "numbered lines missing:\n" .. out)
  end)

  it("read_symbol returns the body of a named function (numbered)", function()
    local out = registry.call("tool.read_symbol", { path = lua_path, name = "alpha" }, { bufnr = 0 })
    assert(out:find("local function alpha()", 1, true), "alpha body missing:\n" .. out)
    assert(out:find("return 1", 1, true), "alpha body incomplete:\n" .. out)
    assert(out:match("^%s*%d+\t"), "output not line-numbered like read_file:\n" .. out)
    assert(not out:find("M.beta", 1, true), "read_symbol leaked another symbol:\n" .. out)
  end)

  it("fn.enclosing_symbols maps lines to the innermost outline symbol, from a buffer or a path", function()
    local from_path = registry.call("fn.enclosing_symbols", lua_path, { 1, 4, 8 })
    assert.are.same({ name = "alpha", kind = "function", sr = 3, er = 5 }, from_path[4])
    assert.are.same({ name = "M.beta", kind = "function", sr = 7, er = 9 }, from_path[8])
    assert.is_nil(from_path[1])
    local b = vim.fn.bufadd(lua_path)
    vim.fn.bufload(b)
    vim.bo[b].filetype = "lua"
    vim.api.nvim_buf_set_lines(b, 0, 0, false, { "-- unsaved", "-- lines" })
    local from_buf = registry.call("fn.enclosing_symbols", b, { 6 })
    assert.are.same({ name = "alpha", kind = "function", sr = 5, er = 7 }, from_buf[6])
    vim.api.nvim_buf_set_lines(b, 0, 2, false, {})
    vim.bo[b].modified = false
    local txt = vim.fn.tempname() .. ".nosuchlang"
    write_file(txt, "plain\n")
    local none, why = registry.call("fn.enclosing_symbols", txt, { 1 })
    assert.is_nil(none)
    assert.truthy(why)
  end)

  it("read_findings prints each hit's enclosing function once, marking hit lines", function()
    local out = registry.call("tool.read_findings", {
      locations = { lua_path .. ":4", lua_path .. ":3", lua_path .. ":8" },
    }, { bufnr = 0 })
    local _, headers = out:gsub("\n?== ", "")
    assert.are.equal(2, headers, out)
    assert.truthy(out:find("L3-5  function alpha\n", 1, true), out)
    assert.truthy(out:find("L7-9  function M.beta\n", 1, true), out)
    assert.falsy(out:find("\n  6\t", 1, true), out)
    assert.truthy(out:find("> 3\tlocal function alpha()", 1, true), out)
    assert.truthy(out:find("> 4\t  return 1", 1, true), out)
    assert.truthy(out:find("  5\tend", 1, true), out)
    assert.truthy(out:find("> 8\t  return x + 1", 1, true), out)
    assert.falsy(out:find("\t  return M", 1, true), out)
  end)

  it("read_findings gives a context window for a hit outside any function", function()
    local out = registry.call("tool.read_findings", { locations = { lua_path .. ":11" }, context = 1 }, { bufnr = 0 })
    assert.truthy(out:find("L10-11  window", 1, true), out)
    assert.truthy(out:find("> 11\treturn M", 1, true), out)
    assert.falsy(out:find("\t  return x + 1", 1, true), out)
  end)

  it("read_findings reads a window for a unit over 200 lines and for a file without a parser", function()
    local long = { "local function huge()" }
    for i = 1, 210 do long[#long + 1] = "  local v" .. i .. " = " .. i end
    long[#long + 1] = "end"
    local long_path = vim.fn.tempname() .. ".lua"
    write_file(long_path, table.concat(long, "\n") .. "\n")
    local out = registry.call("tool.read_findings", { locations = { long_path .. ":100" }, context = 2 }, { bufnr = 0 })
    assert.truthy(out:find("L98-102  function huge L1-212, window", 1, true), out)
    local txt = vim.fn.tempname() .. ".nosuchlang"
    write_file(txt, "a\nb\nc\nd\ne\n")
    out = registry.call("tool.read_findings", { locations = { txt .. ":3" }, context = 1 }, { bufnr = 0 })
    assert.truthy(out:find("L2-4  window\n  2\tb\n> 3\tc\n  4\td", 1, true), out)
  end)

  it("read_findings notes unsaved changes, a line past the end, and cuts the range that crosses the budget", function()
    local b = vim.fn.bufadd(lua_path)
    vim.fn.bufload(b)
    vim.api.nvim_buf_set_lines(b, 0, 0, false, { "-- unsaved" })
    local out = registry.call("tool.read_findings", { locations = { lua_path .. ":5", lua_path .. ":999" } }, { bufnr = 0 })
    vim.api.nvim_buf_set_lines(b, 0, 1, false, {})
    vim.bo[b].modified = false
    assert.truthy(out:find("function alpha  (buffer has unsaved changes)", 1, true), out)
    assert.truthy(out:find("line 999 is past the end of", 1, true), out)
    out = registry.call("tool.read_findings", { locations = { lua_path .. ":4", lua_path .. ":8" }, max_lines = 5 }, { bufnr = 0 })
    assert.truthy(out:find("L7-9  function M.beta\n  7\tfunction M.beta(x)\n> 8\t  return x + 1\n[", 1, true), out)
    assert.truthy(out:find(":9-9]", 1, true), out)
    local ok, err = pcall(registry.call, "tool.read_findings", { locations = { lua_path .. ":0" } }, { bufnr = 0 })
    assert.is_false(ok)
    assert.truthy(tostring(err):find("bad location", 1, true), tostring(err))
  end)

  it("read_findings reloads a buffer whose file changed on disk and says so", function()
    local path = vim.fn.tempname() .. ".lua"
    write_file(path, "local function f()\n  return 'old'\nend\n")
    registry.call("tool.read_findings", { locations = { path .. ":2" } }, { bufnr = 0 })
    write_file(path, "local function f()\n  return 'new'\nend\n")
    local later = os.time() + 5
    vim.uv.fs_utime(path, later, later)
    local out = registry.call("tool.read_findings", { locations = { path .. ":2" } }, { bufnr = 0 })
    assert.truthy(out:find("changed on disk since it was last loaded", 1, true), out)
    assert.truthy(out:find("> 2\t  return 'new'", 1, true), out)
  end)

  it("read_findings lists at most 50 left-out ranges and counts the rest", function()
    local many = {}
    for i = 1, 60 do
      local p2 = vim.fn.tempname() .. ".txt"
      write_file(p2, "x\n")
      many[#many + 1] = p2 .. ":1"
    end
    table.insert(many, 1, lua_path .. ":4")
    local out = registry.call("tool.read_findings", { locations = many, max_lines = 3 }, { bufnr = 0 })
    assert.truthy(out:find(" and 10 more]", 1, true), out)
    local _, listed = out:gsub("%.txt:1", "")
    assert.are.equal(50, listed)
  end)

  it("read_findings lists files past the budget without loading them", function()
    local other = vim.fn.tempname() .. ".lua"
    write_file(other, "local z = 1\n")
    local out = registry.call("tool.read_findings", { locations = { lua_path .. ":4", other .. ":1" }, max_lines = 3 }, { bufnr = 0 })
    assert.truthy(out:find(other .. ":1]", 1, true), out)
    assert.are.equal(-1, vim.fn.bufnr(other))
  end)

  it("read_findings merges overlapping windows into one range", function()
    local out = registry.call("tool.read_findings", { locations = { lua_path .. ":10", lua_path .. ":11" }, context = 1 }, { bufnr = 0 })
    local _, headers = out:gsub("\n?== ", "")
    assert.are.equal(1, headers, out)
    assert.truthy(out:find("L9-11  window\n", 1, true), out)
    assert.truthy(out:find("> 10\t", 1, true), out)
    assert.truthy(out:find("> 11\treturn M", 1, true), out)
  end)

  it("read_findings stops at max_lines and lists the ranges it left out", function()
    local out = registry.call("tool.read_findings", {
      locations = { lua_path .. ":4", lua_path .. ":8" }, max_lines = 3,
    }, { bufnr = 0 })
    assert.truthy(out:find("L3-5  function alpha", 1, true), out)
    assert.falsy(out:find("return x + 1", 1, true), out)
    assert.truthy(out:find("[budget of 3 lines reached; not shown: ", 1, true), out)
    assert.truthy(out:find(":7-9]", 1, true), out)
  end)

  it("read_findings reads the session findings list when no locations are given", function()
    vim.fn.setqflist({}, " ", { items = { { filename = lua_path, lnum = 8, text = "x" } } })
    local out = registry.call("tool.read_findings", {}, { bufnr = 0 })
    assert.truthy(out:find("L7-9  function M.beta", 1, true), out)
    vim.fn.setqflist({}, " ", { items = {} })
    assert.are.equal("no locations: run grep first, or pass locations",
      registry.call("tool.read_findings", {}, { bufnr = 0 }))
  end)

  it("read_findings reports a missing file and a malformed location", function()
    local out = registry.call("tool.read_findings", { locations = { "/no/such/file.lua:3", lua_path .. ":4" } }, { bufnr = 0 })
    assert.truthy(out:find("[skipped: read_findings: no such file: /no/such/file.lua]", 1, true), out)
    assert.truthy(out:find("function alpha", 1, true), out)
    local ok, err = pcall(registry.call, "tool.read_findings", { locations = { "nocolon" } }, { bufnr = 0 })
    assert.is_false(ok)
    assert.truthy(tostring(err):find("bad location nocolon", 1, true), tostring(err))
    for _, bad in ipairs({ {}, { a = lua_path .. ":2" } }) do
      ok, err = pcall(registry.call, "tool.read_findings", { locations = bad }, { bufnr = 0 })
      assert.is_false(ok)
      assert.truthy(tostring(err):find("non-empty list", 1, true), tostring(err))
    end
  end)

  it("read_symbol on an unknown name returns the not-found message", function()
    local out = registry.call("tool.read_symbol", { path = lua_path, name = "nope" }, { bufnr = 0 })
    assert(out == "no symbol named nope in " .. lua_path,
      "unexpected not-found message: " .. tostring(out))
  end)
end

-- ------------------------------------------------ definition / references (no LSP)

it("definition with no LSP client and no tags raises a no-client error", function()
  local path = vim.fn.tempname() .. ".py"
  write_file(path, "x = 1\n")
  -- col 3 sits on '=', so there is no identifier under the position and no
  -- tags are consulted: we land straight on the no-client message.
  local out = drive_err(function(ctx)
    return registry.call("tool.definition", { path = path, line = 1, col = 3 }, ctx)
  end)
  assert(out:find("no LSP client", 1, true), "expected no-client fallback, got: " .. tostring(out))
  assert(out:find("python", 1, true), "fallback should name the filetype: " .. tostring(out))
end)

it("references with no LSP client and no tags raises a no-client error", function()
  local path = vim.fn.tempname() .. ".py"
  write_file(path, "y = 2\n")
  local out = drive_err(function(ctx)
    return registry.call("tool.references", { path = path, line = 1, col = 3 }, ctx)
  end)
  assert(out:find("no LSP client", 1, true), "expected no-client fallback, got: " .. tostring(out))
end)

it("declaration/type_definition/implementation no-client messages name the method", function()
  local path = vim.fn.tempname() .. ".py"
  write_file(path, "z = 3\n")
  for _, n in ipairs({ "declaration", "type_definition", "implementation" }) do
    local out = drive_err(function(ctx)
      return registry.call("tool." .. n, { path = path, line = 1, col = 1 }, ctx)
    end)
    assert(out:find("no LSP client", 1, true), n .. " fallback wrong: " .. tostring(out))
  end
end)

it("lsp_status reports no attached client for a file", function()
  local path = vim.fn.tempname() .. ".py"
  write_file(path, "z = 3\n")
  local out = drive(function(ctx)
    return registry.call("tool.lsp_status", { path = path }, ctx)
  end)
  assert(out:find("no LSP client attached", 1, true), "unexpected: " .. tostring(out))
  assert(out:find("python", 1, true), "should include filetype: " .. tostring(out))
end)

it("expanded editor read-only tools are auto-allowed by hook.confirm", function()
  for _, n in ipairs({ "diagnostic_at", "diagnostic_next", "lsp_status", "declaration",
    "type_definition", "implementation", "tree_sitter_status", "node_at", "read_node", "read_findings" }) do
    local allowed = registry.call("hook.confirm", n, {}, { bufnr = 0 })
    assert(allowed == true, n .. " should be auto-allowed")
  end
end)

-- ----------------------------------------------------------------- move_file

it("move_file: plain move (no LSP client) relocates the file, creating dirs", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local from = dir .. "/a.txt"
  local to = dir .. "/sub/b.txt"
  write_file(from, "hello\nworld\n")

  local out = drive(function(ctx)
    return registry.call("tool.move_file", { from = from, to = to }, ctx)
  end)

  assert(out:find("moved", 1, true), "unexpected result: " .. tostring(out))
  assert(vim.fn.filereadable(from) == 0, "source should be gone")
  assert(vim.fn.filereadable(to) == 1, "destination should exist")
  assert(table.concat(vim.fn.readfile(to), "\n") == "hello\nworld", "content not preserved")
end)

it("move_file: missing source errors with a clear message", function()
  local out = drive_err(function(ctx)
    return registry.call("tool.move_file",
      { from = "/no/such/file.txt", to = "/tmp/whatever.txt" }, ctx)
  end)
  assert(out:find("no such file", 1, true), "unexpected message: " .. tostring(out))
end)

it("move_file: existing destination refuses rather than overwriting", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local from, to = dir .. "/a.txt", dir .. "/b.txt"
  write_file(from, "a\n")
  write_file(to, "b\n")

  local out = drive_err(function(ctx)
    return registry.call("tool.move_file", { from = from, to = to }, ctx)
  end)

  assert(out:find("already exists", 1, true), "unexpected message: " .. tostring(out))
  assert(vim.fn.filereadable(from) == 1, "source should be untouched")
  assert(table.concat(vim.fn.readfile(to), "\n") == "b", "destination should be untouched")
end)

it("move_file requires both from and to", function()
  local out1 = drive_err(function(ctx) return registry.call("tool.move_file", { to = "x" }, ctx) end)
  assert(out1:find("from is required", 1, true), "missing from-required message: " .. tostring(out1))
  local out2 = drive_err(function(ctx) return registry.call("tool.move_file", { from = "x" }, ctx) end)
  assert(out2:find("to is required", 1, true), "missing to-required message: " .. tostring(out2))
end)

it("move_file is registered with the right schema and requires confirmation", function()
  local e = registry.get("tool.move_file")
  assert(e, "tool.move_file not registered")
  assert(e.fn == nil, "tool.move_file view must not expose fn")
  local req = e.input_schema and e.input_schema.required
  assert(req and vim.tbl_contains(req, "from") and vim.tbl_contains(req, "to"),
    "input_schema should require from and to")
  -- Unlike the read-only editor tools, move_file writes to disk: it must NOT
  -- be in hook.confirm's auto-allow set (headless vim.fn.confirm denies).
  local allowed = registry.call("hook.confirm", "move_file", { from = "a", to = "b" }, { bufnr = 0 })
  assert(allowed ~= true, "move_file should not be auto-allowed, got: " .. tostring(allowed))
end)

-- ---------------------------------------------------------------- move_files

it("move_files: plain batch (no LSP client) moves every file", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local a, b = dir .. "/a.txt", dir .. "/b.txt"
  write_file(a, "A\n")
  write_file(b, "B\n")

  local out = drive(function(ctx)
    return registry.call("tool.move_files", { moves = {
      { from = a, to = dir .. "/moved/a.txt" },
      { from = b, to = dir .. "/moved/b.txt" },
    } }, ctx)
  end)

  assert(out:find("moved 2 files", 1, true), "unexpected result: " .. tostring(out))
  assert(vim.fn.filereadable(a) == 0, "a should be gone from its source")
  assert(vim.fn.filereadable(b) == 0, "b should be gone from its source")
  assert(vim.fn.filereadable(dir .. "/moved/a.txt") == 1, "a should exist at destination")
  assert(vim.fn.filereadable(dir .. "/moved/b.txt") == 1, "b should exist at destination")
end)

it("move_files: one invalid entry refuses the WHOLE batch (no partial move)", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local c = dir .. "/c.txt"
  write_file(c, "C\n")

  local out = drive_err(function(ctx)
    return registry.call("tool.move_files", { moves = {
      { from = c, to = dir .. "/moved/c.txt" },
      { from = dir .. "/nope.txt", to = dir .. "/moved/nope.txt" },
    } }, ctx)
  end)

  assert(out:find("refusing the whole batch", 1, true), "unexpected result: " .. tostring(out))
  assert(out:find("no such file", 1, true), "should name the missing source: " .. tostring(out))
  assert(vim.fn.filereadable(c) == 1, "the VALID entry must not have moved either")
end)

it("move_files: two entries targeting the same destination are refused", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  write_file(dir .. "/d1.txt", "D1\n")
  write_file(dir .. "/d2.txt", "D2\n")

  local out = drive_err(function(ctx)
    return registry.call("tool.move_files", { moves = {
      { from = dir .. "/d1.txt", to = dir .. "/same.txt" },
      { from = dir .. "/d2.txt", to = dir .. "/same.txt" },
    } }, ctx)
  end)

  assert(out:find("two entries target", 1, true), "unexpected result: " .. tostring(out))
  assert(vim.fn.filereadable(dir .. "/d1.txt") == 1, "d1 should be untouched")
  assert(vim.fn.filereadable(dir .. "/d2.txt") == 1, "d2 should be untouched")
end)

it("move_files: from == to in one entry is refused", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local p = dir .. "/same.txt"
  write_file(p, "x\n")
  local out = drive_err(function(ctx)
    return registry.call("tool.move_files", { moves = { { from = p, to = p } } }, ctx)
  end)
  assert(out:find("same path", 1, true), "unexpected result: " .. tostring(out))
end)

it("move_files requires a non-empty moves array", function()
  local out1 = drive_err(function(ctx) return registry.call("tool.move_files", {}, ctx) end)
  assert(out1:find("non-empty array", 1, true), "missing message: " .. tostring(out1))
  local out2 = drive_err(function(ctx) return registry.call("tool.move_files", { moves = {} }, ctx) end)
  assert(out2:find("non-empty array", 1, true), "missing message: " .. tostring(out2))
end)

it("move_files is registered with the right schema and requires confirmation", function()
  local e = registry.get("tool.move_files")
  assert(e, "tool.move_files not registered")
  assert(e.fn == nil, "tool.move_files view must not expose fn")
  local req = e.input_schema and e.input_schema.required
  assert(req and vim.tbl_contains(req, "moves"), "input_schema should require moves")
  local allowed = registry.call("hook.confirm", "move_files", { moves = {} }, { bufnr = 0 })
  assert(allowed ~= true, "move_files should not be auto-allowed, got: " .. tostring(allowed))
end)

-- --------------------------------------------------------------- delete_file

it("delete_file: plain delete (no LSP client) removes the file", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local p = dir .. "/a.txt"
  write_file(p, "A\n")

  local out = drive(function(ctx)
    return registry.call("tool.delete_file", { path = p }, ctx)
  end)

  assert(out:find("deleted", 1, true), "unexpected result: " .. tostring(out))
  assert(out:find("not undo-tree reversible", 1, true), "should warn it's not undoable: " .. tostring(out))
  assert(vim.fn.filereadable(p) == 0, "file should be gone")
end)

it("delete_file: missing file errors with a clear message", function()
  local out = drive_err(function(ctx)
    return registry.call("tool.delete_file", { path = "/no/such/file.txt" }, ctx)
  end)
  assert(out:find("no such file", 1, true), "unexpected message: " .. tostring(out))
end)

it("delete_file: refuses when the buffer has unsaved changes", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local p = dir .. "/b.txt"
  write_file(p, "B\n")
  local buf = vim.fn.bufadd(p)
  vim.fn.bufload(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "MODIFIED" })

  local out = drive_err(function(ctx)
    return registry.call("tool.delete_file", { path = p }, ctx)
  end)

  assert(out:find("unsaved buffer changes", 1, true), "unexpected message: " .. tostring(out))
  assert(vim.fn.filereadable(p) == 1, "file should be untouched")
end)

it("delete_file requires path", function()
  local out = drive_err(function(ctx) return registry.call("tool.delete_file", {}, ctx) end)
  assert(out:find("path is required", 1, true), "missing path-required message: " .. tostring(out))
end)

it("delete_file is registered with the right schema and requires confirmation", function()
  local e = registry.get("tool.delete_file")
  assert(e, "tool.delete_file not registered")
  assert(e.fn == nil, "tool.delete_file view must not expose fn")
  local req = e.input_schema and e.input_schema.required
  assert(req and vim.tbl_contains(req, "path"), "input_schema should require path")
  local allowed = registry.call("hook.confirm", "delete_file", { path = "a" }, { bufnr = 0 })
  assert(allowed ~= true, "delete_file should not be auto-allowed, got: " .. tostring(allowed))
end)

-- -------------------------------------------------------------- delete_files

it("delete_files: plain batch (no LSP client) deletes every file", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local a, b = dir .. "/a.txt", dir .. "/b.txt"
  write_file(a, "A\n")
  write_file(b, "B\n")

  local out = drive(function(ctx)
    return registry.call("tool.delete_files", { paths = { a, b } }, ctx)
  end)

  assert(out:find("deleted 2 files", 1, true), "unexpected result: " .. tostring(out))
  assert(vim.fn.filereadable(a) == 0, "a should be gone")
  assert(vim.fn.filereadable(b) == 0, "b should be gone")
end)

it("delete_files: one invalid entry refuses the WHOLE batch (no partial delete)", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local c = dir .. "/c.txt"
  write_file(c, "C\n")

  local out = drive_err(function(ctx)
    return registry.call("tool.delete_files", { paths = { c, dir .. "/nope.txt" } }, ctx)
  end)

  assert(out:find("refusing the whole batch", 1, true), "unexpected result: " .. tostring(out))
  assert(vim.fn.filereadable(c) == 1, "the VALID entry must not have been deleted either")
end)

it("delete_files: a duplicate path in the batch is refused", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local p = dir .. "/d.txt"
  write_file(p, "D\n")
  local out = drive_err(function(ctx)
    return registry.call("tool.delete_files", { paths = { p, p } }, ctx)
  end)
  assert(out:find("listed twice", 1, true), "unexpected result: " .. tostring(out))
  assert(vim.fn.filereadable(p) == 1, "file should be untouched")
end)

it("delete_files: an unsaved buffer among many entries refuses the whole batch", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local a, b = dir .. "/a.txt", dir .. "/b.txt"
  write_file(a, "A\n")
  write_file(b, "B\n")
  local buf = vim.fn.bufadd(b)
  vim.fn.bufload(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "MODIFIED" })

  local out = drive_err(function(ctx)
    return registry.call("tool.delete_files", { paths = { a, b } }, ctx)
  end)

  assert(out:find("unsaved buffer changes", 1, true), "unexpected result: " .. tostring(out))
  assert(vim.fn.filereadable(a) == 1, "a must not be deleted either — whole batch refused")
  assert(vim.fn.filereadable(b) == 1, "b should be untouched")
end)

it("delete_files requires a non-empty paths array", function()
  local out1 = drive_err(function(ctx) return registry.call("tool.delete_files", {}, ctx) end)
  assert(out1:find("non-empty array", 1, true), "missing message: " .. tostring(out1))
  local out2 = drive_err(function(ctx) return registry.call("tool.delete_files", { paths = {} }, ctx) end)
  assert(out2:find("non-empty array", 1, true), "missing message: " .. tostring(out2))
end)

it("delete_files is registered with the right schema and requires confirmation", function()
  local e = registry.get("tool.delete_files")
  assert(e, "tool.delete_files not registered")
  assert(e.fn == nil, "tool.delete_files view must not expose fn")
  local req = e.input_schema and e.input_schema.required
  assert(req and vim.tbl_contains(req, "paths"), "input_schema should require paths")
  local allowed = registry.call("hook.confirm", "delete_files", { paths = {} }, { bufnr = 0 })
  assert(allowed ~= true, "delete_files should not be auto-allowed, got: " .. tostring(allowed))
end)

-- ----------------------------------------------------- hook.confirm auto-allow

it("core editor tools are auto-allowed by hook.confirm", function()
  for _, n in ipairs({ "diagnostics", "definition", "references", "symbols", "read_symbol" }) do
    local allowed = registry.call("hook.confirm", n, {}, { bufnr = 0 })
    assert(allowed == true, n .. " should be auto-allowed (no prompt), got: " .. tostring(allowed))
  end
end)
