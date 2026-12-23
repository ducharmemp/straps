local M = { strict_observation = true }

M.limits = {
  capture_bytes = 16 * 1024 * 1024,
  session_bytes = 64 * 1024 * 1024,
  handles = 32,
  timeout_ms = 120000,
}

local stores = {}

local function registry() return require("straps.registry") end

local function store(bufnr)
  local s = stores[bufnr]
  if s then return s end
  s = { handles = {}, used = 0, reserved = 0, count = 0, next = 0 }
  stores[bufnr] = s
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_create_autocmd({ "BufUnload", "BufWipeout", "BufDelete" }, {
      buffer = bufnr,
      once = true,
      callback = function() if stores[bufnr] == s then stores[bufnr] = nil end end,
    })
  end
  return s
end

function M.usage(bufnr)
  local s = stores[bufnr]
  if not s then return { bytes = 0, handles = 0, reserved = 0 } end
  return { bytes = s.used, handles = s.count, reserved = s.reserved }
end

local function drop(s, id)
  local h = s.handles[id]
  if not h then return false end
  s.handles[id] = nil
  s.used = s.used - h.bytes
  s.count = s.count - 1
  return true
end

local function publish(s, name, streams, meta)
  local bytes = 0
  for _, data in pairs(streams) do bytes = bytes + #data end
  if bytes > M.limits.capture_bytes then return nil, ("capture exceeds the capture limit (%d bytes)"):format(M.limits.capture_bytes) end
  local evict, freed = {}, 0
  if meta.ephemeral then
    for id, h in pairs(s.handles) do
      if h.ephemeral then
        evict[#evict + 1] = id
        freed = freed + h.bytes
      end
    end
  end
  if s.count - #evict >= M.limits.handles then
    return nil, ("capture limit reached (%d handles); release one with capture{release=...}"):format(M.limits.handles)
  end
  if s.used - freed + s.reserved + bytes > M.limits.session_bytes then
    return nil, ("session capture quota exceeded (%d of %d bytes in use or reserved)"):format(s.used + s.reserved, M.limits.session_bytes)
  end
  for _, id in ipairs(evict) do drop(s, id) end
  s.next = s.next + 1
  local id = name .. ":" .. s.next
  s.handles[id] = { streams = streams, bytes = bytes, ephemeral = meta.ephemeral, source = meta.source }
  s.used = s.used + bytes
  s.count = s.count + 1
  return id
end

local function lookup(bufnr, ref)
  if type(ref) ~= "string" then return nil, "from must be a handle string" end
  local id, stream = ref:match("^([^/]+)/(.+)$")
  id = id or ref
  local s = stores[bufnr]
  local h = s and s.handles[id]
  if not h then return nil, "no capture " .. id .. " in this session" end
  if not stream then
    for _, candidate in ipairs({ "stdout", "content", "result", "output", "error", "stderr" }) do
      if h.streams[candidate] then stream = candidate break end
    end
  end
  local data = stream and h.streams[stream]
  if not data then return nil, "capture " .. id .. " has no stream " .. tostring(stream) end
  return data, id .. "/" .. stream
end

local function cancelled(ctx) return ctx.cancelled and ctx.cancelled() end

local function isolated(ctx)
  return setmetatable({ emit = function() end, batch_preview = false }, { __index = ctx })
end

local function confirm(name, input, c)
  local allowed, reason, source = registry().call("hook.confirm", name, input, c)
  if not allowed then return false, reason, source end
  registry().call_hooks("hook.before_tool", name, input, c)
  return true
end

local function may_prompt(name, input, ctx)
  local reg = registry()
  if not reg.child_permission(name, input, ctx) then return false end
  if reg.gated_confirm_unprompted(ctx) then return false end
  if reg.try_call("fn.readonly_policy", name, input) then return false end
  if require("straps.protected_paths").match_tool_call(name, input) then return true end
  local cap = reg.try_call("fn.capability", name, input)
  local ok, allowed = pcall(reg.granted, ctx.bufnr)
  allowed = ok and allowed or {}
  if allowed["cap:" .. tostring(cap)] then return false end
  if cap == "edit" and allowed["editfiles:*"] then return false end
  local kok, key = pcall(reg.tool_grant_key, name)
  if kok and allowed[key] then return false end
  return true
end

local function clipped(input)
  local n = 0
  for _, v in pairs(input) do
    n = n + 1
    local s = type(v) == "string" and v or vim.inspect(v, { newline = " ", indent = "" })
    if #s > 300 then return true end
  end
  return n > 30
end

local function open_view(title, sections)
  local lines = {}
  for _, section in ipairs(sections) do
    lines[#lines + 1] = "== " .. section[1] .. " =="
    for _, line in ipairs(vim.split(section[2], "\n", { plain = true })) do lines[#lines + 1] = line end
  end
  local buf = vim.api.nvim_create_buf(false, true)
  local ok, err = pcall(function()
    vim.bo[buf].bufhidden = "wipe"
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
  end)
  if not ok then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    return nil, err
  end
  local wok, win = pcall(vim.api.nvim_open_win, buf, false, { split = "below", win = -1 })
  if not wok then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    return nil, win
  end
  pcall(function() vim.wo[win].winbar = "straps: full input for " .. title:gsub("%%", "%%%%") .. ", awaiting confirmation" end)
  return function()
    if vim.api.nvim_win_is_valid(win) then pcall(vim.api.nvim_win_close, win, true) end
    if vim.api.nvim_buf_is_valid(buf) then pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
  end
end

M.open_view = open_view

local function gate(name, input, ctx, review, private)
  local close
  if review and may_prompt(name, input, ctx) then
    local why
    close, why = M.open_view(name, review)
    if not close then return nil, name .. ": cannot show the full arguments for review (" .. tostring(why) .. ")" end
  end
  local ok, allowed, why, run, discard = pcall(registry().gate_tool, name, input, ctx, { confirm = confirm })
  if close then close() end
  if ok and allowed then return run, discard end
  local reason = tostring(ok and why or allowed)
  if not private then return nil, name .. ": " .. reason end
  local short = reason:match("^(blocked by [^:]+)") or reason:match("^(user denied)") or "refused"
  return nil, name .. ": " .. short, reason
end

local function policy_stamp(name)
  local reg = registry()
  local parts = {}
  for _, entry in ipairs({ "tool." .. name, "hook.confirm", "hook.before_tool", "fn.capability", "fn.readonly_policy" }) do
    local e = reg.get(entry)
    parts[#parts + 1] = entry .. "=" .. tostring(e and e.identity)
  end
  for _, g in ipairs(reg.guard_entries()) do parts[#parts + 1] = tostring(g.name) .. "=" .. tostring(g.identity) end
  return table.concat(parts, ";")
end

local function post(name, input, result, ok, ctx)
  local out, still_ok, withheld = registry().after_guards(name, input, tostring(result), ok, ctx)
  return tostring(out), still_ok and not withheld, withheld
end

local function limit_text(cap)
  if cap < M.limits.capture_bytes then return ("the %d bytes left in the session quota"):format(cap) end
  return ("the capture limit (%d bytes)"):format(cap)
end

function M.run_command(cmd, stdin, ctx, opts)
  local cap = opts.cap
  local timeout_ms = opts.timeout_ms
  local out, err = {}, {}
  local total = 0
  local overflow, finished, timed_out = false, false, false
  local proc, read_error
  local release = registry().try_call("fn.subprocess_acquire", ctx, { tool = opts.tool, bufnr = ctx.bufnr, cmd = cmd })
    or function() end
  if opts.check and not opts.strict then
    local ok, current, why = pcall(opts.check)
    if not ok or not current then
      release()
      return { stale = ok and why or "command validation failed" }
    end
  end
  local function kill_tree(sig)
    if not (proc and proc.pid) then return end
    local ok = pcall(function() assert(vim.uv.kill(-proc.pid, sig)) end)
    if not ok then pcall(function() proc:kill(sig) end) end
  end
  local eof = {}
  local function take(dst, failure, chunk)
    if opts.strict then
      if failure or eof[dst] then read_error = true end
      if chunk == nil then eof[dst] = true end
    end
    if not chunk or chunk == "" or overflow then return end
    if total + #chunk > cap then
      overflow = true
      kill_tree("sigkill")
      return
    end
    total = total + #chunk
    dst[#dst + 1] = chunk
  end
  local res = ctx.await(function(resolve)
    local cwd = vim.fn.getcwd(-1, -1)
    local bash = require("straps.executable")("bash", cwd)
    if opts.strict then
      local ok, current, why = pcall(opts.check)
      if not ok or not current then
        release()
        resolve({ stale = ok and why or "command validation failed" })
        return
      end
    end
    local ok_spawn, spawned = pcall(vim.system, { bash, "-lc", cmd }, {
      cwd = cwd,
      detach = true,
      stdin = stdin or false,
      stdout = function(failure, chunk) take(out, failure, chunk) end,
      stderr = function(failure, chunk) take(err, failure, chunk) end,
    }, function(r)
      finished = true
      release()
      resolve(r)
    end)
    if not ok_spawn then
      finished = true
      release()
      resolve({ code = -1, spawn_error = tostring(spawned) })
      return
    end
    proc = spawned
    if ctx.on_cancel then ctx.on_cancel(function() kill_tree("sigkill") end) end
    vim.defer_fn(function()
      if finished then return end
      timed_out = true
      kill_tree("sigterm")
      vim.defer_fn(function() if not finished then kill_tree("sigkill") end end, 2000)
    end, timeout_ms)
  end)
  return {
    stale = res.stale,
    read_error = opts.strict and (read_error or not eof[out] or not eof[err]),
    code = res.code,
    signal = res.signal,
    spawn_error = res.spawn_error,
    stdout = table.concat(out),
    stderr = table.concat(err),
    overflow = overflow,
    timed_out = timed_out,
  }
end

function M.read_buffer(path, cap)
  local is_file, full = pcall(require("straps.state").file_path, path)
  if not is_file then return nil, full end
  local buf
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b) == full then buf = b break end
  end
  if not buf then
    if vim.fn.filereadable(full) ~= 1 then return nil, "cannot open " .. path .. ": no such file" end
    buf = vim.fn.bufadd(full)
  end
  local ok = pcall(registry().call, "fn.load_file_buf", buf)
  if not ok or not vim.api.nvim_buf_is_loaded(buf) then return nil, "could not load " .. path end
  pcall(registry().call, "fn.reconcile_buf", buf)
  local count = vim.api.nvim_buf_line_count(buf)
  local sep = ({ dos = "\r\n", mac = "\r" })[vim.bo[buf].fileformat] or "\n"
  local least = vim.api.nvim_buf_get_offset(buf, count) + count * (#sep - 1) - #sep
  if least > cap then return nil, "buffer exceeds " .. limit_text(cap) end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if count == 1 and lines[1] == "" and vim.api.nvim_buf_call(buf, function() return vim.fn.wordcount().bytes end) == 0 then
    return ""
  end
  local data = table.concat(lines, sep)
  if vim.bo[buf].eol or (vim.bo[buf].fixeol and not vim.bo[buf].binary) then data = data .. sep end
  if #data > cap then return nil, "buffer exceeds " .. limit_text(cap) end
  return data
end

local supported = {
  type = true, properties = true, required = true, items = true, enum = true, const = true,
  additionalProperties = true, minLength = true, maxLength = true, minimum = true, maximum = true,
  minItems = true, maxItems = true, uniqueItems = true, anyOf = true, oneOf = true,
  description = true, title = true, default = true, examples = true, format = true,
}

local dict_mt = getmetatable(vim.empty_dict())
local function is_list(v) return type(v) == "table" and getmetatable(v) ~= dict_mt and (next(v) == nil or vim.islist(v)) end
local function is_object(v)
  return type(v) == "table" and (getmetatable(v) == dict_mt or (next(v) ~= nil and not vim.islist(v)))
end

local type_checks = {
  string = function(v) return type(v) == "string" end,
  number = function(v) return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge end,
  integer = function(v) return type(v) == "number" and v == math.floor(v) and v ~= math.huge and v ~= -math.huge end,
  boolean = function(v) return type(v) == "boolean" end,
  null = function(v) return v == vim.NIL end,
  array = is_list,
  object = is_object,
}

local function validate(schema, value, path)
  if type(schema) == "boolean" then
    if schema then return true end
    return false, path .. " is not allowed"
  end
  if type(schema) ~= "table" then return nil, "unsupported schema at " .. path end
  for key in pairs(schema) do
    if not supported[key] then return nil, "unsupported schema keyword " .. tostring(key) .. " at " .. path end
  end
  if schema.type ~= nil then
    local types = type(schema.type) == "table" and schema.type or { schema.type }
    if #types == 0 then return nil, "malformed schema type at " .. path end
    local matched = false
    for _, t in ipairs(types) do
      local check = type_checks[t]
      if not check then return nil, "unsupported schema type " .. tostring(t) .. " at " .. path end
      if check(value) then matched = true end
    end
    if not matched then return false, path .. " must be " .. table.concat(types, " or ") end
  end
  if schema.enum ~= nil then
    local found = false
    for _, candidate in ipairs(schema.enum) do
      if vim.deep_equal(candidate, value) then found = true break end
    end
    if not found then return false, path .. " is not one of the allowed values" end
  end
  if schema.const ~= nil and not vim.deep_equal(schema.const, value) then return false, path .. " must equal its constant" end
  if type(value) == "string" and (schema.minLength or schema.maxLength) then
    local len = select(2, value:gsub("[^\128-\191]", ""))
    if schema.minLength and len < schema.minLength then return false, path .. " is too short" end
    if schema.maxLength and len > schema.maxLength then return false, path .. " is too long" end
  end
  if type(value) == "number" then
    if schema.minimum and value < schema.minimum then return false, path .. " is below its minimum" end
    if schema.maximum and value > schema.maximum then return false, path .. " is above its maximum" end
  end
  if is_list(value) and (schema.items or schema.minItems or schema.maxItems or schema.uniqueItems) then
    if schema.minItems and #value < schema.minItems then return false, path .. " has too few items" end
    if schema.maxItems and #value > schema.maxItems then return false, path .. " has too many items" end
    for i, item in ipairs(value) do
      if schema.items ~= nil then
        local ok, why = validate(schema.items, item, path .. "[" .. i .. "]")
        if not ok then return ok, why end
      end
      if schema.uniqueItems then
        for j = 1, i - 1 do
          if vim.deep_equal(value[j], item) then return false, path .. " has duplicate items" end
        end
      end
    end
  end
  if is_object(value) and (schema.properties or schema.required or schema.additionalProperties ~= nil) then
    local props = schema.properties or {}
    for _, key in ipairs(schema.required or {}) do
      if value[key] == nil then return false, path .. "." .. key .. " is required" end
    end
    for key, item in pairs(value) do
      local sub = props[key]
      local name = sub ~= nil and tostring(key) or "<undeclared property>"
      if sub == nil then sub = schema.additionalProperties end
      if sub ~= nil then
        local ok, why = validate(sub, item, path .. "." .. name)
        if not ok then return ok, why end
      end
    end
  end
  for _, combinator in ipairs({ "anyOf", "oneOf" }) do
    local alternatives = schema[combinator]
    if alternatives ~= nil and (type(alternatives) ~= "table" or #alternatives == 0) then
      return nil, "malformed schema " .. combinator .. " at " .. path
    end
    if alternatives ~= nil then
      local matches = 0
      for _, sub in ipairs(alternatives) do
        local ok, why = validate(sub, value, path)
        if ok == nil then return nil, why end
        if ok then matches = matches + 1 end
      end
      if matches == 0 or (combinator == "oneOf" and matches > 1) then
        return false, path .. " does not match " .. combinator
      end
    end
  end
  return true
end

M.validate = validate

local wrappers = { capture = true, pipe = true }

local function advertised(name, bufnr)
  local reg = registry()
  local filter, depth, parent
  pcall(function() filter = vim.b[bufnr].straps_tool_filter end)
  pcall(function() depth = vim.b[bufnr].straps_spawn_depth end)
  pcall(function() parent = vim.b[bufnr].straps_parent end)
  if type(filter) == "table" and #filter > 0 and not vim.tbl_contains(filter, name) then return false end
  if name == "spawn" or name == "spawn_wait" or name == "fanout" then
    local grants = reg.granted(bufnr)
    local max_depth = reg.try_call("fn.spawn_depth_limit") or 1
    if (depth or 0) >= max_depth or (grants["spawn:gated"] == true and not grants["cap:spawn"]) then return false end
  end
  if name == "ask_user" and parent ~= nil then return false end
  return true
end

local function check_tool_name(name, what, bufnr)
  if type(name) ~= "string" or not name:match("^[%w_%-]+$") then return nil, what .. " must be a tool name" end
  if wrappers[name] then return nil, what .. " cannot be capture or pipe" end
  if not registry().get("tool." .. name) or not advertised(name, bufnr) then
    return nil, "no tool named " .. name .. " is offered to this session"
  end
  return true
end

local assessment, strict_observation = {}, {}

local function call_tool(name, args, ctx, review, private, exact, strict)
  local inner = isolated(ctx)
  local run, discard, refusal = gate(name, args, inner, review, private)
  if not run then return nil, discard, false, refusal end
  if cancelled(ctx) then
    discard()
    return nil, "cancelled before " .. name .. " ran"
  end
  if exact then
    local current, why = exact()
    if not current then
      discard()
      return nil, why
    end
    inner[assessment] = exact
    inner[strict_observation] = strict
  end
  local ran, ok, raw = pcall(run, inner)
  if not ran then return nil, name .. " raised", true end
  if ok and type(raw) == "table" then raw = vim.json.encode(raw) end
  if ok and raw == nil then raw = "ok" end
  local result, still_ok, withheld = post(name, args, tostring(raw), ok, inner)
  if withheld then return nil, name .. ": result withheld by a guard", true end
  if not still_ok then return nil, name .. " failed", true, result end
  if exact and result ~= raw then return nil, name .. ": guard changed the result", true end
  return result
end

local function produce(input, ctx, s, cap, kinds)
  local data, label
  local sources = 0
  for _, key in ipairs(kinds) do
    if input[key] ~= nil then sources = sources + 1 end
  end
  if sources > 1 then return nil, "give at most one of " .. table.concat(kinds, ", ") end
  if input.from ~= nil and not vim.tbl_contains(kinds, "from") then return nil, "from is not accepted here" end
  if input.tool ~= nil and not vim.tbl_contains(kinds, "tool") then return nil, "tool is not accepted here" end
  if input.from ~= nil then
    data, label = lookup(ctx.bufnr, input.from)
    if not data then return nil, label end
  elseif input.buffer ~= nil then
    if type(input.buffer) ~= "string" or input.buffer == "" then return nil, "buffer must be a path" end
    local args = { path = input.buffer }
    if not registry().is_default("tool.read_file") then
      return nil, "buffer needs the default read_file; this session resolves a redefined read_file"
    end
    local run, discard = gate("read_file", args, isolated(ctx))
    if not run then return nil, discard end
    discard()
    if cancelled(ctx) then return nil, "cancelled" end
    local why
    data, why = M.read_buffer(input.buffer, cap)
    if not data then return nil, "buffer: " .. why end
    local kept, ok = post("read_file", args, data, true, isolated(ctx))
    if not ok then return nil, "read_file: content withheld by a guard" end
    data, label = kept, input.buffer
  elseif input.tool ~= nil then
    local ok, why = check_tool_name(input.tool, "tool", ctx.bufnr)
    if not ok then return nil, why end
    local args = input.args or {}
    if type(args) ~= "table" then return nil, "args must be an object" end
    local result, err, _, detail = call_tool(input.tool, vim.deepcopy(args), ctx)
    if not result then return nil, err, detail and { error = detail } end
    if #result > cap then return nil, input.tool .. " result exceeds " .. limit_text(cap) end
    return { streams = { result = result }, label = input.tool }
  end

  if input.command == nil then
    if not data then return nil, "give a source: " .. table.concat(kinds, ", ") .. " or command" end
    return { streams = { [input.buffer and "content" or "stdout"] = data }, label = label }
  end
  if type(input.command) ~= "string" or input.command == "" then return nil, "command must be a non-empty string" end
  if not registry().is_default("tool.bash") then
    return nil, "command needs the default bash; this session resolves a redefined bash"
  end
  local timeout_ms = M.limits.timeout_ms
  local args = { command = input.command }
  if input.timeout_ms ~= nil then
    timeout_ms = input.timeout_ms
    if type(timeout_ms) ~= "number" or timeout_ms < 1 or timeout_ms ~= math.floor(timeout_ms) or timeout_ms == math.huge then
      return nil, "timeout_ms must be a positive integer"
    end
    args.timeout_ms = timeout_ms
  end
  if data then args.stdin = data end
  local review
  if data then
    review = { { "command", input.command }, { ("stdin (%d bytes from %s)"):format(#data, label), data } }
  end
  local strict = rawget(ctx, strict_observation)
  if strict and not strict(args.command, args.timeout_ms) then return nil, "assessment command or timeout changed" end
  local stamp = policy_stamp("bash")
  local run, discard, refusal = gate("bash", args, isolated(ctx), review, data ~= nil)
  if not run then return nil, discard, refusal and { error = refusal } end
  discard()
  if cancelled(ctx) then return nil, "cancelled before the command started" end
  local function check()
    if cancelled(ctx) then return false, "cancelled before the command started" end
    if policy_stamp("bash") ~= stamp then return false, "permission policy changed before the command started" end
    if strict and not strict(args.command, args.timeout_ms) then return false, "assessment command or timeout changed" end
    local current = rawget(ctx, assessment)
    if current then return current() end
    return true
  end
  local ok_run, r = pcall(M.run_command, input.command, data, ctx,
    { cap = cap, timeout_ms = timeout_ms, tool = "pipe", check = check, strict = strict ~= nil })
  if not ok_run then return nil, "command: " .. tostring(r) end
  if r.stale then return nil, r.stale end
  if cancelled(ctx) then return nil, "cancelled; output discarded" end
  if r.spawn_error then return nil, "command could not start" end
  if strict and r.read_error then return nil, "command stream read failed; output discarded" end
  if r.overflow then return nil, "command output exceeded " .. limit_text(cap) .. "; output discarded" end
  if r.timed_out then return nil, ("command exceeded its timeout of %d ms; output discarded"):format(timeout_ms) end
  local stdout, out_ok = post("bash", args, r.stdout, true, isolated(ctx))
  local stderr, err_ok = post("bash", args, r.stderr, true, isolated(ctx))
  if not (out_ok and err_ok) then return nil, "bash: output withheld by a guard" end
  if strict and (stdout ~= r.stdout or stderr ~= r.stderr) then return nil, "bash: guard changed command output" end
  local result = {
    streams = { stdout = stdout, stderr = stderr },
    code = r.code,
    signal = r.signal,
    label = label and (label .. " | command") or "command",
  }
  if r.code ~= 0 then
    return nil, ("command exited %s"):format(tostring(r.code)), { stderr = stderr, stdout = stdout }, result
  end
  return result
end

local function reserve(s)
  local room = M.limits.session_bytes - s.used - s.reserved
  local cap = math.min(M.limits.capture_bytes, room)
  if cap <= 0 then return nil end
  s.reserved = s.reserved + cap
  return cap
end

local function keep_diagnostic(s, streams)
  local id = publish(s, "pipe", streams, { ephemeral = true })
  if not id then return "" end
  local parts = {}
  for name, data in pairs(streams) do
    parts[#parts + 1] = ("%s/%s (%d bytes)"):format(id, name, #data)
  end
  table.sort(parts)
  return "; diagnostics kept as " .. table.concat(parts, ", ")
end

local function receipt(id, produced)
  local out = { handle = id }
  if produced.code ~= nil then out.exit = produced.code end
  for name, data in pairs(produced.streams) do out[name .. "_bytes"] = #data end
  return out
end

local function guard_session(ctx, tool)
  if type(ctx) ~= "table" or type(ctx.bufnr) ~= "number" or ctx.bufnr <= 0 then
    error(tool .. ": requires a session", 0)
  end
end

function M.assessment_guard(ctx, check_source, assess_source, validate)
  guard_session(ctx, "assess_check")
  local reg, buf, cancel = registry(), ctx.bufnr, ctx.cancelled
  local sources = { collab_goal_check = check_source, collab_goal_assess = assess_source }
  local names = { "collab_goal_assess", "collab_goal_check", "bash" }
  local stamps = {}
  local function policy_current()
    if ctx.bufnr ~= buf or ctx.cancelled ~= cancel or not vim.api.nvim_buf_is_loaded(buf) then
      return false, "assessment session changed"
    end
    if cancelled(ctx) then return false, "assessment cancelled" end
    if reg.scope_parent(buf) or vim.b[buf].straps_parent ~= nil or reg.granted(buf)["spawn:gated"] then
      return false, "assessment requires a parentless session"
    end
    for _, name in ipairs(names) do
      if not advertised(name, buf) then return false, "session does not offer " .. name end
      local full = "tool." .. name
      if not reg.is_default(full) then return false, "assessment requires the default " .. name end
      if name ~= "bash" then
        local entry = reg.get(full)
        local capability = name == "collab_goal_check" and "exec" or "net"
        if entry.source ~= sources[name] or entry.capability ~= capability then return false, "unexpected definition of " .. name end
      end
      if policy_stamp(name) ~= stamps[name] then return false, "assessment permission policy changed" end
    end
    return true
  end
  local function current()
    local valid, why = policy_current()
    if not valid then return false, why end
    valid, why = validate()
    if valid ~= true then return false, why end
    return policy_current()
  end
  local previous = reg.set_active_scope(buf)
  for _, name in ipairs(names) do stamps[name] = policy_stamp(name) end
  reg.set_active_scope(previous)
  return function()
    local saved = reg.set_active_scope(buf)
    local ok, valid, why = pcall(current)
    reg.set_active_scope(saved)
    if not ok then return false, "assessment validation failed" end
    if valid ~= true then return false, type(why) == "string" and why or "assessment validation failed" end
    return true
  end
end

function M.assess_check(input, ctx, check_source, assess_source, validate, expected)
  local strict
  if expected then
    local command, timeout_ms = expected.command, expected.timeout_ms
    strict = function(cmd, timeout) return cmd == command and timeout == timeout_ms end
  end
  local current = M.assessment_guard(ctx, check_source, assess_source, validate)
  local valid, why = current()
  if not valid then error(why, 0) end
  local reg = registry()
  local previous = reg.set_active_scope(ctx.bufnr)
  local ok, packet, reason = pcall(call_tool, "collab_goal_check", input, ctx, nil, true, current, strict)
  reg.set_active_scope(previous)
  if not ok then error("collab_goal_check raised", 0) end
  valid, why = current()
  if not valid then error(why, 0) end
  if not packet then error(reason, 0) end
  return packet
end
function M.observe_command(input, ctx)
  guard_session(ctx, "observe_command")
  if type(input) ~= "table" then error("observe_command: expected a table", 0) end
  for key in pairs(input) do
    if key ~= "command" and key ~= "timeout_ms" then error("observe_command: expected command and optional timeout_ms", 0) end
  end
  local command = input.command
  if type(command) ~= "string" or command == "" or command:find("\0", 1, true) then
    error("observe_command: command must be a non-empty string without NUL bytes", 0)
  end
  if not advertised("bash", ctx.bufnr) then error("observe_command: session does not offer bash", 0) end
  local args = { command = command, timeout_ms = input.timeout_ms }
  local cap = M.limits.capture_bytes
  local reg = registry()
  local previous = reg.set_active_scope(ctx.bufnr)
  local ok, result, why, _, failed = pcall(produce, args, ctx, nil, cap, {})
  reg.set_active_scope(previous)
  if not ok then error(result, 0) end
  result = result or failed
  if not result then error("observe_command: " .. why, 0) end
  if cancelled(ctx) then error("observe_command: cancelled; output discarded", 0) end
  if result.signal and result.signal ~= 0 then error("observe_command: signal " .. result.signal .. " killed bash", 0) end
  local streams = result.streams
  if #streams.stdout + #streams.stderr > cap then error("observe_command: guarded output exceeded " .. limit_text(cap), 0) end
  return { command = command, exit = result.code, stdout = streams.stdout, stderr = streams.stderr }
end

function M.capture(input, ctx)
  guard_session(ctx, "capture")
  local s = store(ctx.bufnr)
  if input.release ~= nil then
    if input.release == "all" then
      for id in pairs(s.handles) do drop(s, id) end
      return { released = "all" }
    end
    if not drop(s, input.release) then error("capture: no capture " .. tostring(input.release) .. " in this session", 0) end
    return { released = input.release }
  end
  local name = input.name or "capture"
  if type(name) ~= "string" or not name:match("^[%w_%-%.]+$") then error("capture: name must match [A-Za-z0-9_.-]+", 0) end
  if name == "pipe" then error("capture: the name pipe is reserved for pipe results and diagnostics", 0) end
  if input.from ~= nil then error("capture: from is not accepted; pipe reads handles", 0) end
  local given = 0
  for _, key in ipairs({ "command", "buffer", "tool" }) do
    if input[key] ~= nil then given = given + 1 end
  end
  if given ~= 1 then error("capture: give exactly one of command, buffer and tool", 0) end
  if s.count >= M.limits.handles then
    error(("capture: capture limit reached (%d handles); release one with capture{release=...}"):format(M.limits.handles), 0)
  end
  local cap = reserve(s)
  if not cap then error("capture: session capture quota is full; release a capture first", 0) end
  local ok, produced, why, diag, failed = pcall(produce, input, ctx, s, cap, { "buffer", "tool" })
  s.reserved = s.reserved - cap
  if not ok then error("capture: " .. tostring(produced), 0) end
  if not produced and input.allow_failure and failed then produced = failed end
  if not produced then
    error("capture: " .. tostring(why) .. (diag and keep_diagnostic(s, diag) or ""), 0)
  end
  if cancelled(ctx) then error("capture: cancelled; nothing kept", 0) end
  local id, err = publish(s, name, produced.streams, { source = produced.label })
  if not id then error("capture: " .. err, 0) end
  return receipt(id, produced)
end

function M.pipe(input, ctx)
  guard_session(ctx, "pipe")
  local s = store(ctx.bufnr)
  local ok_name, why_name = check_tool_name(input.to, "to", ctx.bufnr)
  if not ok_name then error("pipe: " .. why_name, 0) end
  if input.field == nil and input.args ~= nil then error("pipe: args needs field; without field the piped object is the whole input", 0) end
  local cap, reserved = M.limits.capture_bytes, 0
  if input.command ~= nil or input.buffer ~= nil then
    cap = reserve(s)
    if not cap then error("pipe: session capture quota is full; release a capture first", 0) end
    reserved = cap
  end
  local ok, produced, why, diag = pcall(produce, input, ctx, s, cap, { "from", "buffer" })
  s.reserved = s.reserved - reserved
  if not ok then error("pipe: " .. tostring(produced), 0) end
  if not produced then
    error("pipe: " .. tostring(why) .. (diag and keep_diagnostic(s, diag) or ""), 0)
  end
  local payload = produced.streams.stdout or produced.streams.content or produced.streams.result or ""
  local source = produced.label or "source"

  local entry = registry().get("tool." .. input.to)
  local schema = entry and entry.input_schema or { type = "object" }
  local args
  if input.field ~= nil then
    local props = type(schema) == "table" and schema.properties or nil
    local field_schema = type(props) == "table" and props[input.field] or nil
    local types = field_schema and (type(field_schema.type) == "table" and field_schema.type or { field_schema.type }) or {}
    if not vim.tbl_contains(types, "string") then
      error("pipe: " .. input.to .. " declares no string field " .. tostring(input.field), 0)
    end
    args = vim.deepcopy(input.args or {})
    if type(args) ~= "table" then error("pipe: args must be an object", 0) end
    if args[input.field] ~= nil then error("pipe: args already sets " .. input.field, 0) end
    args[input.field] = payload
  else
    local dok, decoded = pcall(vim.json.decode, payload)
    if not dok or not is_object(decoded) then
      error("pipe: " .. source .. " output is not a JSON object; pass field= to send it as text" ..
        keep_diagnostic(s, { output = payload }), 0)
    end
    args = decoded
  end
  local checked, valid, problem = pcall(validate, schema, args, "args")
  if not checked then valid, problem = nil, "malformed schema" end
  if valid == nil then error("pipe: cannot validate " .. input.to .. " input: " .. problem, 0) end
  if not valid then error("pipe: " .. input.to .. " input invalid: " .. problem, 0) end
  if cancelled(ctx) then error("pipe: cancelled before " .. input.to .. " ran", 0) end

  local review
  if clipped(args) then
    review = {}
    local keys = vim.tbl_keys(args)
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    for _, key in ipairs(keys) do
      local v = args[key]
      review[#review + 1] = { tostring(key), type(v) == "string" and v or vim.json.encode(v) }
    end
  end
  local result, err, ran, detail = call_tool(input.to, args, ctx, review, true)
  if not result then
    local note = ran and ("; " .. input.to .. " started, so its effects may have happened") or ""
    if detail then note = note .. keep_diagnostic(s, { error = detail }) end
    error("pipe: " .. err .. note, 0)
  end
  local id = publish(s, "pipe", { result = result }, { ephemeral = true })
  return { delivered = true, to = input.to, input_bytes = #payload, result = id and (id .. "/result") or vim.NIL }
end

return M
