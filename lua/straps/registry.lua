-- straps.registry: the late-bound registry (heart of the plugin).
-- Entries are Lua source strings looked up by name at every call site, so
-- redefining an entry takes effect on the very next call. define compiles its
-- source at once; define_default compiles on the entry's first use.
--
-- Storage is private to this module. Callers see read-only copies of entries

local M = {}
local reports = require("straps.call_report")
local load = load

-- name -> { name, kind, doc, input_schema, source, fn, version, seq, scope }
-- This is the GLOBAL scope. scope on an entry is the owning bufnr, or nil
-- for global entries.
local entries = {}
local default_identities = {}

-- Session overlays, vim's :set/:setlocal split applied to the registry:
-- bufnr -> { entries = {}, parent = bufnr|nil }. Lookups made while a
-- scope is ACTIVE resolve child -> parent -> ... -> global; defines made
-- while a scope is active land in that scope unless told otherwise. A
-- session's experiments shadow the world without mutating it, and die
-- with the buffer.
local scopes = {}

-- hook.guard.* entries: the policy chain that gates tool execution and
-- entry definition. Kept outside entries/scopes so no scope shadow, and no
-- reference handed out by this module, can reach them. Frozen after the
-- user's global corpus loads (see freeze_guards).
local guards = {}
local guards_frozen = false

-- Per-session permission grants (formerly vim.b straps_allowed). A buffer
-- variable is writable by any Lua the agent runs; a module upvalue is not.
local grants = {}

-- The subprocess semaphore's state: slots in flight and the FIFO of waiters
-- (fn.subprocess_acquire in layers/exec.lua). One table per Neovim, shared
-- by every session, kept here so a redefined acquire or limit fn reads the
-- same counter as the default.
local subprocess = { in_flight = 0, waiters = {} }

function M.window_cwd(win)
  if not (win and vim.api.nvim_win_is_valid(win)) then return vim.fn.getcwd() end
  return vim.fn.getcwd(win, vim.api.nvim_tabpage_get_number(vim.api.nvim_win_get_tabpage(win)))
end

function M.subprocess_state()
  return subprocess
end

-- Which tool.* body is executing, two views:
--   executing_name[co]      coroutine -> tool name (for info.executing)
--   executing_for[bufnr]    session -> weak set of coroutines running a tool
--                           body on its behalf
-- The self-grant refusal keys on the SESSION, not the coroutine: a body that
-- hops into coroutine.wrap() is still executing for its session. The inner
-- set is weak-keyed so a body abandoned mid-await (cancelled run) is collected
-- instead of refusing the session's grants forever.
local executing_name = setmetatable({}, { __mode = "k" })
local executing_for = {}
local checks = {}
local running_checks = setmetatable({}, { __mode = "k" })
local grant_versions = setmetatable({}, { __mode = "k" })

local function live_scope(bufnr)
  return type(bufnr) == "number" and bufnr > 0 and scopes[bufnr] and vim.api.nvim_buf_is_valid(bufnr)
end

local function executing_for_session(bufnr)
  local set = executing_for[bufnr]
  return set ~= nil and next(set) ~= nil
end

-- coroutine -> true while a hook.guard.* body runs on it. A guard that calls
-- back into a guarded operation would recurse into the fold; the nested fold
-- raises instead, and the fail-closed rule turns that into a block of the
-- outer operation. Per-coroutine because a guard on the loop path may yield
-- (ctx.await) while another session's guard runs.
local in_guard = setmetatable({}, { __mode = "k" })

-- The buffer whose scope chain resolves lookups right now. The loop sets
-- this around every resume of a run's coroutine, so all registry traffic
-- inside a run — tools, hooks, fns, and anything they call — resolves
-- through that session's chain. nil = plain global resolution.
local active = nil

--- Set the active scope; returns the previous value so callers can restore.
function M.set_active_scope(bufnr)
  local prev = active
  active = bufnr
  return prev
end

function M.active_scope()
  return active
end

local function current_co()
  return coroutine.running() or "main"
end

--- Create (or fetch) the overlay for bufnr. parent, when given, chains this
--- scope under another buffer's scope (subagents chain under their spawner).
--- The parent is fixed at creation: re-parenting an existing scope would let
--- one session route another session's lookups through its own overlay.
--- The overlay is dropped automatically when the buffer is wiped out.
local function ensure_scope(bufnr, parent)
  local s = scopes[bufnr]
  if not s then
    s = { entries = {}, parent = parent }
    scopes[bufnr] = s
    pcall(vim.api.nvim_create_autocmd, "BufWipeout", {
      buffer = bufnr,
      once = true,
      callback = function()
        checks[bufnr] = nil
        for child, check in pairs(checks) do
          if check.parent == bufnr then checks[child] = nil end
        end
        scopes[bufnr] = nil
        grants[bufnr] = nil
        executing_for[bufnr] = nil
        require("straps.delegation").clear(bufnr)
      end,
    })
  elseif parent ~= nil and s.parent ~= parent then
    error(("straps.registry.ensure_scope: scope %d already has parent %s; parents are fixed at creation")
      :format(bufnr, tostring(s.parent)), 0)
  end
  return s
end

function M.ensure_scope(bufnr, parent)
  local s = ensure_scope(bufnr, parent)
  return { parent = s.parent }
end

--- parent bufnr (or nil) and whether a scope exists for bufnr at all.
function M.scope_parent(bufnr)
  local s = scopes[bufnr]
  if not s then return nil, false end
  return s.parent, true
end

local GUARD_PREFIX = "hook.guard"

