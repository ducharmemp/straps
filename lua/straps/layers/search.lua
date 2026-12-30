-- straps/layers/search.lua — the SEARCH layer: filesystem discovery (glob,
-- path_info, tree), content search (grep) and its bulk-edit companion.
-- tools.lua registers the layer's prompt-fragment slot, fn.system_prompt_layer.search, which returns ''.

local M = {}

function M.register()
  local registry = require("straps.registry")
  local define = registry.define_default

  -- --------------------------------------------------------------------- glob

  define({
    name = "tool.glob",
    kind = "tool",
    capability = "read",
    doc = "Expand a file glob pattern and return matching paths, one per line,"
      .. " capped at 500 entries (a truncation note is added if more matched)."
      .. " Uses Neovim glob() semantics: * matches within a path component, **"
      .. " matches recursively, ? matches one character, [abc] matches a set,"
      .. " {a,b} matches either alternative (an unbalanced { is an error)."
      .. " A pattern that contains a backtick is refused, because Vim runs the text between backticks as a command."
      .. " During a run, runs in a separate Neovim process and stops after 30 s."
      .. " Parameters: pattern (required) — e.g. 'lua/**/*.lua'.",
    input_schema = {
      type = "object",
      properties = {
        pattern = { type = "string", description = "Glob pattern, e.g. 'src/**/*.ts'." },
      },
      required = { "pattern" },
    },
    source = [==[
return function(input, ctx)
  if type(input.pattern) ~= "string" or input.pattern == "" then
    error("glob: pattern must be a non-empty string", 0)
  end
  if input.pattern:find("`", 1, true) then
    error("glob: the pattern must not contain a backtick, because Vim runs the text between backticks as a command", 0)
  end
  local cwd = vim.fn.getcwd()
  local ok, matches
  local child = [[
local ran, failure = pcall(function()
  for _, name in ipairs({ "wildignore", "suffixes", "shell", "shellcmdflag", "shellquote", "shellxquote" }) do
    vim.o[name] = vim.env["STRAPS_GLOB_" .. name]:sub(2)
  end
  vim.o.fileignorecase = vim.env.STRAPS_GLOB_fileignorecase == "1"
  vim.o.wildignorecase = vim.env.STRAPS_GLOB_wildignorecase == "1"
  local ok, matches = pcall(vim.fn.glob, io.stdin:read("*a"), false, true)
  io.stdout:write(vim.json.encode({ ok = ok, matches = ok and matches or tostring(matches) }))
  io.stdout:flush()
end)
if not ran then io.stderr:write(tostring(failure)) end
os.exit(ran and 0 or 1)
]]
  local env = {}
  for _, name in ipairs({ "wildignore", "suffixes", "shell", "shellcmdflag", "shellquote", "shellxquote" }) do
    env["STRAPS_GLOB_" .. name] = "=" .. vim.o[name]
  end
  env.STRAPS_GLOB_fileignorecase = vim.o.fileignorecase and "1" or "0"
  env.STRAPS_GLOB_wildignorecase = vim.o.wildignorecase and "1" or "0"
  local res
  if ctx and ctx.await then
    local registry = require("straps.registry")
    local release = registry.try_call("fn.subprocess_acquire", ctx,
      { tool = "glob", bufnr = ctx.bufnr, cmd = input.pattern }) or function() end
    local timed_out = false
    res = ctx.await(function(resolve)
      local spawned, proc = pcall(vim.system,
        { vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "--noplugin", "-n", "--cmd", "lua " .. child },
        { cwd = cwd, env = env, text = true, stdin = input.pattern },
        function(out) release(); resolve(out) end)
      if not spawned then release(); resolve(nil); return end
      if ctx.on_cancel then ctx.on_cancel(function() pcall(function() proc:kill(9) end) end) end
      vim.defer_fn(function()
        if not proc:is_closing() then
          timed_out = true
          pcall(function() proc:kill(9) end)
        end
      end, 30000)
    end)
    if timed_out then
      error("glob: timed out after 30 s expanding " .. input.pattern .. "; narrow the pattern", 0)
    end
  end
  if res then
    local decoded, out = pcall(vim.json.decode, res.stdout or "")
    if not decoded or type(out) ~= "table" then
      error("glob: the glob process failed (exit " .. tostring(res.code) .. "): " .. vim.trim(res.stderr or ""), 0)
    end
    ok, matches = out.ok, out.matches
  else
    ok, matches = pcall(vim.fn.glob, input.pattern, false, true)
  end
  if not ok then
    error("glob: invalid pattern " .. input.pattern .. ": " .. tostring(matches):gsub("^Vim:", ""), 0)
  end
  if #matches == 0 then
    return "no matches for pattern: " .. tostring(input.pattern)
  end
  local total = #matches
  local out, rows, offset = {}, {}, 0
  for i = 1, math.min(total, 500) do
    local path = matches[i]
    out[i] = path
    offset = offset + #path
    if not path:find("[%z\1-\31\127]") and path:find("%S") then
      rows[#rows + 1] = { path = path, last = offset }
    end
    offset = offset + 1
  end
  if total > 500 then
    out[#out + 1] = string.format("[truncated: showing 500 of %d matches]", total)
  end
  return table.concat(out, "\n"), { cwd = cwd, rows = rows }
end
]==],
  })

  -- ----------------------------------------------------------------- path_info

  define({
    name = "tool.path_info",
    kind = "tool",
    capability = "read",
    doc = "Inspect filesystem metadata for one or more paths without shelling out."
      .. " Returns type, size, permissions, mtime, symlink target, and whether a"
      .. " loaded buffer has unsaved changes. Read-only. Parameters: paths"
      .. " (required array of paths).",
    input_schema = {
      type = "object",
      properties = {
        paths = { type = "array", description = "Paths to inspect.", items = { type = "string" } },
      },
      required = { "paths" },
    },
    source = [==[
return function(input, ctx)
  if type(input.paths) ~= "table" or #input.paths == 0 then
    return "path_info: paths must be a non-empty array"
  end
  local out = {}
  for _, p in ipairs(input.paths) do
    if type(p) == "string" and p ~= "" then
      local full = vim.fn.fnamemodify(p, ":p")
      local stat = vim.uv.fs_lstat(full)
      if not stat then
        out[#out + 1] = p .. ": missing"
      else
        local target = ""
        if stat.type == "link" then
          local ok, t = pcall(vim.uv.fs_readlink, full)
          if ok and t then target = " -> " .. t end
        end
        local buf = -1
        for _, b in ipairs(vim.api.nvim_list_bufs()) do
          if vim.api.nvim_buf_get_name(b) == full then buf = b break end
        end
        local mod = ""
        if buf ~= -1 and vim.api.nvim_buf_is_loaded(buf) then
          mod = vim.bo[buf].modified and " loaded modified" or " loaded clean"
        end
        out[#out + 1] = string.format("%s: %s%s size=%s mode=%o mtime=%s%s",
          p, stat.type or "?", target, tostring(stat.size or 0), stat.mode or 0,
          stat.mtime and tostring(stat.mtime.sec) or "?", mod)
      end
    end
  end
  if #out == 0 then return "path_info: no valid paths" end
  return table.concat(out, "\n")
end
]==],
  })

  -- ---------------------------------------------------------------------- tree

  define({
    name = "tool.tree",
    kind = "tool",
    capability = "read",
    doc = "List a bounded directory tree without shelling out. Honors optional"
      .. " max_depth (default 2, max 6), max_entries (default 200, max 1000),"
      .. " and hidden (default false). Read-only. Parameters: path (optional,"
      .. " default '.').",
    input_schema = {
      type = "object",
      properties = {
        path = { type = "string", description = "Directory to list (default '.')." },
        max_depth = { type = "integer", description = "Maximum depth (default 2, max 6)." },
        max_entries = { type = "integer", description = "Maximum entries (default 200, max 1000)." },
        hidden = { type = "boolean", description = "Include dotfiles/directories (default false)." },
      },
      required = {},
    },
    source = [==[
return function(input, ctx)
  local root = vim.fn.fnamemodify(input.path or ".", ":p")
  local stat = vim.uv.fs_stat(root)
  if not stat then return "tree: no such path: " .. tostring(input.path or ".") end
  if stat.type ~= "directory" then return "tree: not a directory: " .. tostring(input.path or ".") end
  local max_depth = math.min(math.max(tonumber(input.max_depth) or 2, 0), 6)
  local max_entries = math.min(math.max(tonumber(input.max_entries) or 200, 1), 1000)
  local include_hidden = input.hidden == true
  local out, count, truncated = { vim.fn.fnamemodify(root, ":~:.") .. "/" }, 0, false
  local function children(dir)
    local items = {}
    local fs = vim.uv.fs_scandir(dir)
    if not fs then return items end
    while true do
      local name, typ = vim.uv.fs_scandir_next(fs)
      if not name then break end
      if include_hidden or name:sub(1, 1) ~= "." then
        items[#items + 1] = { name = name, type = typ or "?" }
      end
    end
    table.sort(items, function(a, b)
      if a.type == b.type then return a.name < b.name end
      return a.type == "directory"
    end)
    return items
  end
  local function walk(dir, prefix, depth)
    if depth >= max_depth or truncated then return end
    local items = children(dir)
    for i, it in ipairs(items) do
      if count >= max_entries then truncated = true; return end
      count = count + 1
      local last = i == #items
      local branch = last and "└── " or "├── "
      local next_prefix = prefix .. (last and "    " or "│   ")
      local suffix = it.type == "directory" and "/" or ""
      out[#out + 1] = prefix .. branch .. it.name .. suffix
      if it.type == "directory" then walk(dir .. "/" .. it.name, next_prefix, depth + 1) end
      if truncated then return end
    end
  end
  walk(root:gsub("/+$", ""), "", 0)
  if truncated then out[#out + 1] = string.format("[truncated: showing %d entries; raise max_entries or narrow path]", count) end
  return table.concat(out, "\n")
end
]==],
  })

  -- --------------------------------------------------------------------- grep

  define({
    name = "tool.grep",
    kind = "tool",
    capability = "read",
    doc = "Search file contents for a regular-expression pattern. Uses ripgrep"
      .. " (rg) when installed, otherwise falls back to `grep -rnH`. Returns"
      .. " matching lines as file:line:text, capped at 100000 bytes with a"
      .. " truncation note. As a side effect it also populates this session's"
      .. " findings list (the session window's location list when on-screen; a"
      .. " windowless session keeps it in a private session store and never touches"
      .. " the global quickfix list; title 'straps: grep <pattern>'), so the user"
      .. " can jump through the matches with :lnext/:lprev and bulk-edit them with"
      .. " the bulk_replace tool. The list window is not opened unless open=true,"
      .. " and opening it never moves focus. Parameters: pattern (required) — regex in rg/grep syntax; path"
      .. " (optional, default '.') — file or directory to search; glob (optional)"
      .. " — only search files matching this glob, e.g. '*.lua'; case_insensitive"
      .. " (optional, default false); fixed_string (optional, default false) —"
      .. " treat pattern as a literal string, not a regex; context (optional) —"
      .. " show this many lines around each match; timeout_ms (optional, default"
      .. " 30000) — the search is killed after this long and reports a timeout;"
      .. " open (optional, default false) — open the findings list window;"
      .. " enclosing (optional, default true) — append the enclosing function, method or class"
      .. " to each match line as '[in <kind> <name> L<first>-<last>]', except on the line"
      .. " that opens it, for files up to 1 MiB with a tree-sitter parser, in at most the"
      .. " first 50 files with matches; it starts no new file after 500 ms. read_findings, when the editor"
      .. " tools are loaded, reads those units for every match in one call; a result with two or more"
      .. " such matches ends with a line that names it, when the findings list was set and the session is offered"
      .. " read_findings.",
    input_schema = {
      type = "object",
      properties = {
        pattern = { type = "string", description = "Regex pattern to search for." },
        path = { type = "string", description = "File or directory to search (default '.')." },
        glob = { type = "string", description = "Only search files matching this glob, e.g. '*.lua'." },
        case_insensitive = { type = "boolean", description = "Match case-insensitively (default false)." },
        fixed_string = { type = "boolean", description = "Treat pattern as a literal string, not a regex (default false)." },
        context = { type = "integer", description = "Lines of context to show around each match." },
        timeout_ms = { type = "integer", description = "Kill the search after this many milliseconds (default 30000)." },
        open = { type = "boolean", description = "Open the findings list window when there are matches (default false)." },
        enclosing = { type = "boolean", description = "Append each match's enclosing function, method or class (default true)." },
      },
      required = { "pattern" },
    },
    source = [==[
return function(input, ctx)
  local context = tonumber(input.context)
  local registry = require("straps.registry")
  if not (ctx and ctx.await) then
    error("grep: requires a run ctx (ctx.await)", 0)
  end
  local release = registry.try_call("fn.subprocess_acquire", ctx,
    { tool = "grep", bufnr = ctx.bufnr, cmd = input.pattern }) or function() end
  local cmd
  local rg = vim.fn.exepath("rg")
  if rg ~= "" then
    local ok_threads, threads = pcall(registry.try_call, "fn.subprocess_threads")
    cmd = { rg, "--line-number", "--with-filename", "--no-heading", "--color=never" }
    if ok_threads and type(threads) == "number" then
      cmd[#cmd + 1] = "--threads"
      cmd[#cmd + 1] = tostring(math.max(1, math.floor(threads)))
    end
    if input.case_insensitive then cmd[#cmd + 1] = "-i" end
    if input.fixed_string then cmd[#cmd + 1] = "-F" end
    if context and context > 0 then
      cmd[#cmd + 1] = "-C"
      cmd[#cmd + 1] = tostring(math.floor(context))
    end
    if type(input.glob) == "string" and input.glob ~= "" then
      cmd[#cmd + 1] = "-g"
      cmd[#cmd + 1] = input.glob
    end
  else
    cmd = { require("straps.executable")("grep"), "-rnH" }
    if input.case_insensitive then cmd[#cmd + 1] = "-i" end
    if input.fixed_string then cmd[#cmd + 1] = "-F" end
    if context and context > 0 then
      cmd[#cmd + 1] = "-C"
      cmd[#cmd + 1] = tostring(math.floor(context))
    end
    if type(input.glob) == "string" and input.glob ~= "" then
      cmd[#cmd + 1] = "--include=" .. input.glob
    end
  end
  cmd[#cmd + 1] = "--"
  cmd[#cmd + 1] = input.pattern
  cmd[#cmd + 1] = input.path or "."
  local timeout_ms = tonumber(input.timeout_ms) or 30000
  local timed_out = false
  local res = ctx.await(function(resolve)
    local ok_spawn, proc = pcall(vim.system, cmd, { text = true }, function(out)
      release()
      resolve(out)
    end)
    if not ok_spawn then
      release()
      resolve({ code = -1, stdout = "", stderr = "could not spawn: " .. tostring(proc) })
      return
    end
    if ctx.on_cancel then
      ctx.on_cancel(function() pcall(function() proc:kill(9) end) end)
    end
    vim.defer_fn(function()
      if proc and not proc:is_closing() then
        timed_out = true
        pcall(function() proc:kill(9) end)
      end
    end, timeout_ms)
  end)
  local out = res.stdout or ""
  if timed_out then
    return ("grep timed out after %d ms (killed); narrow the pattern or path, or pass timeout_ms"):format(timeout_ms)
      .. (out ~= "" and ("\npartial output:\n" .. require("straps.state").utf8_cut(out, 20000)) or "")
  end

  -- Populate the session's findings list from the matches so the user can step
  -- them and bulk_replace over them. This is a pure side effect: the text summary
  -- returned below is unchanged. rg/grep emit `file:line:text`; parse that
  -- (also tolerate an optional `file:line:col:text` if a column is present).
  -- Context lines (from the context param) use `-` separators and `--` group
  -- dividers, so they fall through this match — only real matches enter the
  -- findings list.
  local title = "straps: grep " .. tostring(input.pattern)
  -- Route to THIS session's findings list (its window's location list when
  -- on-screen, its private store when windowless, else the global quickfix list).
  local findings = require("straps.findings")
  local set_kind = "quickfix"
  local list_kept, list_set = false, false
  local function set_qf(items)
    local ok, kind = pcall(findings.set_locations, ctx and ctx.bufnr, { title = title, items = items }, input.open == true, ctx)
    if ok and kind then set_kind, list_set = kind, true end
    if ok and not kind then list_kept = true end
  end
  local function parse_items(text)
    local items = {}
    for line in (text .. "\n"):gmatch("(.-)\n") do
      if line ~= "" then
        local file, lnum, rest = line:match("^(.-):(%d+):(.*)$")
        if file and file ~= "" then
          items[#items + 1] = {
            filename = file,
            lnum = tonumber(lnum),
            col = 1,
            text = rest,
          }
        end
      end
    end
    return items
  end

  if out == "" then
    -- Both rg and grep exit 1 on "no matches"; anything else is a real error.
    if res.code == 1 or res.code == 0 then
      -- A genuine zero-match search: reflect it by clearing the findings list.
      set_qf({})
      if list_kept then return "no matches [the findings list was not cleared: the run stopped or the session closed while it was set]" end
      return "no matches"
    end
    -- A real failure: leave any existing findings list untouched.
    return string.format("grep failed (exit %d): %s", res.code, res.stderr or "")
  end

  -- Only replace the findings list when parsing actually yielded entries, so a
  -- parse hiccup on a non-empty result can't clobber a good existing list.
  local items = parse_items(out)
  if #items > 0 then
    set_qf(items)
  end

  local enclosed = 0
  if input.enclosing ~= false and #items > 0 then
    local file_limit = 50
    local order, by_file, files_seen, skipped_files = {}, {}, {}, false
    for _, it in ipairs(items) do
      if not files_seen[it.filename] then
        files_seen[it.filename] = true
        if #order < file_limit then
          by_file[it.filename] = { lines = {} }
          order[#order + 1] = it.filename
        else
          skipped_files = true
        end
      end
      local f = by_file[it.filename]
      if f then f.lines[#f.lines + 1] = it.lnum end
    end
    local syms = {}
    local deadline = vim.uv.hrtime() + 500e6
    for _, file in ipairs(order) do
      if vim.uv.hrtime() > deadline then
        skipped_files = true
        break
      end
      local ok, map = pcall(registry.try_call, "fn.enclosing_symbols", file, by_file[file].lines)
      if ok and type(map) == "table" then syms[file] = map end
    end
    local annotated = {}
    for line in (out .. "\n"):gmatch("(.-)\n") do
      local file, lnum = line:match("^(.-):(%d+):")
      local s = file and syms[file] and syms[file][tonumber(lnum)]
      if s and s.sr == tonumber(lnum) then s = nil end
      if s then enclosed = enclosed + 1 end
      annotated[#annotated + 1] = s and string.format("%s  [in %s %s L%d-%d]", line, s.kind, s.name, s.sr, s.er) or line
    end
    if annotated[#annotated] == "" then annotated[#annotated] = nil end
    out = table.concat(annotated, "\n")
    if skipped_files then
      out = out .. "\n[enclosing symbols shown for at most the first " .. file_limit .. " files with matches, starting none after 500 ms]"
    end
  end

  local cap = 100000
  if #out > cap then
    out = require("straps.state").utf8_cut(out, cap) .. "\n[truncated: output exceeded " .. cap .. " bytes; narrow the pattern or path]"
  end
  if #items > 0 and set_kind == findings.STORE_KIND then
    out = out .. "\n[" .. findings.nav_hint(set_kind) .. "]"
  end
  if list_kept then
    out = out .. "\n[the findings list was not set: the run stopped or the session closed while it was set;"
      .. " the previous list is unchanged]"
  end
  local _, offered = pcall(function() return vim.b[ctx.bufnr].straps_tool_filter end)
  local listed = type(offered) ~= "table" or #offered == 0 or vim.tbl_contains(offered, "read_findings")
  if enclosed >= 2 and list_set and listed and registry.get("tool.read_findings") then
    out = out .. "\n[" .. enclosed .. " matches carry an enclosing symbol; read_findings reads the code around them in one call,"
      .. " up to its max_lines]"
  end
  return out
end
]==],
  })

  -- ------------------------------------------------------------- bulk_replace

  local delimiters = "#@!%,;:^$*+=?/-"
  define({
    name = "tool.bulk_replace",
    kind = "tool",
    capability = "edit",
    doc = "Substitute text across the CURRENT findings list — the set the grep"
      .. " tool populates for THIS session — as a single native multi-file edit."
      .. " Puts the pattern in the search register and runs"
      .. " `smagic##<replacement>#<flags>` (the delimiter is the first of " .. delimiters .. " absent"
      .. " from the replacement) on the line of every"
      .. " entry (as :ldo/:cdo would, but without moving any window or the jumplist),"
      .. " editing each file THROUGH its buffer so the changes enter each"
      .. " file's native undo history (revert with `u`, `:earlier`, or undotree in"
      .. " that buffer), then writes each changed file once. Populate the list with the grep tool first; an"
      .. " empty list returns a message. (Each session has its OWN findings list:"
      .. " a private store mirrored to its window's location list when visible.)"
      .. " It refuses a findings list in which an entry's file buffer was wiped before the call (run grep again). The files load"
      .. " a few at a time between editor updates; a stop during loading, a file that fails to load or is closed"
      .. " meanwhile, or a change to the files or entry texts of the findings list meanwhile refuses the call with"
      .. " nothing changed. Before the first substitution it checks every file: a file that changed on disk since its"
      .. " buffer loaded, a file another session wrote since this session read it, or a file whose encoding cannot"
      .. " represent the replacement refuses the call and is named. When a write fails, that file and the files not"
      .. " yet written return to their text before the call, and the error names the files already saved."
      .. " It skips an entry whose buffer name starts with a URI scheme (term://, oil://) or whose"
      .. " 'buftype' is not empty, and the result reports the number of skipped buffers."
      .. " This is a WRITE tool and prompts for"
      .. " confirmation. Parameters: pattern (required) — a Vim :s search pattern"
      .. " (Vim regex, NOT rg/PCRE); replacement (required) — the replacement"
      .. " text (Vim :s syntax, e.g. \\1 backreferences; a replacement that starts with"
      .. " \\= or ~, ends in an unescaped backslash, contains a newline, carriage return, | or NUL, or contains"
      .. " every candidate delimiter is refused; a pattern containing a newline, carriage return, | or NUL is"
      .. " refused); flags (optional, default"
      .. " 'ge') — :s flags; c, n and & are rejected; the 'e' flag is always ensured so a file in the list"
      .. " with no match does not abort the run; dry_run (optional) — when true,"
      .. " report how many findings-list entries and distinct files WOULD be edited"
      .. " without changing anything. Returns the number of files changed. Afterwards the search register"
      .. " holds its previous text and direction and search highlighting keeps its previous state, but its offset,"
      .. " magic state and smartcase override are reset.",
    input_schema = {
      type = "object",
      properties = {
        pattern = {
          type = "string",
          description = "Vim :s search pattern (Vim regex); must not contain a newline, carriage return, | or NUL.",
        },
        replacement = {
          type = "string",
          description = "Replacement text (Vim :s syntax). Must not start with \\= or ~, end in an unescaped backslash,"
            .. " contain a newline, carriage return, | or NUL, or contain every candidate delimiter (" .. delimiters .. ").",
        },
        flags = { type = "string", description = ":s flags (default 'ge'; 'e' is always ensured; c, n and & are rejected)." },
        dry_run = { type = "boolean", description = "Report the would-edit count without changing files." },
      },
      required = { "pattern", "replacement" },
    },
    source = "local delimiters = " .. ("%q"):format(delimiters) .. "\n" .. [==[
return function(input, ctx)
  local pattern = input.pattern
  local replacement = input.replacement
  if type(pattern) ~= "string" or pattern == "" then
    error("bulk_replace: pattern must be a non-empty string", 0)
  end
  if type(replacement) ~= "string" then
    error("bulk_replace: replacement must be a string", 0)
  end
  local flags = input.flags
  if type(flags) ~= "string" or flags == "" then flags = "ge" end
  if flags:find("[cn]") then
    error("bulk_replace: flags c (confirm each match) and n (count only, no substitution) are not supported", 0)
  end
  if not flags:match("^[egijklmpr#]*$") then
    error("bulk_replace: flags contain unsupported characters", 0)
  end
  if not flags:find("e", 1, true) then flags = flags .. "e" end

  local function reject_cmd_chars(label, value)
    if value:find("\n", 1, true) or value:find("\r", 1, true)
      or value:find("|", 1, true) then
      error("bulk_replace: " .. label .. " must not contain newline, carriage return or |", 0)
    end
  end
  reject_cmd_chars("pattern", pattern)
  reject_cmd_chars("replacement", replacement)
  if pattern:find("\0", 1, true) or replacement:find("\0", 1, true) then
    error("bulk_replace: pattern and replacement must not contain a NUL byte", 0)
  end
  if replacement:sub(1, 2) == "\\=" or replacement:sub(1, 1) == "~" then
    error("bulk_replace: a replacement must not start with \\= (expression) or ~ (previous replacement)", 0)
  end
  if #replacement:match("\\*$") % 2 == 1 then
    error("bulk_replace: a replacement must not end in an unescaped backslash", 0)
  end
  local delim
  for c in delimiters:gmatch(".") do
    if not replacement:find(c, 1, true) then
      delim = c
      break
    end
  end
  if not delim then
    error("bulk_replace: the replacement uses every available :s delimiter (" .. table.concat(vim.split(delimiters, ""), " ") .. ")", 0)
  end

  local findings = require("straps.findings")
  local approved = findings.take_approved(ctx and ctx.bufnr, input)
  if approved and approved ~= findings.signature(ctx and ctx.bufnr) then
    error("bulk_replace: the findings list changed after this call was approved; call bulk_replace again to review the new list", 0)
  end
  local qf, list_kind = findings.get_locations(ctx and ctx.bufnr)
  if type(qf) ~= "table" or #qf == 0 then
    return "findings list is empty — run grep first to populate it"
  end

  -- Distinct files behind the findings-list entries (by resolved buffer number).
  local bufs, seen, paths, skipped = {}, {}, {}, 0
  for _, e in ipairs(qf) do
    local b = e.bufnr
    if type(b) == "number" and b ~= 0 and not seen[b] then
      seen[b] = true
      if b > 0 and vim.api.nvim_buf_is_valid(b) and not findings.is_file_buffer(b) then
        skipped = skipped + 1
      else
        bufs[#bufs + 1] = b
        local name = vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b) or ""
        if name ~= "" and require("straps.protected_paths").attachment_target("bulk_replace", { path = name }) then
          error("bulk_replace: private attachment store", 0)
        end
        paths[b] = type(e.filename) == "string" and e.filename ~= "" and e.filename or (name ~= "" and name) or ("buffer " .. b)
      end
    end
  end
  local skipped_note = skipped > 0
    and ("; skipped %d buffer%s that %s not a file"):format(skipped, skipped == 1 and "" or "s", skipped == 1 and "is" or "are") or ""

  for _, b in ipairs(bufs) do
    if b > 0 and not vim.api.nvim_buf_is_valid(b) then
      error(("bulk_replace: %s is no longer open; run grep again to refresh the findings list"):format(paths[b]), 0)
    end
  end

  if input.dry_run then
    return string.format(
      "dry_run: would substitute over %d %s entr%s across %d file%s (no changes made)%s",
      #qf, list_kind, #qf == 1 and "y" or "ies", #bufs, #bufs == 1 and "" or "s", skipped_note)
  end

  local function identity(list)
    local parts = {}
    for _, e in ipairs(list) do parts[#parts + 1] = tostring(e.bufnr) .. ":" .. tostring(e.text) end
    return table.concat(parts, "\n")
  end
  local before = identity(qf)
  local pace = findings.pacer(ctx)
  for _, b in ipairs(bufs) do
    if not pace() then error("bulk_replace: cancelled before any change", 0) end
    if not vim.api.nvim_buf_is_valid(b) then
      error(("bulk_replace: %s was closed while files loaded; nothing changed; call bulk_replace again"):format(paths[b]), 0)
    end
    pcall(require("straps.registry").call, "fn.load_file_buf", b)
    if findings.closed(b) then error(("bulk_replace: could not load %s; nothing changed; call bulk_replace again"):format(paths[b]), 0) end
  end
  if ctx and ctx.cancelled and ctx.cancelled() then error("bulk_replace: cancelled before any change", 0) end
  if identity(findings.get_locations(ctx and ctx.bufnr) or {}) ~= before then
    error("bulk_replace: the findings list changed while files loaded; nothing changed; call bulk_replace again to act on the current list", 0)
  end
  for _, b in ipairs(bufs) do
    if findings.closed(b) then
      error(("bulk_replace: %s was closed while files loaded; nothing changed; call bulk_replace again"):format(paths[b]), 0)
    end
  end

  local registry, save = require("straps.registry"), require("straps.buffer_save")
  local function listing(rows)
    local shown = vim.list_slice(rows, 1, 20)
    if #rows > #shown then shown[#shown + 1] = ("... and %d more"):format(#rows - #shown) end
    return table.concat(shown, "\n")
  end
  local conflicts, unencodable = {}, {}
  for _, b in ipairs(bufs) do
    local status, why = registry.call("fn.reconcile_buf", b)
    if status == "reloaded" then
      conflicts[#conflicts + 1] = paths[b] .. ": changed on disk since its buffer was loaded; the buffer has been reloaded"
    elseif status == nil then
      conflicts[#conflicts + 1] = paths[b] .. ": " .. tostring(why)
    else
      local seen_ok, writer = registry.call("fn.check_writer", ctx and ctx.bufnr, b)
      if seen_ok == nil then conflicts[#conflicts + 1] = paths[b] .. ": " .. tostring(writer) end
    end
    local char, encoding = save.unconvertible_text(b, replacement)
    if char then
      unencodable[#unencodable + 1] = ("%s: encoded in %s, which cannot represent \"%s\""):format(paths[b], encoding, char)
    end
  end
  if #conflicts > 0 then
    error("bulk_replace: nothing changed; another agent or process edited files in the findings list:\n" .. listing(conflicts)
      .. "\nre-read these files, run grep again and repeat the call if it still applies", 0)
  end
  if #unencodable > 0 then
    error("bulk_replace: nothing changed; the replacement does not fit the encoding of these files:\n" .. listing(unencodable), 0)
  end

  local before = {}
  for _, b in ipairs(bufs) do before[b] = save.snapshot(b) end
  local function restore_from(first)
    local kept = {}
    for i = first, #bufs do
      local b = bufs[i]
      if save.changed(b, before[b]) and not save.restore(b, before[b]) then kept[#kept + 1] = paths[b] end
    end
    return #kept == 0 and "" or "\nthese buffers could not be restored and keep the unsaved change:\n" .. listing(kept)
  end

  local command = ("smagic%s%s%s%s%s"):format(delim, delim, replacement, delim, flags)
  local saved_pattern, saved_forward, saved_highlight = vim.fn.getreg("/"), vim.v.searchforward, vim.v.hlsearch
  local saved_magic = vim.o.magic
  vim.fn.setreg("/", pattern)
  local called, ok, err = pcall(function()
    if not saved_magic then vim.o.magic = true end
    return findings.locations_do(ctx and ctx.bufnr, command)
  end)
  if not saved_magic then pcall(function() vim.o.magic = false end) end
  vim.fn.setreg("/", saved_pattern)
  vim.v.searchforward = saved_forward
  vim.v.hlsearch = saved_highlight
  if not called then ok, err = false, ok end
  if not ok then
    error("bulk_replace: substitution failed: " .. save.error_line(err) .. "; no file was written" .. restore_from(1), 0)
  end

  for _, b in ipairs(bufs) do
    local char, encoding
    if save.changed(b, before[b]) then char, encoding = save.unconvertible_change(b, before[b]) end
    if char then error("bulk_replace: " .. save.unconvertible_message(paths[b], char, encoding) .. restore_from(1), 0) end
  end

  local saved, notes = {}, {}
  for i, b in ipairs(bufs) do
    if save.changed(b, before[b]) then
      local status, why = registry.call("fn.reconcile_buf", b, { no_reload = true })
      local written = false
      if status == "clean" then written, why = save.write(b) end
      if not written then
        local rest = restore_from(i)
        error(("bulk_replace: could not save %s: %s; it and the files after it in the findings list were not changed"):format(paths[b], tostring(why))
          .. (#saved > 0 and ("\nalready saved with the replacement:\n" .. listing(saved)) or "; no file was written") .. rest, 0)
      end
      saved[#saved + 1] = paths[b]
      if why then notes[#notes + 1] = paths[b] .. ": " .. save.autocommand_note(why) end
    end
  end
  local changed = #saved

  return string.format(
    "bulk_replace: applied `%s` with search pattern `%s` across the %s list; %d file%s changed"
    .. " — undo with u in each buffer%s",
    command, pattern, list_kind, changed, changed == 1 and "" or "s", skipped_note)
    .. (#notes > 0 and "\n" .. listing(notes) or "")
end
]==],
  })
end

return M
