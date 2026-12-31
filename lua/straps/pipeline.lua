local handles = require("straps.handles")
local schemas = require("straps.schema")

local M = { strict_observation = true, observe_command_on_confirm = true, limits = handles.limits, usage = handles.usage, validate = schemas.validate }

local function registry() return require("straps.registry") end

local function cancelled(ctx) return ctx.cancelled and ctx.cancelled() end

local function isolated(ctx)
  return setmetatable({ emit = function() end, batch_preview = false }, { __index = ctx })
end

local function confirm(name, input, c, on_confirm)
  if on_confirm then on_confirm(true) end
  local ok, allowed, reason, source = pcall(registry().call, "hook.confirm", name, input, c)
  if not ok then
    if on_confirm then pcall(on_confirm, false) end
    error(allowed, 0)
  end
  if on_confirm then on_confirm(false) end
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

local function gate(name, input, ctx, review, private, on_confirm)
  local close, forget
  if review and may_prompt(name, input, ctx) then
    local why
    close, why = M.open_view(name, review)
    if not close then return nil, name .. ": cannot show the full arguments for review (" .. tostring(why) .. ")" end
    forget = ctx.on_cancel and ctx.on_cancel(close, true)
  end
  local asked = on_confirm and function(tool, given, c) return confirm(tool, given, c, on_confirm) end or confirm
  local ok, allowed, why, run, discard = pcall(registry().gate_tool, name, input, ctx, { confirm = asked })
  if forget then forget() end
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

local function post(name, input, result, ok, ctx, omit_failure)
  local out, still_ok, withheld = registry().after_guards(name, input, tostring(result), ok, ctx, omit_failure)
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
  local overflow, read_error = false, nil
  local release = registry().try_call("fn.subprocess_acquire", ctx, { tool = opts.tool, bufnr = ctx.bufnr, cmd = cmd })
    or function() end
  if opts.check and not opts.strict then
    local ok, current, why = pcall(opts.check)
    if not ok or not current then
      release()
      return { stale = ok and why or "command validation failed" }
    end
  end
  local run = require("straps.process_group").command(ctx, timeout_ms, release)
  local eof = {}
  local function take(dst, failure, chunk)
    if opts.strict then
      if failure or eof[dst] then read_error = true end
      if chunk == nil then eof[dst] = true end
    end
    if run.finished or not chunk or chunk == "" or overflow then return end
    if total + #chunk > cap then
      overflow = true
      run.kill()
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
    run.start({ bash, "-lc", cmd }, {
      cwd = cwd,
      stdin = stdin or false,
      stdout = function(failure, chunk) take(out, failure, chunk) end,
      stderr = function(failure, chunk) take(err, failure, chunk) end,
    }, resolve)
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
    timed_out = res.timed_out or false,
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

local wrappers = { capture = true, pipe = true, tee = true, peek = true, handles = true, diff = true }

local function advertised(name, bufnr)
  local reg = registry()
  local filter, depth
  pcall(function() filter = vim.b[bufnr].straps_tool_filter end)
  pcall(function() depth = vim.b[bufnr].straps_spawn_depth end)
  if type(filter) == "table" and #filter > 0 and not vim.tbl_contains(filter, name) then return false end
  if name == "spawn" or name == "spawn_wait" or name == "fanout" then
    local grants = reg.granted(bufnr)
    local max_depth = reg.try_call("fn.spawn_depth_limit") or 1
    if (depth or 0) >= max_depth or (grants["spawn:gated"] == true and not grants["cap:spawn"]) then return false end
  end
  return reg.child_can_call(bufnr, name)
end

local direct_only = { context_retrieve = true, ask_user = true, ask_app = true }

local function check_tool_name(name, what, bufnr)
  if type(name) ~= "string" or not name:match("^[%w_%-]+$") then return nil, what .. " must be a tool name" end
  if wrappers[name] then return nil, what .. " cannot be capture, pipe, tee, peek, handles or diff" end
  if direct_only[name] or require("straps.layers.images").direct_only(name) then
    return nil, what .. " cannot be " .. name .. "; call it directly"
  end
  if not registry().get("tool." .. name) or not advertised(name, bufnr) then
    return nil, "no tool named " .. name .. " is offered to this session"
  end
  return true