local function is_guard_name(name)
  return name == GUARD_PREFIX or name:sub(1, #GUARD_PREFIX + 1) == GUARD_PREFIX .. "."
end

-- Resolve name through a scope chain starting at buf, falling back to
-- global. Hop cap guards against accidental parent cycles.
local function resolve_in(buf, name)
  if name == "tool.finish" then
    if scopes[buf] and require("straps.workflow_finish").owns(buf) then return scopes[buf].entries[name] end
    return nil
  end
  local hops = 0
  while buf and hops < 8 do
    local s = scopes[buf]
    if not s then break end
    local e = s.entries[name]
    if e then return e end
    buf = s.parent
    hops = hops + 1
  end
  return entries[name] or guards[name]
end

local function resolve(name)
  return resolve_in(active, name)
end

-- The merged view of the active chain: global entries overlaid root-first
-- so the leaf scope's shadows win, plus the guard chain (unshadowable, so it
-- goes on last). name -> entry.
local function merged_entries()
  local chain = {}
  local buf, hops = active, 0
  while buf and scopes[buf] and hops < 8 do
    chain[#chain + 1] = scopes[buf]
    buf = scopes[buf].parent
    hops = hops + 1
  end
  local out = {}
  for name, e in pairs(entries) do out[name] = e end
  for i = #chain, 1, -1 do
    for name, e in pairs(chain[i].entries) do out[name] = e end
  end
  for name, e in pairs(guards) do out[name] = e end
  if out["tool.finish"] then out["tool.finish"] = resolve("tool.finish") end
  return out
end

local COPY_FIELDS = { "name", "kind", "doc", "input_schema", "capability", "capability_resolver", "segment_break", "read", "write",
  "source", "version", "seq", "scope", "identity" }

local function view(e)
  if not e then return nil end
  local out = {}
  for _, k in ipairs(COPY_FIELDS) do out[k] = vim.deepcopy(e[k]) end
  return out
end

local KINDS = { tool = true, hook = true, fn = true, skill = true }

-- Monotonic registration order. Stamped at FIRST define and preserved across
-- redefines, so anything ordered by seq (the API tool list, dump()) is
-- append-only: new entries go last and never shift existing ones. That is
-- what keeps the prompt-cache prefix stable when the agent defines a tool.
-- A scoped SHADOW of an existing name reuses the shadowed entry's seq, so
-- shadowing never reorders the tool list either.
local next_seq = 0
local next_identity = 0

-- ------------------------------------------------------------------- guards

local GUARD_ARITY = { before = 5, after = 7, define = 4, remove = 4 }

local function guard_info()
  return { active = active, executing = executing_name[current_co()], frozen = guards_frozen }
end

-- Guard events go to the GLOBAL fn.log on purpose: a session-scoped fn.log
-- is agent-definable and must not be able to observe or swallow policy events.
local function log_guard(ev)
  local fl = entries["fn.log"]
  if fl then pcall(fl.fn, ev) end
end

-- Run every guard for op in seq order. Returns nil when no guard objects,
-- otherwise the block text. For op == "after", also returns the (possibly
-- replaced) result as the second value.
-- Fixed arity per op: a trailing nil (ctx on the direct path) must reach the
-- guard as an explicit argument, and #{...} would drop it.
local function run_guards(op, a, b, c, d, e)
  local co = current_co()
  if in_guard[co] then
    error("straps.registry: guard reentrancy — a guard body called a guarded operation", 0)
  end
  local list = {}
  for _, g in pairs(guards) do list[#list + 1] = g end
  if #list == 0 then
    if op == "after" then return nil, c end
    return nil
  end
  table.sort(list, function(x, y) return x.seq < y.seq end)
  local info = guard_info()
  local block
  local result = c
  for _, g in ipairs(list) do
    local t0 = vim.uv.hrtime()
    in_guard[co] = true
    local ok, verdict, reason
    if op == "before" then
      local detached = vim.deepcopy(b)
      ok, verdict, reason = pcall(g.fn, "before", a, detached, c, vim.deepcopy(info))
      if not vim.deep_equal(detached, b) then
        ok, verdict = false, "guard mutated tool input"
      end
    elseif op == "after" then
      ok, verdict, reason = pcall(g.fn, "after", a, b, result, d, e, info)
    else
      ok, verdict, reason = pcall(g.fn, op, a, b, info)
    end
    in_guard[co] = nil
    local outcome
    if not ok then
      outcome = "error"
      block = block or ("blocked by " .. g.name .. ": guard " .. g.name .. " raised: " .. tostring(verdict))
    elseif verdict == false then
      outcome = "block"
      block = block or ("blocked by " .. g.name .. ": " .. (reason == nil and "no reason given" or tostring(reason)))
    elseif op == "after" and type(verdict) == "string" then
      outcome = "replace"
      result = verdict
    else
      outcome = "pass"
    end
    log_guard({ ev = "guard", op = op, name = type(a) == "table" and a.name or a, guard = g.name,
      verdict = outcome, ms = math.floor((vim.uv.hrtime() - t0) / 1e6) })
  end
  return block, result
end

--- Freeze the guard chain. One-way: after this, hook.guard.* entries can be
--- neither defined nor removed until Neovim restarts. Called when the user's
--- global corpus has loaded and at every run start.
function M.freeze_guards()
  guards_frozen = true
end

function M.guards_frozen()
  return guards_frozen
end

--- Copies of the guard entries in seq order (read-only; for listing).
function M.guard_entries()
  local list = {}
  for _, g in pairs(guards) do list[#list + 1] = view(g) end
  table.sort(list, function(x, y) return x.seq < y.seq end)
  return list
end

local function update_tools(owner)
  local s = scopes[owner]
  if s.replaying then return end
  local ordered = {}
  for _, entry in pairs(s.entries) do
    if entry.origin then ordered[#ordered + 1] = entry end
  end
  table.sort(ordered, function(a, b) return a.seq < b.seq end)
  local specs = {}
  for i, entry in ipairs(ordered) do
    specs[i] = { name = entry.name, kind = entry.kind, source = entry.source, doc = entry.doc,
      input_schema = vim.deepcopy(entry.input_schema), read = entry.read, write = entry.write }
  end
  require("straps.session_tools").update(owner, specs)
end
-- ------------------------------------------------------------------- define

local function registered_category(scope, category)
  if require("straps.extension_policy").core_category(category) then return true end
  local classifier = resolve_in(scope, "fn.capability")
  if not classifier or category == "" then return false end
  local previous = active
  active = scope
  local ok, categories = pcall(classifier.fn)
  active = previous
  return ok and type(categories) == "table" and vim.islist(categories) and vim.tbl_contains(categories, category)
end

--- Add a grantable permission category that fn.capability() lists. The default
--- fn.capability stays in place, so read-only batches keep running in parallel.
function M.add_category(name)
  if active ~= nil then
    error("straps.registry.add_category: call it from trusted configuration outside a session", 0)
  end
  if type(name) ~= "string" or not name:match("^[%w_%-]+$") then
    error("straps.registry.add_category: name must contain only letters, digits, _ and -", 0)
  end
  require("straps.extension_policy").add_category(name)
end

local function tool_policy(spec, origin, scope)
  local policy = require("straps.extension_policy")
  if origin then return policy.tool_category({ name = spec.name, scope = scope }) end
  local prefix = "straps.registry.define: " .. spec.name .. ": "
  local category, resolver = spec.capability, spec.capability_resolver
  if (category == nil) == (resolver == nil) then error(prefix .. "declare exactly one of capability or capability_resolver", 0) end
  if resolver ~= nil then
    if not policy.resolver(resolver) then error(prefix .. "unknown capability_resolver " .. tostring(resolver), 0) end
  elseif not registered_category(scope, category) then
    error(prefix .. "unknown capability " .. category, 0)
  end
  return category, resolver
end

local function compile(name, source)
  local chunk, err = load(source, "straps:" .. name)
  if not chunk then
    error(("straps.registry.define: %s: source does not compile: %s"):format(name, err), 0)
  end
  local ok, fn = pcall(chunk)
  if not ok then
    error(("straps.registry.define: %s: source raised on load: %s"):format(name, tostring(fn)), 0)
  end
  if type(fn) ~= "function" then
    error(("straps.registry.define: %s: source chunk must return a function (got %s)"):format(name, type(fn)), 0)
  end
  return fn
end

local compile_on_first_use = {
  __index = function(entry, key)
    if key ~= "fn" then return nil end
    local ok, fn = pcall(compile, entry.name, entry.source)
    if not ok then
      local reason = fn
      fn = function() error(reason, 0) end
    end
    rawset(entry, "fn", fn)
    return fn
  end,
}

--- Define (or redefine) an entry. Raises on invalid spec or bad source; the
--- previous entry, if any, is left untouched on failure.
--- Scope targeting (opts.scope):
---   nil       -> the ACTIVE scope if one is set (i.e. defines made inside a
---                run are session-scoped by default), else global
---   "global"  -> the global registry, regardless of active scope
---   <bufnr>   -> that buffer's overlay (created as needed)
--- hook.guard.* entries are global-only and refused once frozen.
local function define(spec, opts, origin, owner, replay, defer_compile)
  if type(spec) ~= "table" then
    error("straps.registry.define: spec must be a table", 0)
  end
  if type(spec.name) ~= "string" or spec.name == "" then
    error("straps.registry.define: spec.name must be a non-empty string", 0)
  end
  if not KINDS[spec.kind] then
    error(("straps.registry.define: %s: kind must be 'tool', 'hook', 'fn' or 'skill' (got %s)")
      :format(spec.name, tostring(spec.kind)), 0)
  end
  local suffix = spec.name:match("^" .. spec.kind .. "%.(.+)$")
  if not suffix then
    error(("straps.registry.define: %s: name must start with '%s.'")
      :format(spec.name, spec.kind), 0)
  end
  if spec.kind == "tool" and not suffix:match("^[%w_%-]+$") then
    error(("straps.registry.define: %s: tool API name must match ^[A-Za-z0-9_-]+$")
      :format(spec.name), 0)
  elseif spec.kind ~= "tool" and not suffix:match("^[%w_][%w_%.%-]*$") then
    error(("straps.registry.define: %s: invalid %s name")
      :format(spec.name, spec.kind), 0)
  end
  if type(spec.source) ~= "string" then
    error(("straps.registry.define: %s: source must be a string"):format(spec.name), 0)
  end
  if spec.capability ~= nil and type(spec.capability) ~= "string" then
    error(("straps.registry.define: %s: capability must be a string"):format(spec.name), 0)
  end
  if spec.segment_break ~= nil and type(spec.segment_break) ~= "boolean" then
    error(("straps.registry.define: %s: segment_break must be a boolean"):format(spec.name), 0)
  end
  local flag_error = require("straps.extension_policy").scheduling_error(spec)
  if flag_error then error(("straps.registry.define: %s: %s"):format(spec.name, flag_error), 0) end

  local scope_opt = opts and opts.scope
  local guard = is_guard_name(spec.name)
  if guard then
    if scope_opt ~= nil and scope_opt ~= "global" then
      error(("straps.registry.define: %s: guards are global-only; no session shadows"):format(spec.name), 0)
    end
    if guards_frozen then
      error(("straps.registry.define: %s: guards are frozen: install them in stdpath('config')/straps/init.lua and restart")
        :format(spec.name), 0)
    end
  end

  local scope_buf
  if not guard and scope_opt ~= "global" then scope_buf = type(scope_opt) == "number" and scope_opt or active end
  local category, resolver
  if spec.kind == "tool" then
    spec = vim.deepcopy(spec)
    category, resolver = tool_policy(spec, origin, scope_buf)
  end
  local block = run_guards("define", spec.kind == "tool" and vim.deepcopy(spec) or spec, opts)
  if block then error(block, 0) end
  if replay and (not vim.deep_equal(replay.spec, spec) or scope_opt ~= nil or owner ~= active) then
    error("session tool replay definition differs from saved spec", 0)
  end
  local fn
  if spec.kind == "skill" then
    -- A skill's source is prose (knowledge), not code: nothing to compile.
    -- fn returns the body so call()/try_call() work uniformly on skills.
    local body = spec.source
    fn = function()
      return body
    end
  elseif guard or not defer_compile then
    fn = compile(spec.name, spec.source)
  end

  local target = guard and guards or (scope_buf and ensure_scope(scope_buf).entries or entries)
  if spec.name == "tool.finish" and (origin or category ~= "read" or target[spec.name]
      or not scope_buf or not require("straps.workflow_finish").owns(scope_buf)) then
    error("straps.registry.define: workflow reserves tool.finish for a child with returns", 0)
  end

  -- Version/seq build on whatever this define REPLACES OR SHADOWS: the
  -- entry already in the target scope, else the one visible through the
  -- chain. Reusing a shadowed entry's seq keeps the tool list order (and
  -- with it the prompt-cache prefix) stable under shadowing.
  local prev = target[spec.name] or resolve_in(scope_buf, spec.name)
  local seq
  if prev then
    seq = prev.seq
  else
    next_seq = next_seq + 1
    seq = next_seq
  end
  next_identity = next_identity + 1
  local entry = {
    identity = next_identity,
    name = spec.name,
    kind = spec.kind,
    doc = spec.doc,
    input_schema = vim.deepcopy(spec.input_schema),
    source = spec.source,
    capability = category,
    capability_resolver = resolver,
    segment_break = spec.segment_break,
    read = spec.read,
    write = spec.write,
    fn = fn,
    version = math.max(prev and prev.version or 0, grant_versions[target] and grant_versions[target][spec.name] or 0) + 1,
    seq = seq,
    scope = scope_buf,
    origin = scope_buf and scope_buf == owner and spec.kind == "tool" and origin or nil,
  }
  if not fn then setmetatable(entry, compile_on_first_use) end
  local previous = target[spec.name]
  target[spec.name] = entry
  if replay then replay.entry = entry end
  if entry.origin or (prev and prev.origin and prev.scope == scope_buf) then
    local saved, why = pcall(update_tools, scope_buf)
    if not saved then target[spec.name] = previous; error(why, 0) end
  end
  if not guard then
    local on_define = resolve("hook.on_define")
    if on_define then
      pcall(on_define.fn, view(entry)) -- never let the hook break define
    end
  end
  return view(entry)
end

function M.define(spec, opts)
  return define(spec, opts)
end

local defining_for = setmetatable({}, { __mode = "k" })

function M.define_agent(spec, opts)
  local co = current_co()
  local owner = defining_for[co]
  defining_for[co] = nil
  local replay = owner and scopes[owner] and scopes[owner].replaying
  if replay and replay.co == co then
    return define(spec, opts, "replay", owner, replay)
  end
  return define(spec, opts, "agent", owner)
end

function M.restore_session_tool(bufnr, spec, run, ctx)
  local s = ensure_scope(bufnr)
  if s.replaying or not ctx or ctx.bufnr ~= bufnr or spec.kind ~= "tool" then return false, "invalid session tool replay" end
  local replay = { spec = vim.deepcopy(spec), co = current_co() }
  s.replaying = replay
  local called, ok, result = pcall(run, ctx)
  s.replaying = nil
  if not called then return false, ok end
  if not ok then return false, result end
  if not replay.entry or s.entries[spec.name] ~= replay.entry then return false, "saved tool was not installed" end
  return true, result
end
--- Define only if the name is absent GLOBALLY; used for builtin defaults so
--- re-running setup() never clobbers user redefinitions. Always global —
--- builtins are the root of every scope chain. The source compiles on first
--- use; a source that does not compile raises from each call to the entry.
function M.define_default(spec)
  if entries[spec.name] then
    return view(entries[spec.name])
  end
  local definition = define(spec, { scope = "global" }, nil, nil, nil, true)
  if default_identities[definition.name] == nil then default_identities[definition.name] = definition.identity end
  return definition
end

function M.is_default(name)
  local entry = resolve(name)
  return entry ~= nil and entry.identity == default_identities[name]
end

function M.trusted_default_tools()
  assert(M.trusted_setup_allowed(), "trusted defaults require setup")
  local definitions = {}
  for name, identity in pairs(default_identities) do
    local entry = entries[name]
    if entry and entry.kind == "tool" and entry.identity == identity then definitions[#definitions + 1] = view(entry) end
  end
  return definitions
end

--- Resolve name through the active scope chain, falling back to global.
--- Returns a read-only copy (no fn); nil if absent.
function M.get(name)
  return view(resolve(name))
end

--- The compiled function behind a hook.* or fn.* entry, resolved NOW (not at
--- call time). This is the chaining idiom — capture the previous definition
--- before redefining — and it refuses tool.* so it cannot skip the gate.
function M.bind(name)
  if type(name) == "string" and (name:sub(1, 5) == "tool." or is_guard_name(name)) then
    error(("straps.registry.bind: %s: tools run only through call/gate_tool; guards only through the gate"):format(name), 0)
  end
  local e = resolve(name)
  return e and e.fn or nil
end

-- --------------------------------------------------------------------- tools

function M.tool_body_running_here()
  for co in pairs(executing_name) do
    if co == "main" then return true end
    if type(co) == "thread" then
      local status = coroutine.status(co)
      if status == "running" or status == "normal" then return true end
    end
  end
  return false
end

function M.any_tool_executing()
  for _, set in pairs(executing_for) do if next(set) then return true end end
  return next(executing_name) ~= nil
end

function M.trusted_setup_allowed()
  return not M.any_tool_executing() and not guards_frozen and next(scopes) == nil
end

local function data_copy(value, seen)
  local kind = type(value)
  if kind == "nil" or kind == "string" or kind == "boolean" then return value end
  if kind == "number" and value == value and value ~= math.huge and value ~= -math.huge then return value end
  local metatable = kind == "table" and getmetatable(value) or nil
  if kind ~= "table" or (metatable ~= nil and metatable ~= getmetatable(vim.empty_dict())) then error("tool input must be data-only", 0) end
  seen = seen or {}
  if seen[value] then error("tool input must be acyclic", 0) end
  seen[value] = true
  local out = {}
  for key, item in pairs(value) do
    if type(key) ~= "string" and type(key) ~= "number" then error("invalid tool input key", 0) end
    out[data_copy(key)] = data_copy(item, seen)
  end
  seen[value] = nil
  return out
end

M.data_copy = data_copy

local execution_bindings = setmetatable({}, { __mode = "k" })

local function bound_call(binding, fn, ...)
  local co, previous, scope_before = current_co(), execution_bindings[current_co()], active
  execution_bindings[co] = binding
  if binding then active = binding.session end
  local result = { pcall(fn, ...) }
  execution_bindings[co], active = previous, scope_before
  if not result[1] then error(result[2], 0) end
  return unpack(result, 2, table.maxn(result))
end

function M.bind_parallel()
  local co = current_co()
  local owner, parent_ctx, ctx = require("straps.loop").take_parallel_context()
  assert(owner and not execution_bindings[co], "parallel body required")
  local parent = execution_bindings[owner]
  if parent then
    assert(parent.session == ctx.bufnr and parent.cancelled == ctx.cancelled, "execution context changed")
    local binding = { session = parent.session, scope = parent.scope, ctx = ctx, cancelled = parent.cancelled }
    if rawequal(parent.ctx, parent_ctx) then binding.check = parent.check end
    execution_bindings[co] = binding
  end
  return function()
    local invocation = running_checks[co]
    while invocation do
      invocation.record = nil
      invocation = invocation.previous
    end
    execution_bindings[co], running_checks[co], executing_name[co], defining_for[co] = nil, nil, nil, nil
    local set = executing_for[ctx.bufnr]
    if set then set[co] = nil end
  end
end
local function inherited_binding(ctx)
  local binding = execution_bindings[current_co()]
  if binding then return binding end
  for co, candidate in pairs(execution_bindings) do
    if candidate.session == active and (not ctx or co == "main" or coroutine.status(co) == "normal") then
      if binding and binding.cancelled ~= candidate.cancelled then
        return nil, "ambiguous execution context"
      end
      binding = candidate
    end
  end
  return binding
end

local function immediate(fn, ...)
  local binding = execution_bindings[current_co()]
  local co = coroutine.create(function(...) return bound_call(binding, fn, ...) end)
  local scope_before = active
  local ok, result, reason = coroutine.resume(co, ...)
  active = scope_before
  if not ok then return false, tostring(result) end
  if coroutine.status(co) ~= "dead" then
    execution_bindings[co] = nil
    return false, "execution validation must not yield"
  end
  return result, reason
end

function M.gated_confirm_unprompted(ctx)
  local session = ctx and ctx.bufnr
  if not (session and grants[session] and grants[session]["spawn:gated"]) then return false end
  local stock = default_identities["hook.confirm"]
  local own, running = resolve_in(session, "hook.confirm"), resolve("hook.confirm")
  return own ~= nil and own.identity == stock and running ~= nil and running.identity == stock
end

local function grants_cover(session, allowed, name, cap, key)
  if cap == "read" or (cap and allowed["cap:" .. tostring(cap)]) or allowed[key] then return true end
  local watch = (name == "watch_agent" or name == "unwatch_agent") and resolve_in(session, "tool." .. name)
  return cap == "spawn" and watch ~= nil and watch ~= false and watch.identity == default_identities["tool." .. name]
end

local function stock_send_message(session, name)
  local message = name == "send_message" and resolve_in(session, "tool.send_message")
  return message ~= nil and message ~= false and message.identity == default_identities["tool.send_message"]
end

local function evaluation_allows(session, name)
  local observer = require("straps.workflow_observe").find(session)
  return not observer or observer.evaluation ~= true or name == "finish"
end

function M.child_can_call(session, name)
  if not evaluation_allows(session, name) then return false end
  if name == "finish" and not resolve_in(session, "tool.finish") then return false end
  local allowed = session and grants[session]
  if not allowed or not allowed["spawn:gated"] then return true end
  if name == "workflow" then return false end
  local classifier, entry = resolve_in(session, "fn.capability"), resolve_in(session, "tool." .. tostring(name))
  if not classifier or classifier.identity ~= default_identities["fn.capability"] then return true end
  if not entry or entry.capability_resolver then return true end
  local previous = active
  active = session
  local ok, cap = pcall(classifier.fn, name)
  local key = M.tool_grant_key(name)
  active = previous
  if not ok or type(cap) ~= "string" then return true end
  return grants_cover(session, allowed, name, cap, key) or stock_send_message(session, name)
end

local function check_current(check, session)
  return checks[session] == check and scopes[session] == check.child_scope and live_scope(session)
    and scopes[check.parent] == check.parent_scope and live_scope(check.parent)
    and grants[session] and grants[session][check.key]
    and resolve_in(session, check.full) == check.entry and resolve_in(check.parent, check.full) == check.entry
end

local commands = { bash = true, run_quickfix = true, run_in_terminal = true }

local function check_permission(invocation, session, name, input, entry, cap)
  local check = invocation.record
  if not check then return false end
  local full = "tool." .. name
  if commands[name] then
    if cap ~= "exec" or default_identities[full] ~= entry.identity then return false end
  elseif cap ~= "read" or entry.capability ~= "read" then return false end
  local function current()
    return invocation.record == check and check_current(check, session)
      and resolve_in(check.parent, full) == entry and resolve_in(session, full) == entry
  end
  if not current() then return false end
  local ctx = { bufnr = check.parent }
  local binding = { session = check.parent, scope = check.parent_scope, ctx = ctx }
  return bound_call(binding, M.child_permission, name, input, ctx) and current()
end

local function child_permission(name, input, ctx, check, entry)
  local session = ctx and ctx.bufnr
  if not evaluation_allows(session or active, name) then return false, "worker evaluation: " .. tostring(name) .. " is not allowed" end
  if name == "finish" and not resolve_in(session, "tool.finish") then return false, "finish belongs to another session" end
  local allowed = session and grants[session]
  if not allowed or not allowed["spawn:gated"] then return true end
  if name == "workflow" then return false, "subagent: workflow is not allowed in a gated session" end
  local detached = data_copy(input)
  local previous = active
  active = session
  local binding = execution_bindings[current_co()]
  if binding and binding.checking_capability then active = previous return false, "capability check reentrancy" end
  if binding then binding.checking_capability = true end
  local ok, cap, why = pcall(immediate, function() return M.try_call("fn.capability", name, detached) end)
  if binding then binding.checking_capability = nil end
  local key = M.tool_grant_key(name)
  active = previous
  if not ok then return false, tostring(cap) end
  if cap == false then return false, why end
  if not vim.deep_equal(detached, input) then return false, "capability mutated tool input" end
  if cap ~= "read" then
    local reason, path = require("straps.protected_paths").match_tool_call(name, input)
    if reason then return false, "subagent: " .. tostring(name) .. " names a protected path (" .. path .. " is " .. reason .. ")" end
  end
  if check and check_permission(check, session, name, input, entry, cap) then return true, nil, true end
  if grants_cover(session, allowed, name, cap, key) then return true end
  if stock_send_message(session, name) and type(input) == "table" and input.to == "parent" then return true end
  local names = {}
  for key in pairs(allowed) do if key ~= "spawn:gated" then names[#names + 1] = key end end
  if #names == 0 then return false, "readonly subagent: " .. tostring(name) .. " is not allowed" end
  table.sort(names)
  return false, "subagent: " .. tostring(name) .. " is not covered by this child's grants (" .. table.concat(names, ", ") .. ")"
end

function M.child_permission(name, input, ctx)
  return child_permission(name, input, ctx)
end

--- The gate every tool execution passes: the before-guards, then
--- opts.confirm(name, input, ctx) if given (the loop supplies hook.confirm
--- plus the before_tool fan-out; direct callers are never confirmed).
--- opts.confirm returning false, reason, "hook" marks a hook veto: the
--- refusal reads "blocked by hook.confirm: <reason>"; any other refusal
--- reads "user denied: <reason>".
--- Returns allowed, reason, run. On allowed, `run(ctx) -> ok, raw` executes
--- the entry resolved HERE exactly once (pcall'd; never raises for a tool
--- error). On refusal, run is nil.
local function gate_tool(name, input, ctx, opts, check)
  local full = "tool." .. name
  local copied, frozen = pcall(data_copy, input)
  if not copied then return false, frozen end
  local session = ctx and ctx.bufnr
  local scope = session or active
  local scope_chain = {}
  local cursor = scope
  while cursor and scopes[cursor] do
    scope_chain[#scope_chain + 1] = { cursor, scopes[cursor], scopes[cursor].parent }
    cursor = scopes[cursor].parent
  end
  local delegation_facts
  local prev_active = active
  if ctx and ctx.bufnr then active = ctx.bufnr end
  local entry = resolve(full)
  if not entry then
    active = prev_active
    return false, ("straps.registry: no entry named %q"):format(full)
  end
  local stock = default_identities[full] == entry.identity and require("straps.delegation").includes(name)
  local managed = stock and (opts and opts.confirm or require("straps.delegation").is_session(session))
  local confirm_entry = stock and resolve_in(scope, "hook.confirm")
  local function delegation_current()
    if not delegation_facts then return true end
    if resolve_in(scope, "hook.confirm") ~= confirm_entry then return false, "confirmation policy changed" end
    local prior = active
    active = scope
    local ok, now = pcall(require("straps.delegation").targets, name, session, frozen)
    active = prior
    if not ok or not vim.deep_equal(now, delegation_facts) then return false, name .. ": delegation target changed" end
    return true
  end
  local gate_cwd = vim.fn.getcwd()
  local gate_win = vim.api.nvim_get_current_win()
  local gate_ctx = ctx and { bufnr = ctx.bufnr, cancelled = ctx.cancelled } or nil
  local used = false
  local function invalidate() used = true end
  local function gate_window_cwd() return M.window_cwd(gate_win) end
  local substituted
  local function valid(run_ctx, executing, refresh)
    if used and not executing then return false, "gate result already used" end
    local permitted, permission_reason, borrowed = child_permission(name, frozen, gate_ctx, substituted and check, entry)
    if substituted and not borrowed then return false, permission_reason or "check permission changed" end
    if not permitted then return false, permission_reason end
    if ctx and (ctx.bufnr ~= gate_ctx.bufnr or ctx.cancelled ~= gate_ctx.cancelled) then return false, "execution context changed" end
    if gate_ctx and gate_ctx.cancelled and gate_ctx.cancelled() then return false, "execution cancelled" end
    if run_ctx and run_ctx.cancelled and run_ctx.cancelled() then return false, "execution cancelled" end
    if (refresh and gate_window_cwd() or vim.fn.getcwd()) ~= gate_cwd then return false, "execution directory changed" end
    if run_ctx and (run_ctx.bufnr ~= session or run_ctx.cancelled ~= (gate_ctx and gate_ctx.cancelled)) then return false, "execution context changed" end
    if resolve_in(scope, full) ~= entry then return false, "tool definition changed" end
    for _, link in ipairs(scope_chain) do
      if scopes[link[1]] ~= link[2] or scopes[link[1]].parent ~= link[3] then return false, "resolution scope changed" end
    end
    return delegation_current()
  end

  -- Guards and confirm may raise (reentrancy, a broken confirm); the active
  -- scope must be restored on that path too, so run them under pcall.
  local ok, refused, reason = pcall(function()
    local permitted, permission_reason, borrowed = child_permission(name, frozen, gate_ctx, check, entry)
    substituted = borrowed
    if not permitted then return true, permission_reason end
    local block = run_guards("before", name, frozen, ctx)
    if block then return true, block end
    if managed then
      local why
      delegation_facts, why = require("straps.delegation").targets(name, session, frozen)
      if not delegation_facts then return true, why end
    end
    local confirm = opts and opts.confirm
    if managed and not confirm and confirm_entry and confirm_entry.identity ~= default_identities["hook.confirm"] then
      confirm = function(...)
        local allowed, why = M.call("hook.confirm", ...)
        return allowed, why, "hook"
      end
    end
    if confirm then
      local detached = vim.deepcopy(frozen)
      local allowed, why, source = confirm(name, detached, ctx)
      if not vim.deep_equal(detached, frozen) then return true, "confirmation mutated tool input" end
      if not allowed then
        local prefix = source == "hook" and "blocked by hook.confirm: " or "user denied: "
        return true, prefix .. (why or "")
      end
    end
    if delegation_facts and name == "spawn" then
      local allowed, why = valid(ctx, nil, true)
      if not allowed then return true, why end
      allowed, why = require("straps.delegation").approve(ctx, delegation_facts, function()
        return valid(ctx, nil, true)
      end)
      if not allowed then return true, why end
    end
    return false
  end)
  active = prev_active
  if not ok then error(refused, 0) end
  if refused then return false, reason end

  local function run(run_ctx, attempt)
    local function denied(reason)
      invalidate()
      if attempt then
        local current = resolve_in(scope, full)
        reports.refuse(attempt, current and current.identity)
      end
      return false, reason
    end
    if used then error("straps.registry: gate result already used", 0) end
    local valid_ok, valid_reason = immediate(valid, run_ctx)
    if not valid_ok then return denied(valid_reason) end
    used = true
    local co = current_co()
    local outer = executing_name[co]
    executing_name[co] = name
    local set
    if session then
      set = executing_for[session]
      if not set then
        set = setmetatable({}, { __mode = "k" })
        executing_for[session] = set
      end
      set[co] = (set[co] or 0) + 1
    end
    local scope_before = active
    if session then active = session end
    local matched = attempt and reports.body(attempt, entry.identity)
    local outer_defining = defining_for[co]
    defining_for[co] = name == "registry_define" and default_identities[full] == entry.identity and (opts and opts.confirm) and active or nil
    local builtin = entry.identity == default_identities[full]
    local read = builtin and name == "read_file" and { path = frozen.path, cwd = vim.fn.getcwd() } or nil
    local prepare_child_route
    if delegation_facts and name == "spawn" then
      prepare_child_route = function(child)
        local ok, why = valid(run_ctx, true)
        assert(ok, why)
        require("straps.delegation").bind(child, delegation_facts)
      end
    end
    local binding, supplied = execution_bindings[co], checks[session]
    local previous_check = running_checks[co]
    if supplied and supplied.entry == entry and grants[session]["spawn:gated"] and check_current(supplied, session) then
      binding.check = { record = supplied, previous = previous_check }
      running_checks[co] = binding.check
    end
    local ok_run, raw, extra = pcall(entry.fn, frozen, run_ctx or ctx, prepare_child_route)
    if binding.check then binding.check.record = nil end
    binding.check, running_checks[co] = nil, previous_check
    local observed = ok_run and (read or (builtin and name == "glob" and extra)) or nil
    defining_for[co] = outer_defining
    if matched then reports.outcome(attempt, ok_run and "returned" or "raised") end
    active = scope_before
    if set then
      set[co] = set[co] - 1
      if set[co] == 0 then set[co] = nil end
    end
    executing_name[co] = outer
    return ok_run, raw, matched and attempt or nil, observed, true
  end
  return true, nil, run, invalidate
end

local function prepare_tool(name, input, ctx, opts, direct)
  local caller = execution_bindings[current_co()]
  if not caller and next(running_checks) and not (type(ctx) == "table" and live_scope(ctx.bufnr)) then
    return false, "session tool call requires a live execution context"
  end
  local check = direct and caller and ctx and rawequal(ctx, caller.ctx) and caller.check
  local inherited, reason = inherited_binding(ctx)
  if reason then return false, reason end
  if inherited then
    if inherited.scope and scopes[inherited.session] ~= inherited.scope then return false, "execution scope changed" end
    if inherited.ctx and (inherited.ctx.bufnr ~= inherited.session or inherited.ctx.cancelled ~= inherited.cancelled) then
      return false, "execution context changed"
    end
    if inherited.cancelled and inherited.cancelled() then return false, "execution cancelled" end
    if ctx and (ctx.bufnr ~= inherited.session or ctx.cancelled ~= inherited.cancelled) then
      return false, "execution context changed"
    end
    ctx = ctx or inherited.ctx
  elseif not ctx and active and grants[active] and grants[active]["spawn:gated"] then
    return false, "session tool call requires execution context"
  end
  local binding = inherited or { session = ctx and ctx.bufnr or active, ctx = ctx, cancelled = ctx and ctx.cancelled }
  local scope = scopes[binding.session]
  local gate_binding = { session = binding.session, scope = scope, ctx = ctx, cancelled = binding.cancelled,
    checking_capability = binding.checking_capability }
  local allowed, why, run, discard = bound_call(gate_binding, gate_tool, name, input, ctx, opts, check)
  if not allowed then return false, why end
  return true, nil, function(run_ctx, attempt)
    local current, inherited_reason = inherited_binding(run_ctx)
    if inherited_reason then
      if attempt then reports.refuse(attempt) end
      return false, inherited_reason
    end
    if current and (current.session ~= binding.session or current.cancelled ~= binding.cancelled) then
      if attempt then reports.refuse(attempt) end
      return false, "execution context changed"
    end
    local body_binding = { session = binding.session, scope = scope, ctx = run_ctx or ctx, cancelled = binding.cancelled }
    return bound_call(body_binding, run, run_ctx, attempt)
  end, discard
end

function M.gate_tool(name, input, ctx, opts)
  return prepare_tool(name, input, ctx, opts)
end

--- The after-stage of the pipeline: every guard sees (name, input, result,
--- ok, ctx) in seq order; false blocks, a string replaces the result.
function M.after_guards(name, input, result, ok, ctx, omit_failure)
  local block, replaced = run_guards("after", name, input, result, ok, ctx)
  if block then
    if not ok and not omit_failure then
      local orig = tostring(result)
      if #orig > 200 then orig = require("straps.state").utf8_cut(orig, 200) end
      block = block .. " (tool had already failed: " .. orig .. ")"
    end
    return block, false, true
  end
  return replaced, ok
end

local function call_tool(name, ...)
  local input, ctx = ...
  local allowed, reason, run = prepare_tool(name, input, ctx, nil, true)
  if not allowed then error(reason, 0) end
  local ok, raw = run(ctx)
  if not ok then error(raw, 0) end
  return raw
end

local function call_entry(entry, ...)
  local caller = execution_bindings[current_co()]
  if not (caller and caller.check) then return entry.fn(...) end
  return bound_call({ session = caller.session, scope = caller.scope, ctx = caller.ctx, cancelled = caller.cancelled }, entry.fn, ...)
end
--- Call an entry, looking it up at call time. Errors clearly if missing.
--- hook.guard.* is refused: guards run only inside the gate.
function M.call(name, ...)
  if type(name) == "string" and name:sub(1, 5) == "tool." then
    return call_tool(name:sub(6), ...)
  end
  if type(name) == "string" and is_guard_name(name) then
    error(("straps.registry: %s: guards run only inside the gate"):format(name), 0)
  end
  local entry = resolve(name)
  if not entry then
    error(("straps.registry: no entry named %q"):format(name), 0)
  end
  if name == "hook.confirm" then
    local tool, input, ctx = ...
    local allowed, why = M.child_permission(tool, input, ctx)
    if not allowed then return false, why end
    if M.gated_confirm_unprompted(ctx) then return true end
  elseif name == "fn.provider" then
    local _, ctx = ...
    assert(require("straps.delegation").check_provider(ctx), "spawn: child provider route changed")
  end
  return call_entry(entry, ...)
end

--- Like call, but returns nil if the entry does not exist (optional hooks).
--- Errors inside the fn — and, for tools, a guard block — still propagate.
function M.try_call(name, ...)
  local entry = resolve(name)
  if not entry then
    return nil
  end
  return M.call(name, ...)
end

-- --------------------------------------------------------------------- hooks

-- Internal: live entries (with fn) for a hook fan-out. Guards are excluded:
-- they run only inside the gate, never through call_hooks.
local function hook_entries_live(name)
  local merged = merged_entries()
  local prefix = name .. "."
  local out = {}
  for entry_name, entry in pairs(merged) do
    if entry.kind == "hook" and not is_guard_name(entry_name)
      and (entry_name == name or entry_name:sub(1, #prefix) == prefix) then
      out[#out + 1] = entry
    end
  end
  table.sort(out, function(a, b)
    return a.seq < b.seq
  end)
  return out
end

--- Ordered fan-out subscriber list for hook `name`: the entry named exactly
--- `name` plus every entry whose name starts with `name .. "."`, all
--- kind == "hook", resolved through the MERGED active-scope view (so a
--- session-scoped subscriber and the global default both appear), sorted by
--- seq ascending — registration order, oldest (usually the builtin default)
--- first. Returns read-only copies; call each with call(entry.name, ...).
function M.hook_entries(name)
  local out = {}
  for i, e in ipairs(hook_entries_live(name)) do out[i] = view(e) end
  return out
end

--- Call every subscriber to hook `name` (see hook_entries) with pcall, so one
--- broken subscriber never prevents the others from running. Returns two
--- tables: `results`, the non-nil return values in seq order, and `errors`,
--- one {name = <entry name>, err = <message>} per subscriber that raised.
function M.call_hooks(name, ...)
  local results, errors = {}, {}
  for _, entry in ipairs(hook_entries_live(name)) do
    local ok, ret = pcall(call_entry, entry, ...)
    if ok then
      if ret ~= nil then
        results[#results + 1] = ret
      end
    else
      errors[#errors + 1] = { name = entry.name, err = tostring(ret) }
    end
  end
  return results, errors
end

-- ------------------------------------------------------------------- listing

--- Entry names in REGISTRATION order (by seq), optionally filtered by kind,
--- over the MERGED view of the active scope chain. This is the order that
--- must stay append-only for prompt-cache stability; scoped shadows reuse
--- the shadowed seq, so they hold their position.
function M.names_by_seq(kind)
  local merged = merged_entries()
  local out = {}
  for name, entry in pairs(merged) do
    if kind == nil or entry.kind == kind then
      out[#out + 1] = name
    end
  end
  table.sort(out, function(a, b)
    return merged[a].seq < merged[b].seq
  end)
  return out
end

--- Sorted entry names over the merged view, optionally filtered by kind.
function M.names(kind)
  local out = {}
  for name, entry in pairs(merged_entries()) do
    if kind == nil or entry.kind == kind then
      out[#out + 1] = name
    end
  end
  table.sort(out)
  return out
end

-- ------------------------------------------------------------------- remove

--- Remove an entry. By default this removes the entry that the ACTIVE scope
--- would resolve: a session-scoped shadow in the active chain is removed first
--- (un-shadowing any global of the same name), otherwise the global entry is
--- removed. Pass opts.scope = "global" to force removing the global entry, or
--- a buffer number to remove from that specific scope's overlay. Returns true
--- if something was removed. hook.guard.* entries are refused once frozen.
function M.remove(name, opts)
  opts = opts or {}
  if type(name) ~= "string" then
    error("straps.registry.remove: name must be a string", 0)
  end
  if is_guard_name(name) then
    if guards_frozen then
      error(("straps.registry.remove: %s: guards are frozen: install them in stdpath('config')/straps/init.lua and restart")
        :format(name), 0)
    end
    local block = run_guards("remove", name, opts)
    if block then error(block, 0) end
    local had = guards[name] ~= nil
    guards[name] = nil
    return had
  end
  local block = run_guards("remove", name, opts)
  if block then error(block, 0) end
  if opts.scope == "global" then
    local had = entries[name] ~= nil
    entries[name] = nil
    return had
  end
  local scope_buf = type(opts.scope) == "number" and opts.scope or active
  if name == "tool.finish" and not resolve_in(scope_buf, name) then return false end
  -- Walk the active chain leaf-first; remove from the nearest scope holding it.
  local buf, hops = scope_buf, 0
  while buf and scopes[buf] and hops < 8 do
    if scopes[buf].entries[name] ~= nil then
      local removed = scopes[buf].entries[name]
      scopes[buf].entries[name] = nil
      if removed.origin then
        local saved, why = pcall(update_tools, buf)
        if not saved then scopes[buf].entries[name] = removed; error(why, 0) end
      end
      return true
    end
    buf = scopes[buf].parent
    hops = hops + 1
  end
  local had = entries[name] ~= nil
  entries[name] = nil
  return had
end

-- ------------------------------------------------------------------- grants

--- Grant a permission key ("cap:exec", "editdir:/x", a tool name) to a
--- session. Refused from inside a tool body executing for that same session,
--- so eval_lua cannot award its own session a grant; hook.confirm (which runs
--- in the gate, before any tool body), :StrapsAuto (no active run) and spawn
--- (granting the CHILD) are unaffected.
function M.grant(bufnr, key)
  if type(bufnr) ~= "number" or type(key) ~= "string" or key == "" then
    error("straps.registry.grant: (bufnr, key) required", 0)
  end
  if executing_for_session(bufnr) then
    error(("straps.registry.grant: %s: a tool body cannot grant its own session"):format(key), 0)
  end
  local set = grants[bufnr]
  if not set then
    set = {}
    grants[bufnr] = set
    M.ensure_scope(bufnr)
  end
  set[key] = true
end

function M.clear_grants(bufnr, prefix)
  prefix = prefix or ""
  local set = grants[bufnr]
  local removed = {}
  if not set then return removed end
  for k in pairs(set) do
    if k ~= "spawn:gated" and k:sub(1, #prefix) == prefix then
      removed[#removed + 1] = k
      if checks[bufnr] and checks[bufnr].key == k then checks[bufnr] = nil end
      set[k] = nil
    end
  end
  table.sort(removed)
  return removed
end

--- The grant-set key for a tool-name grant: "<name>@v<version>" of the entry
--- the active scope resolves ("<name>@v<version>@<bufnr>" for a session-scoped
--- entry), or the bare name when no such tool exists. A name grant names a
--- definition: a session shadow or a redefinition bumps the version (define
--- reuses the shadowed entry's version as its base), and the scope suffix keeps
--- a shadow's key apart from a later global redefinition at the same version.
function M.tool_grant_key(name)
  local e = resolve("tool." .. tostring(name))
  if not e then return tostring(name) end
  local key = tostring(name) .. "@v" .. tostring(e.version)
  if e.scope ~= nil then key = key .. "@" .. tostring(e.scope) end
  return key
end

function M.grant_check(child, name)
  assert(not executing_for_session(child), "a tool body cannot grant its own session")
  local parent = scopes[child] and scopes[child].parent
  assert(live_scope(child) and live_scope(parent) and child ~= parent, "check requires live child and parent scopes")
  assert(type(name) == "string" and name ~= "", "check requires a tool name")
  local full = "tool." .. name
  local entry = resolve_in(parent, full)
  assert(entry and entry.kind == "tool", "unknown check: " .. name)
  local key = bound_call({ session = parent }, M.tool_grant_key, name)
  M.grant(child, key)
  local target = entry.scope and scopes[entry.scope].entries or entries
  grant_versions[target] = grant_versions[target] or {}
  grant_versions[target][full] = entry.version
  checks[child] = { parent = parent, parent_scope = scopes[parent], child_scope = scopes[child], full = full, entry = entry, key = key }
end

function M.has_check(bufnr)
  return checks[bufnr] ~= nil
end

--- A copy of the grant set for bufnr (key -> true); empty when none.
function M.granted(bufnr)
  local out = {}
  local set = grants[bufnr]
  if set then
    for k, v in pairs(set) do out[k] = v end
  end
  return out
end

-- ------------------------------------------------------------------- render

--- Render an entry as an executable Lua chunk that re-defines it. Resolves
--- through the active scope chain, so a session-scoped entry renders (and
--- can therefore be persisted to .straps.lua, where it loads as global).
function M.render(name)
  local e = resolve(name)
  if not e then
    error(("straps.registry.render: no entry named %q"):format(name), 0)
  end
  -- Pick a long-bracket level that cannot collide with the source: bump while
  -- the source contains "]" followed by that many "="s (covers both an inner
  -- closer and a boundary collision with our appended closer).
  local level = 2
  while e.source:find("]" .. string.rep("=", level), 1, true) do
    level = level + 1
  end
  local eq = string.rep("=", level)

  local parts = { 'require("straps.registry").define{' }
  parts[#parts + 1] = ("  name = %q,"):format(e.name)
  parts[#parts + 1] = ("  kind = %q,"):format(e.kind)
  if e.doc ~= nil then
    parts[#parts + 1] = ("  doc = %q,"):format(e.doc)
  end
  if e.input_schema ~= nil then
    parts[#parts + 1] = "  input_schema = " .. vim.inspect(e.input_schema) .. ","
  end
  if e.capability ~= nil then
    parts[#parts + 1] = ("  capability = %q,"):format(e.capability)
  elseif e.capability_resolver ~= nil then
    parts[#parts + 1] = ("  capability_resolver = %q,"):format(e.capability_resolver)
  end
  if e.segment_break ~= nil then
    parts[#parts + 1] = ("  segment_break = %s,"):format(tostring(e.segment_break))
  end
  for _, flag in ipairs({ "read", "write" }) do
    if e[flag] ~= nil then parts[#parts + 1] = ("  %s = %s,"):format(flag, tostring(e[flag])) end
  end
  parts[#parts + 1] = ("  source = [%s[\n%s]%s],"):format(eq, e.source, eq)
  parts[#parts + 1] = "}"
  return table.concat(parts, "\n")
end

--- Every GLOBAL entry (guards included) rendered and concatenated; executing
--- the result restores the global registry. Preserve the append-only tool
--- ordering across sessions. Session overlays are deliberately excluded:
--- they are ephemeral by design (persist one with render() into .straps.lua).
--- Guard entries replay only before the freeze (i.e. from the global corpus).
function M.dump()
  local function seq_of(name)
    local e = entries[name] or guards[name]
    return e.seq
  end
  local names = {}
  for name in pairs(entries) do
    names[#names + 1] = name
  end
  for name in pairs(guards) do
    names[#names + 1] = name
  end
  table.sort(names, function(a, b)
    return seq_of(a) < seq_of(b)
  end)
  local policy = require("straps.extension_policy")
  local classifier = entries["fn.capability"]
  local deferred = {}
  if classifier then
    local ordered = {}
    for _, name in ipairs(names) do
      local entry = entries[name] or guards[name]
      if entry.kind == "tool" and entry.seq < classifier.seq
        and (#deferred > 0 or (entry.capability and not policy.core_category(entry.capability))) then
        deferred[#deferred + 1] = name
      else
        ordered[#ordered + 1] = name
        if entry == classifier then vim.list_extend(ordered, deferred) end
      end
    end
    names = ordered
  end
  local parts = {}
  for _, category in ipairs(policy.added_categories()) do
    parts[#parts + 1] = ('require("straps.registry").add_category(%q)'):format(category)
  end
  for _, name in ipairs(names) do
    -- Render from the global entry directly (render() resolves scoped).
    local saved = M.set_active_scope(nil)
    local ok, rendered = pcall(M.render, name)
    M.set_active_scope(saved)
    if ok then
      parts[#parts + 1] = rendered
    end
  end
  return table.concat(parts, "\n\n") .. "\n"
end

return M
