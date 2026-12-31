-- tests/tool_path_spec.lua — file tools refuse names that start with a URI scheme, findings lists drop or skip
-- such entries, and directory grants resolve symlinks and `..` before they compare paths.
--   busted tests/tool_path_spec.lua
-- Every fixture lives under a temporary working directory. A sentinel file appears there when a `term://touch
-- <sentinel>` buffer is loaded, because loading that buffer runs the command.

local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local work = assert(vim.uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h"))) .. "/tool_path_" .. tostring(vim.uv.hrtime())
vim.fn.mkdir(work, "p")
vim.fn.chdir(work)
vim.env.XDG_CONFIG_HOME = work .. "/xdg"
vim.fn.mkdir(vim.env.XDG_CONFIG_HOME, "p")

local straps = require("straps").setup({})
straps.config.session_dir = work .. "/sessions"
straps.config.gzip = false
straps.config.permission_review = "modal"
local registry = require("straps.registry")
local state = require("straps.state")
local findings = require("straps.findings")

local unpack = unpack or table.unpack

local MISSING = "term://touch sentinel_missing"
local PRESENT = "term://touch sentinel_present"
local SENTINELS = { "sentinel_missing", "sentinel_present", "sentinel_direct", "sentinel_location" }

local function await(start)
  local result, done = nil, false
  start(function(...) result, done = { n = select("#", ...), ... }, true end)
  vim.wait(20000, function() return done end, 5)
  assert(done, "await: the callback never ran")
  return unpack(result, 1, result.n)
end

local session = state.new_session()
vim.api.nvim_win_set_buf(0, session)
local ctx = { bufnr = session, await = await }
local plain = { bufnr = 0, await = await }

local function write(path, lines)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  vim.fn.writefile(lines, path)
end

local function ensure_real()
  if not vim.uv.fs_stat(work .. "/real.txt") then vim.fn.writefile({ "needle" }, work .. "/real.txt") end
end

local function create_present()
  write(work .. "/term:/touch sentinel_present", { "needle" })
end

local function remove_present()
  vim.fn.delete(work .. "/term:", "rf")
end

local function scheme_buffers()
  local names = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(b)
    if name:match("^term://") or vim.bo[b].buftype == "terminal" then names[#names + 1] = name end
  end
  return names
end

local function wipe_scheme_buffers()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(b)
    if name:match("^term://") or vim.bo[b].buftype == "terminal" then pcall(vim.api.nvim_buf_delete, b, { force = true }) end
  end
end

local function sentinels()
  local found = {}
  for _, name in ipairs(SENTINELS) do
    if vim.uv.fs_stat(work .. "/" .. name) then found[#found + 1] = name end
  end
  return found
end

local function assert_no_command_ran()
  vim.wait(1500)
  assert.same({}, sentinels())
end

local function raised(name, input, context)
  local ok, err = pcall(registry.call, "tool." .. name, input, context or ctx)
  assert(not ok, name .. " returned: " .. tostring(err))
  return tostring(err)
end

local function buffer_named(name)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b) == name then return b end
  end
  return nil
end

local server = { handlers = {} }
local function fake_cmd()
  local closing, id = false, 0
  return {
    request = function(method, params, callback)
      id = id + 1
      local result
      if method == "initialize" then
        result = { capabilities = { positionEncoding = "utf-16", referencesProvider = true, renameProvider = true,
          definitionProvider = true, declarationProvider = true, typeDefinitionProvider = true, implementationProvider = true } }
      elseif server.handlers[method] then
        result = server.handlers[method](params)
      end
      vim.schedule(function() callback(nil, result) end)
      return true, id
    end,
    notify = function() return true end,
    is_closing = function() return closing end,
    terminate = function() closing = true end,
  }
end

local function attach(path)
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  local id = vim.lsp.start({ name = "tool-path-fake", cmd = fake_cmd, root_dir = work },
    { bufnr = buf, reuse_client = function(c, cfg) return c.name == cfg.name end })
  assert(vim.wait(2000, function()
    local c = vim.lsp.get_client_by_id(id)
    return c and c.initialized
  end, 10), "the fake language server did not initialize")
  return buf
end

describe("the fixture", function()
  it("runs the command when a term:// buffer is loaded", function()
    local buf = vim.fn.bufadd("term://touch sentinel_control")
    vim.fn.bufload(buf)
    assert(vim.wait(5000, function() return vim.uv.fs_stat(work .. "/sentinel_control") ~= nil end, 20),
      "loading a term:// buffer did not create the control sentinel, so the sentinel checks below prove nothing")
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("makes a term:// name readable when the relative file exists", function()
    assert.equal(0, vim.fn.filereadable(PRESENT))
    create_present()
    assert.equal(1, vim.fn.filereadable(PRESENT))
    assert.equal(PRESENT, vim.fn.fnamemodify(PRESENT, ":p"))
    remove_present()
  end)
end)

describe("every registered tool with a path argument", function()
  local function at(p) return { { path = p } } end
  local function position(p) return { { path = p, line = 1, col = 1 } } end
  local inputs = {
    capture = { buffer = function(p) return { { buffer = p } } end },
    pipe = { buffer = function(p) return { { buffer = p, to = "read_file", field = "path" } } end },
    tee = { buffer = function(p) return { { buffer = p }, { buffer = "real.txt", to = { p } } } end },
    peek = { buffer = function(p) return { { buffer = p } } end },
    code_action = { path = position },
    declaration = { path = position },
    definition = { path = position },
    delete_file = { path = at },
    delete_files = { paths = function(p) return { { paths = { p } } } end },
    diagnostic_at = { path = position },
    diagnostic_next = { path = position },
    diagnostics = { path = at },
    diff = {
      a = function(p) return { { a = { buffer = p }, b = { buffer = "real.txt" } } } end,
      b = function(p) return { { a = { buffer = "real.txt" }, b = { buffer = p } } } end,
    },
    edit_file = { path = function(p) return { { path = p, old_string = "needle", new_string = "thread" } } end },
    fix_diagnostic = { path = position },
    format = { path = at },
    grep = { path = function(p) return { { pattern = "needle", path = p }, { pattern = "needle", path = "term://" } } end },
    hover = { path = position },
    implementation = { path = position },
    lsp_status = { path = at },
    move_file = {
      to = function(p) return { { from = "real.txt", to = p } } end,
      from = function(p) return { { from = p, to = "moved.txt" } } end,
    },
    move_files = {
      moves = function(p)
        return { { moves = { { from = "real.txt", to = p } } }, { moves = { { from = p, to = "moved.txt" } } } }
      end,
    },
    node_at = { path = position },
    patch_file = { path = function(p) return { { path = p, hunks = { { start_line = 1, end_line = 0, new_text = "x" } } } } end },
    path_info = { paths = function(p) return { { paths = { p } } } end },
    read_file = { path = at },
    workflow = { path = function(p) return { { path = p, models = { "fixture" }, allow = {}, max_tokens = 1 } } end },
    read_findings = { locations = function(p) return { { locations = { p .. ":1" } } } end },
    read_node = { path = position },
    read_symbol = { path = function(p) return { { path = p, name = "needle" } } end },
    references = { path = position },
    rename_symbol = { path = function(p) return { { path = p, line = 1, col = 1, new_name = "thread" } } end },
    set_findings = { items = function(p) return { { items = { { path = p, line = 1, text = "needle" } } } } end },
    show_diff = { path = function(p) return { { path = p, content = "thread" } } end },
    show_user = { path = at },
    symbols = { path = at },
    tree = { path = at },
    tree_sitter_status = { path = at },
    type_definition = { path = position },
    undo_edit = { path = function(p) return { { path = p }, { path = p, history = true } } end },
    view_image = { path = at },
    workspace_symbols = { path = function(p) return { { query = "needle", path = p } } end },
    write_file = { path = function(p) return { { path = p, content = "thread\n" } } end },
  }
  local exempt = {
    ["pipe.to"] = "names the destination tool",
    ["pipe.from"] = "names a capture handle",
    ["tee.from"] = "names a capture handle",
    ["peek.from"] = "names a capture handle",
    ["send_message.to"] = "names a session",
    ["watch_agent.to"] = "names a session",
    ["unwatch_agent.to"] = "names a session",
  }

  local function swept(properties)
    local names = {}
    for _, name in ipairs({ "path", "to", "from", "buffer" }) do
      if type(properties[name]) == "table" and properties[name].type == "string" then names[#names + 1] = name end
    end
    for _, name in ipairs({ "paths", "moves", "items", "locations" }) do
      if type(properties[name]) == "table" and properties[name].type == "array" then names[#names + 1] = name end
    end
    for name, property in pairs(properties) do
      for _, branch in ipairs(type(property) == "table" and property.anyOf or {}) do
        if type(branch.properties) == "table" and branch.properties.buffer then names[#names + 1] = name end
      end
    end
    return names
  end

  local function sweep(path, prepare, directory_must_be_absent)
    local problems, calls = {}, 0
    for _, entry_name in ipairs(registry.names("tool")) do
      local name = entry_name:gsub("^tool%.", "")
      local schema = registry.get(entry_name).input_schema
      for _, property in ipairs(swept(type(schema) == "table" and schema.properties or {})) do
        local key = name .. "." .. property
        if not exempt[key] then
          local make = inputs[name] and inputs[name][property]
          assert(make, "tests/tool_path_spec.lua has no sweep input and no exemption for " .. key)
          for index, input in ipairs(make(path)) do
            ensure_real()
            vim.fn.delete(work .. "/moved.txt")
            prepare()
            calls = calls + 1
            pcall(registry.call, entry_name, input, ctx)
            local label = ("%s input %d"):format(key, index)
            for _, stray in ipairs(scheme_buffers()) do problems[#problems + 1] = label .. " left the buffer " .. stray end
            wipe_scheme_buffers()
            if directory_must_be_absent and vim.uv.fs_stat(work .. "/term:") then
              problems[#problems + 1] = label .. " created the directory term:"
              remove_present()
            end
            for _, found in ipairs(sentinels()) do
              problems[#problems + 1] = label .. " ran the command (" .. found .. ")"
              vim.fn.delete(work .. "/" .. found)
            end
          end
        end
      end
    end
    vim.wait(1500)
    for _, found in ipairs(sentinels()) do problems[#problems + 1] = "a command ran during the sweep (" .. found .. ")" end
    assert.same({}, problems)
    return calls
  end

  it("exempts only properties that exist", function()
    for key in pairs(exempt) do
      local name, property = key:match("^(.-)%.(.+)$")
      local entry = registry.get("tool." .. name)
      assert(entry and entry.input_schema.properties[property], key .. " is exempt but is not a registered property")
    end
  end)

  it("leaves a missing term:// name unloaded and creates no term: directory", function()
    remove_present()
    assert(sweep(MISSING, function() end, true) >= 40)
  end)

  it("leaves a term:// name unloaded when the relative file exists", function()
    assert(sweep(PRESENT, create_present, false) >= 40)
    remove_present()
  end)
end)

describe("the refusal names the tool", function()
  local function refusal(tool, path) return tool .. ": not a file path: " .. path end
  local cases = {
    { "read_file", function(p) return { path = p } end },
    { "show_user", function(p) return { path = p } end },
    { "show_diff", function(p) return { path = p, content = "thread" } end },
    { "write_file", function(p) return { path = p, content = "thread\n" } end },
    { "edit_file", function(p) return { path = p, old_string = "needle", new_string = "thread" } end },
    { "patch_file", function(p) return { path = p, hunks = { { start_line = 1, end_line = 0, new_text = "x" } } } end },
    { "move_file", function(p) return { from = "real.txt", to = p } end },
    { "move_files", function(p) return { moves = { { from = "real.txt", to = p } } } end },
    { "set_findings", function(p) return { items = { { path = p, line = 1, text = "needle" } } } end },
    { "symbols", function(p) return { path = p } end },
  }
  for _, case in ipairs(cases) do
    it(case[1], function()
      ensure_real()
      assert.equal(refusal(case[1], MISSING), raised(case[1], case[2](MISSING)))
      create_present()
      assert.equal(refusal(case[1], PRESENT), raised(case[1], case[2](PRESENT)))
      assert.same({}, scheme_buffers())
      remove_present()
      assert.is_nil(vim.uv.fs_stat(work .. "/term:"))
    end)
  end

  it("pipeline.read_buffer returns the refusal", function()
    create_present()
    local data, why = require("straps.pipeline").read_buffer(PRESENT, 1024)
    assert.is_nil(data)
    assert.equal("not a file path: " .. PRESENT, why)
    assert.same({}, scheme_buffers())
    remove_present()
  end)

  it("capture and pipe with a buffer argument", function()
    create_present()
    assert.equal("capture: buffer: not a file path: " .. PRESENT, raised("capture", { buffer = PRESENT }))
    local piped = raised("pipe", { buffer = PRESENT, to = "read_file", field = "path" })
    assert(piped:find("buffer: not a file path: " .. PRESENT, 1, true), piped)
    assert.same({}, scheme_buffers())
    remove_present()
  end)

  it("capture and pipe with a path inside a stage's args", function()
    create_present()
    local captured = raised("capture", { tool = "read_file", args = { path = PRESENT } })
    local kept = ("/error (%d bytes)"):format(#("read_file: not a file path: " .. PRESENT))
    assert(vim.startswith(captured, "capture: read_file failed; diagnostics kept as pipe:"), captured)
    assert(vim.endswith(captured, kept), captured)
    local piped = raised("pipe", { buffer = "real.txt", to = "show_diff", field = "content", args = { path = PRESENT } })
    assert(vim.startswith(piped, "pipe: show_diff failed;"), piped)
    assert(vim.endswith(piped, ("/error (%d bytes)"):format(#("show_diff: not a file path: " .. PRESENT))), piped)
    assert.same({}, scheme_buffers())
    remove_present()
  end)

  it("no command ran", function()
    assert_no_command_ran()
  end)
end)

describe("fn.load_file_buf", function()
  it("refuses a buffer named with a URI scheme", function()
    local buf = vim.fn.bufadd("term://touch sentinel_direct")
    local ok, err = pcall(registry.call, "fn.load_file_buf", buf)
    assert.is_false(ok)
    assert.equal("load_file_buf: not a file path: term://touch sentinel_direct", tostring(err))
    assert.is_false(vim.api.nvim_buf_is_loaded(buf))
    assert_no_command_ran()
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("returns false for a URI-named buffer that is already loaded", function()
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, "xx://loaded")
    assert.is_false(registry.call("fn.load_file_buf", buf))
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
end)

describe("show_diff", function()
  it("diffs a missing ordinary path against empty text and adds no buffer", function()
    local path = work .. "/not_there.txt"
    local out = registry.call("tool.show_diff", { path = path, content = "one\ntwo\n" }, ctx)
    assert.is_string(out)
    assert.is_nil(buffer_named(path))
    local left = buffer_named("straps://diff/not_there.txt (current)")
    assert(left, "no left diff buffer: " .. out)
    assert.same({ "" }, vim.api.nvim_buf_get_lines(left, 0, -1, false))
    assert.is_nil(vim.uv.fs_stat(path))
  end)

  it("still diffs an existing file against its content", function()
    local path = work .. "/there.txt"
    write(path, { "one" })
    registry.call("tool.show_diff", { path = path, content = "one\ntwo\n" }, ctx)
    local left = buffer_named("straps://diff/there.txt (current)")
    assert(left, "no left diff buffer")
    assert.same({ "one" }, vim.api.nvim_buf_get_lines(left, 0, -1, false))
  end)
end)

describe("findings lists", function()
  local function reset()
    wipe_scheme_buffers()
    vim.fn.setqflist({}, "f")
    create_present()
    ensure_real()
  end

  it("set_locations removes URI-named items and returns the count", function()
    reset()
    local named = vim.fn.bufadd("term://touch sentinel_present")
    local kind, removed = findings.set_locations(0, { title = "t", items = {
      { filename = PRESENT, lnum = 1, text = "by name" },
      { filename = work .. "/real.txt", lnum = 1, text = "real" },
      { bufnr = named, lnum = 1, text = "by buffer" },
    } }, false)
    assert.equal("quickfix", kind)
    assert.equal(2, removed)
    local list = vim.fn.getqflist()
    assert.equal(1, #list)
    assert.equal("real", list[1].text)
    assert(pcall(vim.cmd, "cc 1"))
    assert.equal(work .. "/real.txt", vim.api.nvim_buf_get_name(0))
    vim.api.nvim_win_set_buf(0, session)
    assert_no_command_ran()
  end)

  it("set_locations keeps an item whose URI-named buffer is already loaded", function()
    reset()
    local shown = vim.api.nvim_create_buf(true, true)
    vim.api.nvim_buf_set_name(shown, "xx://outline")
    vim.api.nvim_buf_set_lines(shown, 0, -1, false, { "one" })
    local _, removed = findings.set_locations(0, { title = "t", items = {
      { filename = "xx://outline", lnum = 1, text = "by name" },
      { bufnr = shown, lnum = 1, text = "by buffer" },
    } }, false)
    assert.equal(0, removed)
    local list = vim.fn.getqflist()
    assert.equal(2, #list)
    assert.equal(shown, list[1].bufnr)
    assert.equal(shown, list[2].bufnr)
    vim.api.nvim_buf_delete(shown, { force = true })
  end)

  it("set_findings refuses a URI-named item and leaves the list alone", function()
    reset()
    registry.call("tool.set_findings", { items = { { path = work .. "/real.txt", line = 1, text = "kept" } }, open = false }, ctx)
    assert.equal("set_findings: not a file path: " .. PRESENT,
      raised("set_findings", { items = { { path = work .. "/real.txt", line = 1, text = "new" }, { path = PRESENT, line = 1, text = "x" } } }))
    local items = findings.get_locations(session)
    assert.equal(1, #items)
    assert.equal("kept", items[1].text)
    assert.same({}, scheme_buffers())
    assert_no_command_ran()
  end)

  it("set_diagnostics adds no buffer for a URI-named item", function()
    reset()
    local result = findings.set_diagnostics(session, { { filename = PRESENT, lnum = 1, col = 1, text = "x" } })
    assert.is_nil(result.stopped)
    assert.same({}, scheme_buffers())
    assert_no_command_ran()
  end)

  it("grep over the term: directory lists nothing and loads nothing", function()
    reset()
    local out = registry.call("tool.grep", { pattern = "needle", path = "term://" }, ctx)
    assert(out:find("term://touch sentinel_present:1:needle", 1, true), out)
    assert.equal(0, #findings.get_locations(session))
    assert.same({}, scheme_buffers())
    local replaced = registry.call("tool.bulk_replace", { pattern = "needle", replacement = "thread" }, ctx)
    assert(replaced:find("findings list is empty", 1, true), replaced)
    assert.same({ "needle" }, vim.fn.readfile(work .. "/term:/touch sentinel_present"))
    assert_no_command_ran()
  end)

  it("run_quickfix output with a URI name sets only the file entries, and :cc 1 and :ll 1 run nothing", function()
    reset()
    local input = { command = "printf '%s\\n' 'term://touch sentinel_present:1:1: scheme' 'real.txt:1:1: file'",
      errorformat = "%f:%l:%c: %m", open = false }
    registry.call("tool.run_quickfix", input, plain)
    local list = vim.fn.getqflist()
    assert.equal(1, #list)
    assert.equal("file", list[1].text)
    assert.same({}, scheme_buffers())
    assert(pcall(vim.cmd, "cc 1"))
    vim.api.nvim_win_set_buf(0, session)

    wipe_scheme_buffers()
    registry.call("tool.run_quickfix", input, ctx)
    local win = findings.session_win(session)
    local located = vim.fn.getloclist(win)
    assert.equal(1, #located)
    assert.equal("file", located[1].text)
    assert(pcall(vim.cmd, "ll 1"))
    vim.api.nvim_win_set_buf(0, session)
    assert_no_command_ran()
  end)

  it("bulk_replace skips an unloaded URI-named buffer in the list", function()
    write(work .. "/bulk.txt", { "needle" })
    reset()
    vim.fn.setqflist({}, "r", { items = { { filename = PRESENT, lnum = 1, col = 1, text = "needle" },
      { filename = work .. "/bulk.txt", lnum = 1, col = 1, text = "needle" } } })
    local dry = registry.call("tool.bulk_replace", { pattern = "needle", replacement = "thread", dry_run = true }, plain)
    assert(dry:find("across 1 file (no changes made); skipped 1 buffer that is not a file", 1, true), dry)
    local out = registry.call("tool.bulk_replace", { pattern = "needle", replacement = "thread" }, plain)
    assert(out:find("1 file changed", 1, true), out)
    assert(out:find("; skipped 1 buffer that is not a file", 1, true), out)
    assert.same({ "thread" }, vim.fn.readfile(work .. "/bulk.txt"))
    assert.same({ "needle" }, vim.fn.readfile(work .. "/term:/touch sentinel_present"))
    assert.is_false(vim.api.nvim_buf_is_loaded(buffer_named(PRESENT)))
    assert_no_command_ran()
  end)

  for _, case in ipairs({
    { "a loaded, modified URI-named buffer", function(b) vim.api.nvim_buf_set_name(b, "xx://a") end },
    { "a loaded, modified buffer with a buftype", function(b)
      vim.api.nvim_buf_set_name(b, work .. "/acwrite.txt")
      vim.bo[b].buftype = "acwrite"
    end },
  }) do
    it("bulk_replace, locations_do and fanout skip " .. case[1], function()
      reset()
      local writes = 0
      local group = vim.api.nvim_create_augroup("tool_path_spec_write", { clear = true })
      vim.api.nvim_create_autocmd("BufWriteCmd", { group = group, pattern = { "xx://*", "*/acwrite.txt" },
        callback = function() writes = writes + 1 end })
      local buf = vim.api.nvim_create_buf(true, false)
      case[2](buf)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "needle" })
      assert.is_true(vim.bo[buf].modified)
      vim.fn.setqflist({}, "r", { items = { { bufnr = buf, lnum = 1, col = 1, text = "needle" } } })

      local out = registry.call("tool.bulk_replace", { pattern = "needle", replacement = "thread" }, plain)
      assert(out:find("0 files changed", 1, true), out)
      assert(out:find("; skipped 1 buffer that is not a file", 1, true), out)
      assert.equal(0, writes)
      assert.same({ "needle" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))

      local ok, err, kind, skipped = findings.locations_do(0, "s/needle/thread/e | update")
      assert.is_true(ok, tostring(err))
      assert.equal("quickfix", kind)
      assert.equal(1, skipped)
      assert.equal(0, writes)
      assert.same({ "needle" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))

      local report = registry.call("tool.fanout", { model = "none" },
        { bufnr = 0, await = await, cancelled = function() return false end, on_cancel = function() return function() end end,
          run_parallel = function() error("fanout started a worker") end })
      assert(report:find("skipped: not a file buffer", 1, true), report)
      assert(report:find("1 skipped", 1, true), report)

      vim.api.nvim_del_augroup_by_id(group)
      vim.api.nvim_buf_delete(buf, { force = true })
    end)
  end

  it("a language-server location with a non-file URI is dropped and the other locations are listed", function()
    reset()
    local source = work .. "/source.txt"
    write(source, { "needle here" })
    attach(source)
    server.handlers["textDocument/references"] = function()
      local range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 6 } }
      return { { uri = vim.uri_from_fname(source), range = range }, { uri = "term://touch sentinel_location", range = range } }
    end
    local out = registry.call("tool.references", { path = source, line = 1, col = 1, quickfix = true, open = false }, ctx)
    assert(out:find("source.txt:1:1", 1, true), out)
    local items = findings.get_locations(session)
    assert.equal(1, #items)
    assert.equal(source, vim.api.nvim_buf_get_name(items[1].bufnr))
    assert_no_command_ran()
    assert.same({}, scheme_buffers())
  end)

  for _, name in ipairs({ "references", "definition", "declaration", "type_definition", "implementation" }) do
    it(name .. " leaves out locations with an invalid URI, says so and lists the others", function()
      reset()
      local source = work .. "/source.txt"
      write(source, { "needle here", "needle again" })
      attach(source)
      local method = "textDocument/" .. name:gsub("_(%l)", string.upper)
      local function range(line) return { start = { line = line, character = 0 }, ["end"] = { line = line, character = 6 } } end
      local good = { { uri = vim.uri_from_fname(source), range = range(0) }, { uri = vim.uri_from_fname(source), range = range(1) } }
      local bad = { uri = "source.txt", range = range(0) }
      local input = { path = source, line = 1, col = 1, quickfix = true, open = false }
      local function answer(locations)
        server.handlers[method] = function() return locations end
        return registry.call("tool." .. name, input, ctx)
      end

      local out = answer({ good[1], bad, good[2] })
      assert(out:find("source.txt:1:1\n", 1, true) and out:find("source.txt:2:1\n", 1, true), out)
      assert(vim.endswith(out, "2 location(s)\n[left out 1 location with an invalid URI]"), out)
      assert.equal(2, #findings.get_locations(session))

      out = answer({ bad, { targetUri = "", targetRange = range(0) } })
      assert(vim.startswith(out, "no " .. name:gsub("_", " ")), out)
      assert(vim.endswith(out, " found\n[left out 2 locations with an invalid URI]"), out)
      assert.equal(0, #findings.get_locations(session))

      out = answer(good)
      assert(not out:find("left out", 1, true), out)
      server.handlers[method] = nil
    end)
  end
end)

describe("a WorkspaceEdit", function()
  it("is refused when its target is a dangling symlink that points outside the working directory", function()
    local outside = vim.fn.fnamemodify(work, ":h") .. "/tool_path_outside_" .. tostring(vim.uv.hrtime())
    vim.fn.mkdir(outside, "p")
    assert(vim.uv.fs_symlink(outside .. "/escaped.txt", work .. "/edit_link.txt"))
    local source = work .. "/rename_source.txt"
    write(source, { "needle here" })
    attach(source)
    server.handlers["textDocument/rename"] = function()
      local range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 0 } }
      return { changes = { [vim.uri_from_fname(work .. "/edit_link.txt")] = { { range = range, newText = "escaped" } } } }
    end
    local err = raised("rename_symbol", { path = source, line = 1, col = 1, new_name = "thread" })
    assert(err:find("WorkspaceEdit touches outside cwd", 1, true), err)
    assert.is_nil(vim.uv.fs_stat(outside .. "/escaped.txt"))
    vim.fn.delete(outside, "rf")
  end)
end)

describe("a directory grant", function()
  local granted = work .. "/granted"
  local other = work .. "/other"
  vim.fn.mkdir(granted, "p")
  vim.fn.mkdir(other, "p")
  assert(vim.uv.fs_symlink(other .. "/target.txt", granted .. "/dangling"))
  assert(vim.uv.fs_symlink(other, granted .. "/link"))

  local function gate(path)
    local b = state.new_session()
    registry.grant(b, "editdir:" .. granted)
    local prompts = 0
    local real = vim.fn.confirm
    vim.fn.confirm = function() prompts = prompts + 1; return 2 end
    local ok, allowed = pcall(registry.call, "hook.confirm", "write_file", { path = path, content = "x" }, { bufnr = b })
    vim.fn.confirm = real
    vim.api.nvim_buf_delete(b, { force = true })
    assert(ok, tostring(allowed))
    return allowed, prompts
  end

  for _, case in ipairs({
    { "allows a file in the directory", granted .. "/a.txt", 0 },
    { "allows a file under a missing subdirectory", granted .. "/nope/a.txt", 0 },
    { "prompts for a path that leaves through a missing subdirectory and ..", granted .. "/nope/../../../x", 1 },
    { "prompts for a dangling symlink that points outside", granted .. "/dangling", 1 },
    { "prompts for a symlink that follows a missing subdirectory and ..", granted .. "/nope/../link/x", 1 },
    { "prompts for a path through a symlinked directory and ..", granted .. "/link/../x", 1 },
    { "prompts for a URI-scheme name", "term://touch sentinel_present", 1 },
  }) do
    it(case[1], function()
      local allowed, prompts = gate(case[2])
      assert.equal(case[3], prompts)
      assert.equal(case[3] == 0, allowed == true)
    end)
  end
end)

describe("state.path_key", function()
  local base = work .. "/keys"
  local far = work .. "/far"
  vim.fn.mkdir(base, "p")
  vim.fn.mkdir(far, "p")
  write(base .. "/file.txt", { "x" })
  assert(vim.uv.fs_symlink(far, base .. "/dir_link"))
  assert(vim.uv.fs_symlink(far .. "/absolute_target", base .. "/absolute"))
  assert(vim.uv.fs_symlink("../far/relative_target", base .. "/relative"))
  assert(vim.uv.fs_symlink("nope/../../far/dotted_target", base .. "/dotted"))
  assert(vim.uv.fs_symlink("second", base .. "/first"))
  assert(vim.uv.fs_symlink(far .. "/chain_target", base .. "/second"))
  assert(vim.uv.fs_symlink("loop_b", base .. "/loop_a"))
  assert(vim.uv.fs_symlink("loop_a", base .. "/loop_b"))

  for _, case in ipairs({
    { "an existing file", base .. "/file.txt", assert(vim.uv.fs_realpath(base .. "/file.txt")) },
    { "an existing file through a symlinked directory and ..", base .. "/dir_link/../keys/file.txt", base .. "/file.txt" },
    { "a missing leaf", base .. "/missing.txt", base .. "/missing.txt" },
    { "a missing parent", base .. "/nope/missing.txt", base .. "/nope/missing.txt" },
    { "a missing parent with ..", base .. "/nope/../../x", work .. "/x" },
    { "a symlink after a missing parent and ..", base .. "/nope/../dir_link/new.txt", far .. "/new.txt" },
    { "two missing parents and one ..", base .. "/nope/gone/../new.txt", base .. "/nope/new.txt" },
    { "a missing leaf under a symlinked parent", base .. "/dir_link/new.txt", far .. "/new.txt" },
    { "a missing parent under a symlinked parent", base .. "/dir_link/nope/new.txt", far .. "/nope/new.txt" },
    { "a dangling symlink with an absolute target", base .. "/absolute", far .. "/absolute_target" },
    { "a dangling symlink with a relative target", base .. "/relative", far .. "/relative_target" },
    { "a dangling symlink whose target contains ..", base .. "/dotted", far .. "/dotted_target" },
    { "a chain of two links", base .. "/first", far .. "/chain_target" },
    { "a symlink loop", base .. "/loop_a/x", base .. "/loop_a/x" },
    { "a URI-scheme name", "oil://" .. base .. "/file.txt", "oil://" .. base .. "/file.txt" },
  }) do
    it("resolves " .. case[1], function()
      assert.equal(case[3], state.path_key(case[2]))
    end)
  end

  it("returns a URI-scheme name unchanged when the relative file exists", function()
    create_present()
    assert.equal(PRESENT, state.path_key(PRESENT))
    remove_present()
  end)

  it("matches find_buf through a dangling symlink", function()
    local buf = vim.fn.bufadd(far .. "/absolute_target")
    assert.equal(buf, state.find_buf(base .. "/absolute"))
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
end)

describe("state.file_path", function()
  it("returns the absolute form of an ordinary path", function()
    assert.equal(work .. "/real.txt", state.file_path("real.txt", "tool"))
  end)

  it("raises without a tool prefix when no tool is given", function()
    local ok, err = pcall(state.file_path, MISSING)
    assert.is_false(ok)
    assert.equal("not a file path: " .. MISSING, err)
  end)
end)

describe("the checkout", function()
  it("holds no fixture", function()
    assert.is_nil(vim.uv.fs_stat(root .. "/term:"))
    for _, name in ipairs(SENTINELS) do assert.is_nil(vim.uv.fs_stat(root .. "/" .. name)) end
  end)
end)

describe("a path that starts with ~", function()
  it("loads the file the permission check resolved, not a relative ~ directory", function()
    local home, fake = vim.env.HOME, work .. "/fake_home"
    vim.fn.mkdir(fake, "p")
    vim.fn.mkdir(work .. "/~", "p")
    write(fake .. "/tilde.txt", { "from home" })
    write(work .. "/~/tilde.txt", { "from the working directory" })
    vim.env.HOME = fake
    pcall(registry.call, "tool.symbols", { path = "~/tilde.txt" }, ctx)
    vim.env.HOME = home
    assert.equal(-1, vim.fn.bufnr("^" .. work .. "/~/tilde.txt$"))
    assert.is_true(vim.fn.bufnr("^" .. fake .. "/tilde.txt$") > 0)
  end)

  it("delete_file refuses a URI-scheme name before it reads the file system", function()
    assert.equal("delete_file: not a file path: " .. PRESENT, raised("delete_file", { path = PRESENT }))
    assert.equal("delete_files: not a file path: " .. PRESENT, raised("delete_files", { paths = { PRESENT } }))
  end)
end)