end

M.check_tool_name = check_tool_name

local assessment, strict_observation = {}, {}

local function call_tool(name, args, ctx, review, private, exact, strict, progress)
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
  if progress and progress.before_run then
    local ok, ready, why = pcall(progress.before_run)
    if not ok or not ready or cancelled(ctx) then
      discard()
      if not ok then return nil, tostring(ready) end
      return nil, why or "cancelled before " .. name .. " ran"
    end
  end
  if progress then progress.started = true end
  local ran, ok, raw, _, _, entered = pcall(run, inner)
  if not ran then return nil, name .. " raised", true end
  if ok and type(raw) == "table" then raw = vim.json.encode(raw) end
  if ok and raw == nil then raw = "ok" end
  local result, still_ok, withheld = post(name, args, tostring(raw), ok, inner, progress and progress.check)
  if withheld then
    if progress and progress.check then return nil, result, entered == true end
    return nil, name .. ": result withheld by a guard", true
  end
  if not still_ok then return nil, name .. " failed", entered == true, result end
  if exact and result ~= raw then return nil, name .. ": guard changed the result", true end
  return result
end

function M.run_check(name, args, ctx, before_run)
  if cancelled(ctx) then return "not run", "parent run cancelled" end
  local progress = { check = true, before_run = before_run }
  local ok, result, reason, entered, detail = pcall(call_tool, name, args, ctx, nil, nil, nil, nil, progress)
  if cancelled(ctx) then return "not run", "parent run cancelled" end
  if not ok then return progress.started and "failed" or "not run", tostring(result) end
  if result then return "passed", result end
  return entered and "failed" or "not run", detail or reason
end

local function timeout_problem(timeout_ms)
  if type(timeout_ms) ~= "number" or timeout_ms < 1 or timeout_ms ~= math.floor(timeout_ms) or timeout_ms == math.huge then
    return "timeout_ms must be a positive integer"
  end
end

local function produce(input, ctx, cap, kinds, opts)
  opts = opts or {}
  local data, label
  local sources = 0
  for _, key in ipairs(kinds) do
    if input[key] ~= nil then sources = sources + 1 end
  end
  if sources > 1 then return nil, "give at most one of " .. table.concat(kinds, ", ") end
  if input.from ~= nil and not vim.tbl_contains(kinds, "from") then return nil, "from is not accepted here" end
  if input.tool ~= nil and not vim.tbl_contains(kinds, "tool") then return nil, "tool is not accepted here" end
  if input.from ~= nil then
    data, label = handles.lookup(ctx.bufnr, input.from)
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
    local result, err, entered, detail = call_tool(input.tool, vim.deepcopy(args), ctx, nil, nil, nil, nil, opts.progress)
    if not result and opts.capture_failure and entered then result = detail end
    if not result then return nil, err, detail and { error = detail } end
    if #result > cap then return nil, input.tool .. " result exceeds " .. limit_text(cap) end
    return { streams = { result = result }, label = input.tool, origin = input.tool .. " result" }
  end

  if input.command == nil then
    if not data then return nil, "give a source: " .. table.concat(kinds, ", ") .. " or command" end
    return { streams = { [input.buffer and "content" or "stdout"] = data }, label = label, origin = label }
  end
  if type(input.command) ~= "string" or input.command == "" then return nil, "command must be a non-empty string" end
  if not registry().is_default("tool.bash") then
    return nil, "command needs the default bash; this session resolves a redefined bash"
  end
  local timeout_ms = M.limits.timeout_ms
  local args = { command = input.command }
  if input.timeout_ms ~= nil then
    timeout_ms = input.timeout_ms
    local problem = timeout_problem(timeout_ms)
    if problem then return nil, problem end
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
  local run, discard, refusal = gate("bash", args, isolated(ctx), review, data ~= nil, opts.on_confirm)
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
  if r.timed_out and not opts.partial then return nil, ("command exceeded its timeout of %d ms; output discarded"):format(timeout_ms) end
  local stdout, out_ok = post("bash", args, r.stdout, true, isolated(ctx))
  local stderr, err_ok = post("bash", args, r.stderr, true, isolated(ctx))
  if not (out_ok and err_ok) then return nil, "bash: output withheld by a guard" end
  if strict and (stdout ~= r.stdout or stderr ~= r.stderr) then return nil, "bash: guard changed command output" end
  local result = {
    streams = { stdout = stdout, stderr = stderr },
    code = r.code,
    signal = r.signal,
    label = label and (label .. " | command") or "command",
    origin = input.command,
  }
  if r.timed_out then
    result.code, result.signal, result.timed_out = nil, nil, true
    return result
  end
  if r.code ~= 0 then
    return nil, ("command exited %s"):format(tostring(r.code)), { stderr = stderr, stdout = stdout }, result
  end
  return result
