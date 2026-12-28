local fx = require("bench.fixtures")

local list = {}
local by_name = {}

local exempt = {}

local function case(spec)
  spec.class = spec.class or "constant"
  list[#list + 1] = spec
  by_name[spec.name] = spec
end

local function contains(needle)
  return function(text)
    if text:find(needle, 1, true) then return true end
    return false, ("result does not contain %q: %s"):format(needle, text:sub(1, 300))
  end
end

local function file_has(path, needle)
  return function(_, env)
    local f = io.open(env.dir .. "/" .. path)
    if not f then return false, path .. " does not exist" end
    local text = f:read("*a")
    f:close()
    if text:find(needle, 1, true) then return true end
    return false, ("%s does not contain %q"):format(path, needle)
  end
end

local function all(...)
  local checks = { ... }
  return function(text, env)
    for _, c in ipairs(checks) do
      local ok, why = c(text, env)
      if not ok then return false, why end
    end
    return true
  end
end

local function count_blocking_calls(env)
  env.waits, env.wait_where = 0, nil
  local function count()
    env.waits = env.waits + 1
    env.wait_where = env.wait_where or debug.traceback("", 3)
  end
  local system, fn_system, fn_systemlist, popen = vim.system, vim.fn.system, vim.fn.systemlist, io.popen
  vim.system = function(cmd, opts, on_exit)
    local proc = system(cmd, opts, on_exit)
    if on_exit then return proc end
    return setmetatable({ wait = function(self, ...) count() return proc:wait(...) end }, { __index = proc })
  end
  vim.fn.system = function(...) count() return fn_system(...) end
  vim.fn.systemlist = function(...) count() return fn_systemlist(...) end
  io.popen = function(...) count() return popen(...) end
end

local function no_blocking_calls(what)
  return function(env)
    if env.waits == 0 then return true end
    return false, ("%s waited on %d external commands on the main thread%s"):format(what, env.waits, env.wait_where or "")
  end
end

local function lsp_attach(env, path)
  local buf = vim.fn.bufadd(env.dir .. "/" .. path)
  vim.fn.bufload(buf)
  vim.bo[buf].filetype = "lua"
  local id = assert(vim.lsp.start({
    name = "bench",
    cmd = { vim.v.progpath, "--clean", "-l", env.root .. "/tests/bench/stubs/lsp.lua" },
    cmd_env = { BENCH_LSP_N = tostring(env.n) },
    root_dir = env.dir,
  }, { bufnr = buf }), "vim.lsp.start returned nil")
  assert(vim.wait(10000, function()
    local client = vim.lsp.get_client_by_id(id)
    return client and client.initialized and #vim.diagnostic.get(buf) >= env.n
  end, 10), "the stub language server did not initialize and publish diagnostics")
end

local function attach_module(env) lsp_attach(env, "mod.lua") end

local function stub_route()
  require("straps.delegation").resolve_route = function()
    return { provider = "anthropic", base = "https://route-stub.invalid", endpoint = "https://route-stub.invalid/v1/messages",
      auth = "none", definitions = {}, transport = { curl = { "/stub/curl", 0, 0, 0, 0, 0 } } }
  end
end

local lua_module = function(dir, n) fx.lua_module(dir .. "/mod.lua", n) end
local position = function() return { path = "mod.lua", line = 3, col = 12 } end

case({
  name = "noop", tool = "bench_noop", unit = "none", m = 200,
  check = contains("noop"),
})

case({
  name = "glob", tool = "glob", unit = "files in the tree", n = 2000,
  fixture = function(dir, n) fx.tree(dir, n) end,
  input = function() return { pattern = "**/f0000[1-3].lua" } end,
  check = contains("f00001.lua"),
})

case({
  name = "grep", tool = "grep", unit = "files in the tree", n = 400, m = 200,
  fixture = function(dir, n) fx.tree(dir, n, { needle_every = 100000 }) end,
  setup = count_blocking_calls,
  input = function() return { pattern = "needle" } end,
  check = contains("f00001.lua"),
  direct = no_blocking_calls("grep"),
})

case({
  name = "grep_matches", tool = "grep", unit = "matching files", class = "linear", n = 200,
  fixture = function(dir, n) fx.tree(dir, n, { needle_every = 1 }) end,
  input = function() return { pattern = "needle" } end,
  check = function(text, env) return contains(("f%05d.lua"):format(env.n))(text) end,
})

case({
  name = "tree", tool = "tree", unit = "files in the tree", n = 400,
  fixture = function(dir, n) fx.tree(dir, n) end,
  input = function() return { path = "." } end,
  check = contains("d000"),
})

case({
  name = "path_info", tool = "path_info", unit = "paths asked about", class = "linear", n = 200,
  fixture = function(dir, n) fx.tree(dir, n) end,
  input = function(env)
    local paths = {}
    for i = 1, env.n do paths[i] = fx.tree_path(i) end
    return { paths = paths }
  end,
  check = function(text, env) return contains(("f%05d.lua"):format(env.n))(text) end,
})

case({
  name = "read_file", tool = "read_file", unit = "lines in the file", n = 25000, m = 200,
  fixture = function(dir, n) fx.write(dir .. "/big.txt", fx.lines(n)) end,
  setup = function(env)
    local get_lines, get_text, readfile, open = vim.api.nvim_buf_get_lines, vim.api.nvim_buf_get_text, vim.fn.readfile, io.open
    env.widest = 0
    local function from_straps(level)
      local caller = debug.getinfo(level, "S").source
      return caller:sub(1, 7) == "straps:" or caller:find("/lua/straps/", 1, true)
    end
    local function whole_file(path)
      if type(path) == "string" and path:match("big%.txt$") and from_straps(4) then
        env.widest, env.where = math.huge, debug.traceback("", 3)
      end
    end
    vim.fn.readfile = function(path, ...) whole_file(path) return readfile(path, ...) end
    io.open = function(path, ...) whole_file(path) return open(path, ...) end
    vim.api.nvim_buf_get_text = function(buf, sr, sc, er, ec, o)
      if from_straps(3) and vim.api.nvim_buf_get_name(buf):match("/big%.txt$") and er - sr + 1 > env.widest then
        env.widest, env.where = er - sr + 1, debug.traceback("", 2)
      end
      return get_text(buf, sr, sc, er, ec, o)
    end
    vim.api.nvim_buf_get_lines = function(buf, first, last, strict)
      if from_straps(3) and vim.api.nvim_buf_get_name(buf):match("/big%.txt$") then
        local count = vim.api.nvim_buf_line_count(buf)
        local stop = last < 0 and count + last + 1 or last
        if stop - first > env.widest then env.widest, env.where = stop - first, debug.traceback("", 2) end
      end
      return get_lines(buf, first, last, strict)
    end
  end,
  input = function() return { path = "big.txt", offset = 1, limit = 50 } end,
  check = contains("1\tline 1 of the fixture"),
  direct = function(env)
    if env.widest <= 50 then return true end
    local what = env.widest == math.huge and "the whole file" or (env.widest .. " lines")
    return false, ("whole-buffer read regression: read_file read %s of big.txt for a 50-line request%s"):format(what, env.where)
  end,
})

case({
  name = "edit_file", tool = "edit_file", unit = "lines in the file", class = "linear", n = 5000, m = 200,
  fixture = function(dir, n) fx.write(dir .. "/big.txt", fx.lines(n)) end,
  input = function() return { path = "big.txt", old_string = "line 1 of the fixture", new_string = "line one of the fixture" } end,
  check = file_has("big.txt", "line one of the fixture"),
})

case({
  name = "write_file", tool = "write_file", unit = "lines written", class = "linear", n = 500,
  input = function(env) return { path = "out.txt", content = fx.lines(env.n) } end,
  check = function(text, env) return file_has("out.txt", ("line %d of the fixture"):format(env.n))(text, env) end,
})

case({
  name = "patch_file", tool = "patch_file", unit = "lines in the file", class = "linear", n = 5000,
  fixture = function(dir, n) fx.write(dir .. "/big.txt", fx.lines(math.max(n, 3))) end,
  input = function()
    return { path = "big.txt", hunks = { { start_line = 2, end_line = 2, new_text = "line two of the fixture file" } } }
  end,
  check = file_has("big.txt", "line two of the fixture"),
})

case({
  name = "bulk_replace", tool = "bulk_replace", unit = "files edited", class = "linear", n = 50,
  fixture = function(dir, n) fx.tree(dir, n, { needle_every = 1 }) end,
  setup = function(env)
    require("straps.findings").set_locations(env.buf, { title = "bench", items = (function()
      local items = {}
      for i = 1, env.n do items[i] = { filename = env.dir .. "/" .. fx.tree_path(i), lnum = 4, col = 1, text = "needle" } end
      return items
    end)() })
  end,
  input = function() return { pattern = "needle", replacement = "pin" } end,
  check = function(text, env) return file_has(fx.tree_path(env.n), "-- pin")(text, env) end,
})

case({
  name = "delete_file", tool = "delete_file", unit = "none",
  fixture = function(dir) fx.write(dir .. "/gone.txt", "x\n") end,
  input = function() return { path = "gone.txt" } end,
  check = function(_, env)
    if vim.uv.fs_stat(env.dir .. "/gone.txt") then return false, "gone.txt still exists" end
    return true
  end,
})

case({
  name = "delete_files", tool = "delete_files", unit = "files deleted", class = "linear", n = 25,
  fixture = function(dir, n) for i = 1, n do fx.write(("%s/g%04d.txt"):format(dir, i), "x\n") end end,
  input = function(env)
    local paths = {}
    for i = 1, env.n do paths[i] = ("g%04d.txt"):format(i) end
    return { paths = paths }
  end,
  check = function(_, env)
    local last = ("g%04d.txt"):format(env.n)
    if vim.uv.fs_stat(env.dir .. "/" .. last) then return false, last .. " still exists" end
    return true
  end,
})

case({
  name = "move_file", tool = "move_file", unit = "none",
  fixture = function(dir) fx.write(dir .. "/a.txt", "x\n") end,
  input = function() return { from = "a.txt", to = "b.txt" } end,
  check = file_has("b.txt", "x"),
})

case({
  name = "move_files", tool = "move_files", unit = "files moved", class = "linear", n = 25,
  fixture = function(dir, n) for i = 1, n do fx.write(("%s/m%04d.txt"):format(dir, i), "x\n") end end,
  input = function(env)
    local moves = {}
    for i = 1, env.n do moves[i] = { from = ("m%04d.txt"):format(i), to = ("moved/m%04d.txt"):format(i) } end
    return { moves = moves }
  end,
  check = function(text, env) return file_has(("moved/m%04d.txt"):format(env.n), "x")(text, env) end,
})

case({
  name = "undo_edit", tool = "undo_edit", unit = "lines in the file", class = "linear", n = 5000,
  fixture = function(dir, n) fx.write(dir .. "/big.txt", fx.lines(n)) end,
  setup = function(env)
    env.call(env.buf, "edit_file", { path = "big.txt", old_string = "line 1 of the fixture", new_string = "line one of the fixture" })
  end,
  input = function() return { path = "big.txt", steps = 1 } end,
  check = file_has("big.txt", "line 1 of the fixture"),
})

case({
  name = "set_findings", tool = "set_findings", unit = "findings in distinct files", class = "linear", n = 200, m = 200,
  fixture = function(dir, n) fx.tree(dir, n, { needle_every = 1 }) end,
  check = contains("loaded"),
  input = function(env)
    local items = {}
    for i = 1, env.n do items[i] = { path = fx.tree_path(i), line = 4, text = "needle" } end
    return { items = items, title = "bench" }
  end,
})

case({
  name = "read_findings", tool = "read_findings", unit = "findings read", class = "linear", n = 25, m = 200,
  fixture = function(dir, n) fx.tree(dir, n, { needle_every = 1 }) end,
  setup = function(env)
    local items = {}
    for i = 1, env.n do items[i] = { path = fx.tree_path(i), line = 4, text = "needle" } end
    env.call(env.buf, "set_findings", { items = items, title = "bench" })
  end,
  check = function(text, env) return contains(fx.tree_path(env.n))(text) end,
})

case({
  name = "show_buffer", tool = "show_buffer", unit = "lines shown", class = "linear", n = 500,
  input = function(env) return { content = fx.lines(env.n), title = "bench" } end,
  check = contains("show_buffer: opened"),
})

case({
  name = "show_diff", tool = "show_diff", unit = "lines on each side", class = "linear", n = 500,
  input = function(env)
    local left = fx.lines(env.n)
    return { left = left, right = left:gsub("line 1 of", "line one of", 1), left_label = "a", right_label = "b" }
  end,
  check = contains("(1 hunk)"),
})

case({
  name = "show_user", tool = "show_user", unit = "none",
  fixture = function(dir) fx.write(dir .. "/a.txt", fx.lines(50)) end,
  input = function() return { path = "a.txt", line = 10 } end,
  check = contains("showing a.txt:10"),
})

case({
  name = "bash", tool = "bash", unit = "output lines", class = "linear", n = 1000, m = 200,
  input = function(env) return { command = "seq " .. env.n } end,
  check = function(text, env) return contains(tostring(env.n))(text) end,
})

case({
  name = "capture", tool = "capture", unit = "output lines", class = "linear", n = 1000,
  input = function(env) return { command = "seq " .. env.n } end,
  check = function(text, env)
    local bytes = 0
    for i = 1, env.n do bytes = bytes + #tostring(i) + 1 end
    local ok, decoded = pcall(vim.json.decode, text)
    if ok and decoded.stdout_bytes == bytes then return true end
    return false, ("capture kept %s stdout bytes, expected %d: %s"):format(ok and tostring(decoded.stdout_bytes) or "?", bytes, text)
  end,
})

case({
  name = "pipe", tool = "pipe", unit = "none",
  fixture = function(dir) fx.write(dir .. "/a.txt", "x\n") end,
  input = function() return { command = [[printf '{"paths":["a.txt"]}']], to = "path_info" } end,
  check = contains("delivered"),
})

case({
  name = "tee", tool = "tee", unit = "output lines", class = "linear", n = 1000,
  input = function(env) return { command = "seq " .. env.n, to = { "out.txt" } } end,
  check = function(text, env)
    local ok, header = pcall(vim.json.decode, (text:match("^[^\n]*")))
    if ok and header.outputs and header.outputs[1].delivered and #vim.fn.readfile(env.dir .. "/out.txt") == env.n then return true end
    return false, "tee did not write every line: " .. text:sub(1, 300)
  end,
})

local function peeked(lines)
  return function(text, env)
    local ok, header = pcall(vim.json.decode, (text:match("^[^\n]*")))
    local shown = 0
    for number in text:gmatch("\n(%d+)\t[^\n]*") do
      number = tonumber(number)
      if number <= shown then return false, ("peek showed line %d after line %d"):format(number, shown) end
      shown = number
    end
    if ok and header.stdout_lines == lines(env.n) and shown == lines(env.n) then return true end
    return false, "peek did not reach the last line: " .. text:sub(1, 300)
  end
end

case({
  name = "peek", tool = "peek", unit = "output lines", class = "linear", n = 10000,
  input = function(env) return { command = "seq " .. env.n .. " | sed 's/$/x/'", match = "x" } end,
  check = peeked(function(n) return n end),
})

case({
  name = "peek_newlines", tool = "peek", unit = "thousand empty lines", class = "linear", n = 250,
  input = function(env) return { command = ("head -c %d /dev/zero | tr '\\0' '\\n'"):format(env.n * 1000), lines = "1-99999999" } end,
  check = peeked(function(n) return n * 1000 end),
})

case({
  name = "handles", tool = "handles",
  input = function() return {} end,
  check = contains("count_limit"),
})

case({
  name = "diff", tool = "diff", unit = "changed lines per file", class = "linear", n = 5000,
  fixture = function(dir, n)
    local old, new = {}, {}
    for i = 1, n do old[i], new[i] = "old " .. i, "new " .. i end
    fx.write(dir .. "/a.txt", table.concat(old, "\n") .. "\n")
    fx.write(dir .. "/b.txt", table.concat(new, "\n") .. "\n")
  end,
  input = function() return { a = { buffer = "a.txt" }, b = { buffer = "b.txt" } } end,
  check = function(text, env)
    local ok, header = pcall(vim.json.decode, (text:match("^[^\n]*")))
    if ok and header.added == env.n and header.removed == env.n then return true end
    return false, "diff did not count every line: " .. text:sub(1, 300)
  end,
})

case({
  name = "run_quickfix", tool = "run_quickfix", unit = "quickfix entries", class = "linear", n = 250,
  fixture = function(dir, n) fx.tree(dir, n) end,
  input = function(env)
    return { command = ("i=1; while [ $i -le %d ]; do printf 'd%%03d/f%%05d.lua:4:1: bench\\n' $(( (i-1)/%d )) $i; i=$((i+1)); done")
      :format(env.n, fx.PER_DIR),
      errorformat = "%f:%l:%c: %m", open = false }
  end,
  check = function(text, env) return contains(env.n == 1 and "loclist: 1 entry" or ("loclist: %d entries"):format(env.n))(text) end,
})

case({
  name = "run_in_terminal", tool = "run_in_terminal", unit = "output lines", class = "linear", n = 1000,
  input = function(env) return { command = "seq " .. env.n, show = false } end,
  check = contains("exit code: 0"),
})

case({
  name = "show_terminal", tool = "show_terminal", unit = "none",
  setup = function(env) env.call(env.buf, "run_in_terminal", { command = "seq 10", show = false }) end,
  check = contains("show_terminal: opened"),
})

case({
  name = "fetch_url", tool = "fetch_url", unit = "response lines", class = "linear", n = 1000,
  input = function(env) return { url = "http://203.0.113.7/lines/" .. env.n } end,
  check = contains("line 1 of the bench response"),
})

case({ name = "eval_lua", tool = "eval_lua", unit = "none", input = function() return { code = "return 1 + 1" } end, check = contains("2") })
case({ name = "registry_get", tool = "registry_get", unit = "none", input = function() return { name = "tool.grep" } end, check = contains("grep") })
case({ name = "registry_list", tool = "registry_list", unit = "none", input = function() return { kind = "tool" } end, check = contains("grep") })
case({
  name = "registry_define", tool = "registry_define", unit = "none",
  input = function() return { name = "tool.bench_defined", kind = "tool", source = "return function() return 'ok' end", scope = "session" } end,
  check = contains("defined tool.bench_defined"),
})
case({ name = "help_search", tool = "help_search", unit = "none", input = function() return { query = "straps" } end,
  check = contains("matching tags") })
case({ name = "skill", tool = "skill", unit = "none", check = contains("skill.choosing_edit_tools") })
case({ name = "models", tool = "models", unit = "none", check = contains("models available") })
case({ name = "context", tool = "context", unit = "none", check = contains("focused window") })
case({ name = "agents", tool = "agents", unit = "none", check = contains("this session:") })

case({
  name = "context_retrieve", tool = "context_retrieve", unit = "archived sources", n = 50,
  config = { context_management = { enabled = true } },
  setup = function(env)
    local management = require("straps.context_management")
    management.retrieval_limit = function() return 17152, "no room" end
    local sources = {}
    for i = 1, env.n do sources[i] = { kind = "assistant", text = ("archived text %d "):format(i):rep(20) } end
    env.archive = assert(require("straps.context_archive").create(env.buf, { sources = sources }))
  end,
  input = function(env) return { id = env.archive } end,
  check = contains("ARCHIVED EVIDENCE"),
})

case({
  name = "transcript_excise", tool = "transcript_excise", unit = "none", m = 100, transcript_class = "linear",
  check = contains("blocks; the turn in flight"),
})

case({
  name = "transcript_excise_cut", tool = "transcript_excise", unit = "none", m = 100, transcript_class = "linear",
  setup = function(env)
    env.call(env.buf, "bash", { command = "seq 2000" })
    local listing = env.call(env.buf, "transcript_excise")
    env.last = tonumber(listing:match("the turn in flight starts at block (%d+)")) - 1
  end,
  input = function(env) return { range = { from = 2, to = env.last }, note = "bench excision" } end,
  check = contains("bench excision"),
})

case({
  name = "ask_user", tool = "ask_user", unit = "none",
  setup = function()
    local timer = vim.uv.new_timer()
    timer:start(20, 20, vim.schedule_wrap(function()
      local map = vim.fn.maparg("1", "n", false, true)
      if map and map.buffer == 1 then
        timer:stop()
        timer:close()
        vim.api.nvim_input("1")
      end
    end))
  end,
  input = function() return { question = "Pick one", options = { "first", "second" } } end,
  check = contains("first"),
})

case({
  name = "spawn", tool = "spawn", unit = "none",
  setup = stub_route,
  input = function() return { task = "reply done", show = false } end,
  check = contains("subagent started"),
})

local function spawn_child(env)
  local text = env.call(env.buf, "spawn", { task = "reply done", show = false })
  env.child = tonumber(text:match("buffer[^%d]*(%d+)"))
end

case({
  name = "spawn_wait", tool = "spawn_wait", unit = "none",
  setup = function(env)
    stub_route()
    _G.bench_script.child_delay = 2000
    spawn_child(env)
  end,
  input = function(env) return { buffers = { env.child } } end,
  check = contains("done"),
})

local function with_child(env)
  stub_route()
  spawn_child(env)
  env.call(env.buf, "spawn_wait", { buffers = { env.child } })
end

case({
  name = "send_message", tool = "send_message", unit = "none",
  setup = with_child,
  input = function(env) return { to = tostring(env.child), text = "hello" } end,
  check = contains("appended to"),
})

case({
  name = "watch_agent", tool = "watch_agent", unit = "none",
  setup = with_child,
  input = function(env) return { to = tostring(env.child) } end,
  check = contains("watching"),
})

case({
  name = "unwatch_agent", tool = "unwatch_agent", unit = "none",
  setup = function(env)
    with_child(env)
    env.call(env.buf, "watch_agent", { to = tostring(env.child) })
  end,
  input = function(env) return { to = tostring(env.child) } end,
  check = contains("stopped watching"),
})

case({
  name = "fanout", tool = "fanout", unit = "findings entries", class = "linear", n = 2,
  fixture = function(dir, n) fx.tree(dir, n, { needle_every = 1 }) end,
  setup = function(env)
    stub_route()
    local items = {}
    for i = 1, env.n do items[i] = { path = fx.tree_path(i), line = 4, text = "reply done" } end
    env.call(env.buf, "set_findings", { items = items, title = "bench" })
  end,
  input = function() return { model = "claude-haiku-5-5", instruction = "reply done" } end,
  check = function(text, env)
    if text:find((": %d finished"):format(env.n), 1, true) then return true end
    return false, ("fanout did not finish %d workers: %s"):format(env.n, text:sub(1, 300))
  end,
})

case({
  name = "node_at", tool = "node_at", unit = "functions in the file", class = "linear", n = 200,
  fixture = lua_module, input = position, check = contains("dot_index_expression"),
})

case({
  name = "read_node", tool = "read_node", unit = "functions in the file", class = "linear", n = 200,
  fixture = lua_module, input = position, check = contains("fn1"),
})

case({
  name = "symbols", tool = "symbols", unit = "functions in the file", class = "linear", n = 200,
  fixture = lua_module, input = function() return { path = "mod.lua" } end, check = contains("fn1"),
})

case({
  name = "read_symbol", tool = "read_symbol", unit = "functions in the file", class = "linear", n = 200,
  fixture = lua_module, input = function() return { path = "mod.lua", name = "M.fn1" } end, check = contains("fn1"),
})

case({
  name = "tree_sitter_status", tool = "tree_sitter_status", unit = "none",
  fixture = lua_module, input = function() return { path = "mod.lua" } end,
  check = contains("parser ready for mod.lua"),
})

for _, method in ipairs({ "definition", "declaration", "implementation", "type_definition", "references" }) do
  case({
    name = method, tool = method, unit = "locations returned", class = "linear", n = 100,
    fixture = lua_module, setup = attach_module, input = position,
    check = contains("mod.lua"),
  })
end

case({
  name = "workspace_symbols", tool = "workspace_symbols", unit = "symbols returned", class = "linear", n = 100,
  fixture = lua_module, setup = attach_module,
  input = function() return { query = "fn", path = "mod.lua" } end, check = contains("fn1"),
})

case({
  name = "hover", tool = "hover", unit = "none",
  fixture = lua_module, setup = attach_module, input = position, check = contains("number"),
})

case({
  name = "lsp_status", tool = "lsp_status", unit = "none",
  fixture = lua_module, setup = attach_module,
  input = function() return { path = "mod.lua" } end, check = contains("bench"),
})

case({
  name = "rename_symbol", tool = "rename_symbol", unit = "edits returned", class = "linear", n = 100,
  fixture = lua_module, setup = attach_module,
  input = function() return { path = "mod.lua", line = 4, col = 9, new_name = "sum" } end,
  check = file_has("mod.lua", "local sum = a + b"),
})

case({
  name = "format", tool = "format", unit = "edits returned", class = "linear", n = 100,
  fixture = lua_module, setup = attach_module,
  input = function() return { path = "mod.lua" } end,
  check = file_has("mod.lua", "    return total"),
})

case({
  name = "code_action", tool = "code_action", unit = "none",
  fixture = lua_module, setup = attach_module,
  input = function() return { path = "mod.lua", line = 4, col = 9, index = 1 } end,
  check = file_has("mod.lua", "-- bench"),
})

case({
  name = "fix_diagnostic", tool = "fix_diagnostic", unit = "none",
  fixture = lua_module, setup = attach_module,
  input = function() return { path = "mod.lua", line = 4, col = 9, index = 1 } end,
  check = file_has("mod.lua", "-- bench"),
})

case({
  name = "diagnostics", tool = "diagnostics", unit = "diagnostics in the file", class = "linear", n = 100,
  fixture = lua_module, setup = attach_module,
  input = function() return { path = "mod.lua" } end, check = contains("unused total"),
})

case({
  name = "diagnostic_at", tool = "diagnostic_at", unit = "diagnostics in the file", n = 100,
  fixture = lua_module, setup = attach_module,
  input = function() return { path = "mod.lua", line = 4, col = 9 } end, check = contains("unused total 1"),
})

case({
  name = "diagnostic_next", tool = "diagnostic_next", unit = "diagnostics in the file", n = 100,
  fixture = lua_module, setup = attach_module,
  input = function() return { path = "mod.lua", line = 1, col = 1 } end, check = contains("unused total 1"),
})

local function git(dir, ...)
  local out = vim.system({ "git", "-C", dir, "-c", "user.name=bench", "-c", "user.email=bench@example.test",
    "-c", "commit.gpgsign=false", ... }):wait()
  assert(out.code == 0, out.stderr)
end

case({
  name = "session_create", kind = "custom", unit = "dirty files in the repository", n = 400,
  fixture = function(dir, n)
    git(dir, "init", "-q", "-b", "trunk")
    git(dir, "commit", "-q", "--allow-empty", "-m", "init")
    for i = 1, n do fx.write(("%s/dirty%05d.txt"):format(dir, i), "x\n") end
  end,
  setup = function(env)
    require("straps.state").new_session()
    count_blocking_calls(env)
  end,
  run = function(env, done)
    env.session = require("straps.state").new_session()
    done()
  end,
  check = function(env)
    if not env.session then return false, "new_session returned nothing" end
    return true
  end,
  direct = no_blocking_calls("the second new_session in a directory"),
})

case({
  name = "session_create_first", kind = "custom", unit = "dirty files in the repository", class = "linear", n = 400,
  fixture = function(dir, n)
    vim.fn.mkdir(dir .. "/repo", "p")
    git(dir .. "/repo", "init", "-q", "-b", "trunk")
    git(dir .. "/repo", "commit", "-q", "--allow-empty", "-m", "init")
    for i = 1, n do fx.write(("%s/repo/dirty%05d.txt"):format(dir, i), "x\n") end
  end,
  run = function(env, done)
    vim.cmd.cd(env.dir .. "/repo")
    env.session = require("straps.state").new_session()
    done()
  end,
  check = function(env)
    local text = table.concat(vim.api.nvim_buf_get_lines(env.session, 0, -1, false), "\n")
    if text:find("branch trunk", 1, true) then return true end
    return false, "the first session in the repository has no git branch line"
  end,
})

case({
  name = "provider_stream", kind = "custom", unit = "streamed text deltas", class = "linear", n = 200,
  config = { provider = "anthropic" },
  setup = function(env)
    env.restore_provider()
    local port_file = env.state .. "/sse-port"
    env.server = vim.system({ vim.v.progpath, "--clean", "-l", env.root .. "/tests/bench/stubs/sse.lua", port_file, tostring(env.n) })
    assert(vim.wait(10000, function() return vim.uv.fs_stat(port_file) ~= nil end, 10), "the SSE stub did not start")
    local port = vim.trim(table.concat(vim.fn.readfile(port_file), ""))
    require("straps").config.base_url = "http://127.0.0.1:" .. port
    env.session = require("straps.state").new_session()
    vim.api.nvim_set_current_buf(env.session)
    require("straps.state").append_text(env.session, "go")
  end,
  run = function(env, done)
    local loop = require("straps.loop")
    loop.start(env.session)
    local timer = vim.uv.new_timer()
    timer:start(5, 5, vim.schedule_wrap(function()
      if timer:is_closing() or loop.running(env.session) then return end
      timer:stop()
      timer:close()
      done()
    end))
  end,
  check = function(env)
    local text = table.concat(vim.api.nvim_buf_get_lines(env.session, 0, -1, false), "\n")
    env.server:kill(9)
    if text:find(("streamed line %d of the bench answer"):format(env.n), 1, true) then return true end
    return false, "the streamed answer did not reach the transcript: " .. text:sub(-300)
  end,
})

return { list = list, by_name = by_name, exempt = exempt }