end

function M.gated_buffer(path, ctx)
  local result, why = produce({ buffer = path }, ctx, M.limits.capture_bytes, { "buffer" })
  if not result then return nil, why end
  return result.streams.content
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

function M.observe_command(input, ctx, on_confirm)
  guard_session(ctx, "observe_command")
  if type(input) ~= "table" then error("observe_command: expected a table", 0) end
  if on_confirm ~= nil and type(on_confirm) ~= "function" then error("observe_command: on_confirm must be a function", 0) end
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
  local ok, result, why, _, failed = pcall(produce, args, ctx, cap, {}, { on_confirm = on_confirm })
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
  local s = handles.store(ctx.bufnr)
  if input.release ~= nil then return handles.release(s, input.release, "capture") end
  local name = handles.handle_name(input, "capture")
  if input.from ~= nil then error("capture: from is not accepted; pipe reads handles", 0) end
  local given = 0
  for _, key in ipairs({ "command", "buffer", "tool" }) do
    if input[key] ~= nil then given = given + 1 end
  end
  if given ~= 1 then error("capture: give exactly one of command, buffer and tool", 0) end
  if s.count >= M.limits.handles then
    error("capture: " .. handles.limit_reached("capture"), 0)
  end
  local cap, free = handles.reserve(s, ctx)
  if not cap then error("capture: session capture quota is full; release a capture first", 0) end
  local ok, produced, why, diag, failed = pcall(produce, input, ctx, cap, { "buffer", "tool" }, { capture_failure = input.allow_failure == true })
  free()
  if not ok then error("capture: " .. tostring(produced), 0) end
  if not produced and input.allow_failure and failed then produced = failed end
  if not produced then
    error("capture: " .. tostring(why) .. (diag and handles.keep_diagnostic(s, diag, "capture") or ""), 0)
  end
  if cancelled(ctx) then error("capture: cancelled; nothing kept", 0) end
  local id, err = handles.publish(s, name, produced.streams, { source = produced.origin })
  if not id then error("capture: " .. err, 0) end
  return receipt(id, produced)
end

local function tool_schema(name)
  local entry = registry().get("tool." .. name)
  return entry and entry.input_schema or { type = "object" }
end

local function field_problem(dest, schema)
  local props = type(schema) == "table" and schema.properties or nil
  local field_schema = type(props) == "table" and props[dest.field] or nil
  local types = field_schema and (type(field_schema.type) == "table" and field_schema.type or { field_schema.type }) or {}
  if not vim.tbl_contains(types, "string") then return dest.to .. " declares no string field " .. tostring(dest.field) end
  if dest.args == nil then return nil end
  if type(dest.args) ~= "table" then return "args must be an object" end
  if dest.args[dest.field] ~= nil then return "args already sets " .. dest.field end
end

local function build_input(dest, payload, source)
  local schema = tool_schema(dest.to)
  local args
  if dest.field ~= nil then
    local problem = field_problem(dest, schema)
    if problem then return nil, problem end
    args = vim.deepcopy(dest.args or {})
    args[dest.field] = payload
  else
    local ok, decoded = pcall(vim.json.decode, payload)
    if not ok or not schemas.is_object(decoded) then
      return nil, source .. " output is not a JSON object; pass field= to send it as text", { output = payload }
    end
    args = decoded
  end
  local checked, valid, problem = pcall(schemas.validate, schema, args, "args")
  if not checked then valid, problem = nil, "malformed schema" end
  if valid == nil then return nil, "cannot validate " .. dest.to .. " input: " .. problem end
  if not valid then return nil, dest.to .. " input invalid: " .. problem end
  return args
end

local function review_sections(args)
  if not clipped(args) then return nil end
  local sections = {}
  local keys = vim.tbl_keys(args)
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  for _, key in ipairs(keys) do
    local v = args[key]
    sections[#sections + 1] = { tostring(key), type(v) == "string" and v or vim.json.encode(v) }
  end
  return sections
end

local function effects_note(tool) return "; " .. tool .. " started, so its effects may have happened" end

function M.pipe(input, ctx)
  guard_session(ctx, "pipe")
  local s = handles.store(ctx.bufnr)
  local ok_name, why_name = check_tool_name(input.to, "to", ctx.bufnr)
  if not ok_name then error("pipe: " .. why_name, 0) end
  if input.field == nil and input.args ~= nil then error("pipe: args needs field; without field the piped object is the whole input", 0) end
  local cap, free = M.limits.capture_bytes, nil
  if input.command ~= nil or input.buffer ~= nil then
    cap, free = handles.reserve(s, ctx)
    if not cap then error("pipe: session capture quota is full; release a capture first", 0) end
  end
  local ok, produced, why, diag = pcall(produce, input, ctx, cap, { "from", "buffer" })
  if free then free() end
  if not ok then error("pipe: " .. tostring(produced), 0) end
  if not produced then
    error("pipe: " .. tostring(why) .. (diag and handles.keep_diagnostic(s, diag, "pipe") or ""), 0)
  end
  local payload = produced.streams.stdout or produced.streams.content or produced.streams.result or ""
  local args, problem, rejected = build_input(input, payload, produced.label or "source")
  if not args then error("pipe: " .. problem .. (rejected and handles.keep_diagnostic(s, rejected, "pipe") or ""), 0) end
  if cancelled(ctx) then error("pipe: cancelled before " .. input.to .. " ran", 0) end

  local result, err, ran, detail = call_tool(input.to, args, ctx, review_sections(args), true)
  if not result then
    local note = ran and effects_note(input.to) or ""
    if detail then note = note .. handles.keep_diagnostic(s, { error = detail }, "pipe") end
    error("pipe: " .. err .. note, 0)
  end
  local id = handles.publish(s, "pipe", { result = result }, { ephemeral = true, source = input.to .. " result" })
  return { delivered = true, to = input.to, input_bytes = #payload, result = id and (id .. "/result") or vim.NIL }
end

local function only_release(input, tool)
  for key in pairs(input) do
    if key ~= "release" then error(tool .. ": release takes no other parameter", 0) end
  end
end

local function check_source(tool, input, ctx)
  local function refuse(why) error(tool .. ": " .. why, 0) end
  local given = 0
  for _, key in ipairs({ "from", "buffer", "tool" }) do
    if input[key] ~= nil then given = given + 1 end
  end
  if given > 1 then refuse("give at most one of from, buffer and tool") end
  if given == 0 and input.command == nil then refuse("give a source: from, buffer, command or tool") end
  if input.command ~= nil and (type(input.command) ~= "string" or input.command == "") then refuse("command must be a non-empty string") end
  if input.tool ~= nil and input.command ~= nil then refuse("tool cannot be combined with command; use the handle as from in a second call") end
  if input.args ~= nil and input.tool == nil then refuse("args needs tool") end
  if input.args ~= nil and type(input.args) ~= "table" then refuse("args must be an object") end
  if input.buffer ~= nil and (type(input.buffer) ~= "string" or input.buffer == "") then refuse("buffer must be a path") end
  if input.timeout_ms ~= nil then
    local problem = timeout_problem(input.timeout_ms)
    if problem then refuse(problem) end
  end
  if input.tool ~= nil then
    if input.tool == "bash" then refuse("tool cannot be bash; use command") end
    local ok, why = check_tool_name(input.tool, "tool", ctx.bufnr)
    if not ok then refuse(why) end
  end
  if input.from ~= nil then
    local data, why, id, stream = handles.lookup(ctx.bufnr, input.from)
    if not data then refuse(why) end
    return { data = data, id = id, stream = stream }
  end
end

local function obtain(tool, input, ctx, s, name, from, may_evict)
  local transforms = input.command ~= nil
  local publishes = transforms or input.tool ~= nil or (input.buffer ~= nil and tool == "tee")
  local cap, free = M.limits.capture_bytes, nil
  if publishes then
    if s.count >= M.limits.handles then error(tool .. ": " .. handles.limit_reached(tool), 0) end
    cap, free = handles.reserve(s, ctx)
    if not cap then error(tool .. ": session capture quota is full; release a capture first", 0) end
  end
  local converted
  if from and s.handles[from.id].ephemeral and (may_evict or transforms) then
    converted = handles.convert(s, from.id, name)
    from.id = converted
  end
  if from and not transforms then
    return { handle = from.id, source = converted, streams = { [from.stream] = from.data }, payload = from.data, label = from.id .. "/" .. from.stream }
  end
  local source_note = converted and ("; the source is kept as " .. converted) or ""
  if from then input = vim.tbl_extend("force", input, { from = from.id .. "/" .. from.stream }) end
  local progress = {}
  local ok, produced, why, diag, failed = pcall(produce, input, ctx, cap, { "from", "buffer", "tool" }, { progress = progress, partial = true })
  if free then free() end
  if not ok then
    local text = progress.started and (input.tool .. " raised" .. effects_note(input.tool)) or tostring(produced)
    error(tool .. ": " .. text .. source_note, 0)
  end
  produced = produced or failed
  if not produced then
    error(tool .. ": " .. tostring(why) .. (diag and handles.keep_diagnostic(s, diag, tool) or "") .. source_note, 0)
  end
  if cancelled(ctx) then error(tool .. ": cancelled; nothing kept" .. source_note, 0) end
  local streams = produced.streams
  local out = { source = converted, streams = streams, exit = produced.code, timed_out = produced.timed_out, label = produced.label or "source" }
  out.payload = streams.stdout or streams.content or streams.result or ""
  if produced.signal and produced.signal ~= 0 then out.signal = produced.signal end
  if publishes then out.handle, out.unkept = handles.publish(s, name, streams, { source = produced.origin, tool = tool }) end
  return out
end

local function result_header(got)
  local header = { handle = got.handle or vim.NIL, unkept = got.unkept, source = got.source, exit = got.exit, signal = got.signal, timed_out = got.timed_out }
  for stream, data in pairs(got.streams) do header[stream .. "_bytes"] = #data end
  return header
end

local function text_budget(header)
  local config = require("straps").config or {}
  return math.max(0, require("straps.excerpt").budget(config.max_tool_result_bytes or 100000) - #header - 1)
end

local function two_streams(streams, budget, render)
  budget = math.max(0, budget - #"stdout:\n\nstderr:\n")
  local half = math.floor(budget / 2)
  local err = render(streams.stderr, half, "stderr")
  local out = render(streams.stdout, budget - #err, "stdout")
  if #out <= half then err = render(streams.stderr, budget - #out, "stderr") end
  return "stdout:\n" .. out .. "\nstderr:\n" .. err
end

local function check_destinations(to, bufnr)
  if to == nil then return {} end
  if not schemas.is_list(to) then error("tee: to must be a list", 0) end
  if #to > M.limits.destinations then error(("tee: to takes at most %d destinations"):format(M.limits.destinations), 0) end
  local out = {}
  for i, given in ipairs(to) do
    local what = ("to[%d]"):format(i)
    local dest
    if type(given) == "string" and given ~= "" then
      dest = { to = "write_file", field = "content", args = { path = given }, label = given }
    elseif schemas.is_object(given) then
      dest = { to = given.tool, field = given.field, args = given.args, label = given.tool }
      for key in pairs(given) do
        if key ~= "tool" and key ~= "field" and key ~= "args" then error(("tee: %s has the unknown key %s"):format(what, tostring(key)), 0) end
      end
    else
      error("tee: " .. what .. " must be a file path or an object with tool", 0)
    end
    local ok, why = check_tool_name(dest.to, what, bufnr)
    if not ok then error("tee: " .. why, 0) end
    if dest.field == nil and dest.args ~= nil then error("tee: " .. what .. ": args needs field", 0) end
    local problem = dest.field ~= nil and field_problem(dest, tool_schema(dest.to))
    if problem then error("tee: " .. what .. ": " .. problem, 0) end
    out[i] = dest
  end
  return out
end

local function deliver(dest, got, ctx, progress)
  local ok, why = check_tool_name(dest.to, "tool", ctx.bufnr)
  if not ok then return nil, why end
  local args, problem = build_input(dest, got.payload, got.label)
  if not args then return nil, problem end
  local result, err, _, detail = call_tool(dest.to, args, ctx, review_sections(args), true, nil, nil, progress)
  return result, err, detail
end

local function deliver_all(destinations, got, ctx, s)
  local entries, kept = {}, {}
  for i, dest in ipairs(destinations) do
    local entry = { to = dest.label, delivered = false, result = vim.NIL }
    entries[i] = entry
    if cancelled(ctx) then
      entry.error = "not run: cancelled"
    elseif got.timed_out then
      entry.error = "not run: the command timed out"
    else
      local progress = {}
      local ok, result, err, detail = pcall(deliver, dest, got, ctx, progress)
      entry.delivered = ok and result ~= nil
      if not entry.delivered then
        entry.error = (ok and err or dest.to .. " raised") .. (progress.started and effects_note(dest.to) or "")
      end
      kept[tostring(i)] = ok and (result or detail) or nil
    end
  end
  if next(kept) == nil then return entries end
  local id, why = handles.publish(s, "pipe", kept, { ephemeral = true, source = "tee destination results", tool = "tee" })
  if not id then return entries, why end
  for i, entry in ipairs(entries) do
    if kept[tostring(i)] then entry.result = id .. "/" .. i end
  end
  return entries
end

function M.tee(input, ctx)
  guard_session(ctx, "tee")
  local s = handles.store(ctx.bufnr)
  if input.release ~= nil then
    only_release(input, "tee")
    return handles.release(s, input.release, "tee")
  end
  local name = handles.handle_name(input, "tee")
  if input.show ~= nil and type(input.show) ~= "boolean" then error("tee: show must be a boolean", 0) end
  local destinations = check_destinations(input.to, ctx.bufnr)
  local from = check_source("tee", input, ctx)
  local got = obtain("tee", input, ctx, s, name, from, true)
  local entries, unkept = deliver_all(destinations, got, ctx, s)
  local header = result_header(got)
  header.outputs = #entries > 0 and entries or nil
  header.outputs_unkept = unkept
  local first = vim.json.encode(header)
  if input.show == false then return first end
  local excerpt = require("straps.excerpt")
  local budget, kept = text_budget(first), excerpt.kept(got.handle)
  if not got.streams.stderr or not got.streams.stdout then return first .. "\n" .. excerpt.clip(got.payload, budget, kept) end
  return first .. "\n" .. two_streams(got.streams, budget, function(data, room) return excerpt.clip(data, room, kept) end)
end

function M.peek(input, ctx)
  guard_session(ctx, "peek")
  local s = handles.store(ctx.bufnr)
  if input.release ~= nil then
    only_release(input, "peek")
    return handles.release(s, input.release, "peek")
  end
  local name = handles.handle_name(input, "peek")
  local excerpt = require("straps.excerpt")
  local selector, why = excerpt.selector(input)
  if not selector then error("peek: " .. why, 0) end
  local from = check_source("peek", input, ctx)
  local got = obtain("peek", input, ctx, s, name, from, false)
  local header = result_header(got)
  if got.payload ~= "" and got.payload:sub(-1) ~= "\n" then header.final_newline = false end
  local kept = got.handle and excerpt.kept(got.handle) or input.buffer and not input.command and "read_file reads the rest" or excerpt.kept()
  local budget = text_budget(vim.json.encode(header) .. (" "):rep(80))
  local function render(data, room, stream)
    local text, lines, selected = excerpt.select(data, selector, room, kept)
    header[stream .. "_lines"] = lines
    if selected == 0 and data ~= "" then return "[straps: no line selected]" end
    return text
  end
  local body
  if got.streams.stderr and got.streams.stdout then
    body = two_streams(got.streams, budget, render)
  else
    body = render(got.payload, budget, (next(got.streams)))
  end
  return vim.json.encode(header) .. "\n" .. body
end

local function check_operand(input, key, bufnr)
  local given = input[key]
  if type(given) == "string" then
    local data, label = handles.lookup(bufnr, given)
    if not data then error(("diff: %s: %s"):format(key, label), 0) end
    return { data = data, label = label }
  end
  local path = schemas.is_object(given) and given.buffer
  if type(path) ~= "string" or path == "" or next(given, (next(given))) ~= nil then
    error(("diff: %s must be a handle or {buffer = path}"):format(key), 0)
  end
  return { buffer = path, label = path }
end

local function check_size(key, data)
  local bytes, lines = M.limits.diff_bytes, M.limits.diff_lines
  if #data > bytes then error(("diff: %s has %d bytes; the limit is %d"):format(key, #data, bytes), 0) end
  local count = select(2, data:gsub("\n", ""))
  if count > lines then error(("diff: %s has %d lines; the limit is %d"):format(key, count, lines), 0) end
end

local diff_running = false

local function diff_in_worker(a, b, context, ctx)
  return ctx.await(function(resolve)
    if ctx.on_cancel then ctx.on_cancel(function() resolve(nil) end) end
    local work = vim.uv.new_work(function(old, new, lines)
      local ok, out = pcall((vim.text and vim.text.diff) or vim.diff, old, new, { ctxlen = lines })
      if not ok then return nil, tostring(out) end
      local counts = { ["+"] = 0, ["-"] = 0, ["@"] = 0 }
      for mark in ("\n" .. out):gmatch("\n([-+@])") do counts[mark] = counts[mark] + 1 end
      return out, nil, counts["+"], counts["-"], counts["@"]
    end, function(out, problem, added, removed, hunks)
      diff_running = false
      resolve({ out = out, problem = problem, added = added, removed = removed, hunks = hunks })
    end)
    work:queue(a, b, context)
    diff_running = true
  end)
end

function M.diff(input, ctx)
  guard_session(ctx, "diff")
  local s = handles.store(ctx.bufnr)
  local name = handles.handle_name(input, "diff")
  local context = input.context == nil and 3 or input.context
  if type(context) ~= "number" or context % 1 ~= 0 or context < 0 or context > 100 then
    error("diff: context must be an integer from 0 to 100", 0)
  end
  local sides = { a = check_operand(input, "a", ctx.bufnr), b = check_operand(input, "b", ctx.bufnr) }
  for _, key in ipairs({ "a", "b" }) do
    local side = sides[key]
    if side.buffer then
      local ok, produced, why = pcall(produce, { buffer = side.buffer }, ctx, M.limits.capture_bytes, { "buffer" })
      if not ok or not produced then error(("diff: %s: %s"):format(key, tostring(ok and why or produced)), 0) end
      side.data = produced.streams.content
    end
    check_size(key, side.data)
  end
  if cancelled(ctx) then error("diff: cancelled; nothing kept", 0) end
  if sides.a.data == sides.b.data then return { identical = true, added = 0, removed = 0, hunks = 0, handle = vim.NIL } end
  if diff_running then error("diff: another diff is still running; try again when it ends", 0) end
  if s.count >= M.limits.handles then error("diff: " .. handles.limit_reached("capture"), 0) end
  local cap, free = handles.reserve(s, ctx)
  if not cap then error("diff: session capture quota is full; release a capture first", 0) end
  local ok, result = pcall(diff_in_worker, sides.a.data, sides.b.data, context, ctx)
  free()
  if not ok then error("diff: " .. tostring(result), 0) end
  if cancelled(ctx) or not result then error("diff: cancelled; nothing kept", 0) end
  if not result.out then error("diff: " .. (result.problem or "the worker failed"), 0) end
  local streams = { result = result.out }
  local origin = ("diff %s %s"):format(sides.a.label, sides.b.label)
  local id, unkept = handles.publish(s, name, streams, { source = origin })
  local header = { identical = false, added = result.added, removed = result.removed, hunks = result.hunks }
  local first = vim.json.encode(vim.tbl_extend("error", header, result_header({ handle = id, unkept = unkept, streams = streams })))
  local excerpt = require("straps.excerpt")
  return first .. "\n" .. excerpt.clip(result.out, text_budget(first), excerpt.kept(id))
end

return M
