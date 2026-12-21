local M = {}

M.STORE_KIND = "session store"

local store = {}
local tracking_ns = vim.api.nvim_create_namespace("straps_findings_tracking")
M.MARKS_GROUP = "StrapsFindingsMarks"
local marks_group = vim.api.nvim_create_augroup(M.MARKS_GROUP, { clear = false })

local function clear_marks(s)
  for _, m in pairs(s.marks) do
    pcall(vim.api.nvim_buf_del_extmark, m.buf, tracking_ns, m.id)
  end
end

local function place_marks(s, b)
  local pending = s.pending[b]
  if not pending or not vim.api.nvim_buf_is_loaded(b) then return end
  s.pending[b] = nil
  local count = vim.api.nvim_buf_line_count(b)
  for _, i in ipairs(pending) do
    local e = s.items[i]
    if e.lnum <= count then
      s.marks[i] = { buf = b, id = vim.api.nvim_buf_set_extmark(b, tracking_ns, e.lnum - 1, 0,
        { right_gravity = false, undo_restore = true }) }
    end
  end
end

local function current_items(s)
  for b in pairs(s.pending) do
    if vim.api.nvim_buf_is_valid(b) then place_marks(s, b) else s.pending[b] = nil end
  end
  for i, m in pairs(s.marks) do
    local ok, pos = pcall(vim.api.nvim_buf_get_extmark_by_id, m.buf, tracking_ns, m.id, {})
    if ok and pos[1] then s.items[i].lnum = pos[1] + 1 end
  end
  return s.items
end

local function is_session(bufnr)
  return type(bufnr) == "number" and bufnr > 0 and vim.api.nvim_buf_is_valid(bufnr)
    and vim.b[bufnr].straps_session == true
end
M.is_session = is_session

function M.session_win(bufnr)
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
    return nil
  end
  local wins = vim.fn.win_findbuf(bufnr)
  if type(wins) ~= "table" then
    return nil
  end
  table.sort(wins)
  for _, w in ipairs(wins) do
    if vim.api.nvim_win_is_valid(w)
        and vim.api.nvim_win_get_config(w).relative == "" then
      return w
    end
  end
  return nil
end

M.slice_ms = 20

local function can_yield(ctx)
  return type(ctx) == "table" and type(ctx.await) == "function" and coroutine.running() ~= nil
end

local function cancelled(ctx)
  return type(ctx.cancelled) == "function" and ctx.cancelled()
end

local function next_tick(ctx)
  ctx.await(function(resume) vim.defer_fn(resume, 0) end)
end

function M.pacer(ctx)
  if not can_yield(ctx) then
    return function() return true end, false
  end
  local last = vim.uv.hrtime()
  return function()
    if (vim.uv.hrtime() - last) / 1e6 < M.slice_ms then return true end
    next_tick(ctx)
    last = vim.uv.hrtime()
    return not cancelled(ctx)
  end, true
end

function M.shared_clock()
  return { last = vim.uv.hrtime() }
end

function M.wait_turn(clock, ctx)
  if not can_yield(ctx) then return true end
  while (vim.uv.hrtime() - clock.last) / 1e6 >= M.slice_ms do
    local seen = clock.last
    next_tick(ctx)
    if cancelled(ctx) then return false end
    if clock.last == seen then
      clock.last = vim.uv.hrtime()
      return true
    end
  end
  return true
end

local function with_buffers(items, ctx, pacer)
  local pace, yields
  if pacer then pace, yields = pacer.pace, pacer.yields else pace, yields = M.pacer(ctx) end
  local buffers, resolved, out = {}, {}, {}
  for i, it in ipairs(items) do
    out[i] = it
    if (type(it.bufnr) ~= "number" or it.bufnr == 0) and type(it.filename) == "string" and it.filename ~= "" then
      if not buffers[it.filename] then
        if not pace() then return nil end
        buffers[it.filename] = vim.fn.bufadd(vim.fn.fnamemodify(it.filename, ":p"))
      end
      resolved[i] = it.filename
    end
  end
  if yields then
    for name, b in pairs(buffers) do
      if not vim.api.nvim_buf_is_valid(b) then buffers[name] = vim.fn.bufadd(vim.fn.fnamemodify(name, ":p")) end
    end
  end
  for i, name in pairs(resolved) do out[i] = vim.tbl_extend("force", out[i], { bufnr = buffers[name] }) end
  return out
end

function M.is_file_buffer(b)
  return vim.bo[b].buftype == "" and not require("straps.state").has_uri_scheme(vim.api.nvim_buf_get_name(b))
end

local function file_items(items)
  local has_uri_scheme = require("straps.state").has_uri_scheme
  local loaded = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) then loaded[vim.api.nvim_buf_get_name(b)] = true end
  end
  local kept, removed = {}, 0
  for _, it in ipairs(items) do
    local b = it.bufnr
    local name = type(b) == "number" and b > 0 and vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b) or nil
    local target = name or it.filename
    if (has_uri_scheme(it.filename) or has_uri_scheme(name)) and not loaded[target] then
      removed = removed + 1
    else
      kept[#kept + 1] = it
    end
  end
  return kept, removed
end

local function normalize(items)
  local out = {}
  for _, it in ipairs(with_buffers(items)) do
    local e = vim.deepcopy(it)
    e.lnum = tonumber(e.lnum) or 0
    e.col = tonumber(e.col) or 0
    e.text = e.text or ""
    e.valid = (type(e.bufnr) == "number" and e.bufnr > 0) and 1 or 0
    out[#out + 1] = e
  end
  return out
end

local function mirror(bufnr, win)
  local s = store[bufnr]
  if s and win then
    pcall(vim.fn.setloclist, win, {}, "r", { title = s.title, items = current_items(s) })
  end
end

local function store_set(bufnr, title, items)
  if not store[bufnr] then
    local enter = vim.api.nvim_create_autocmd("BufWinEnter", {
      buffer = bufnr,
      callback = function() mirror(bufnr, M.session_win(bufnr)) end,
    })
    local loaded = vim.api.nvim_create_autocmd("BufReadPost", {
      group = marks_group,
      callback = function(args)
        local s = store[bufnr]
        if s then place_marks(s, args.buf) end
      end,
    })
    vim.api.nvim_create_autocmd("BufWipeout", {
      buffer = bufnr,
      once = true,
      callback = function()
        clear_marks(store[bufnr])
        store[bufnr] = nil
        M.reset_diagnostics(bufnr)
        pcall(vim.api.nvim_del_autocmd, enter)
        pcall(vim.api.nvim_del_autocmd, loaded)
      end,
    })
  end
  if store[bufnr] then clear_marks(store[bufnr]) end
  local s = { title = title, items = normalize(items), marks = {}, pending = {} }
  for i, e in ipairs(s.items) do
    local b = e.bufnr
    if type(b) == "number" and b > 0 and vim.api.nvim_buf_is_valid(b) and e.lnum > 0 then
      s.pending[b] = s.pending[b] or {}
      table.insert(s.pending[b], i)
    end
  end
  for b in pairs(s.pending) do place_marks(s, b) end
  store[bufnr] = s
end

local namespaces = {}

function M.is_findings_namespace(ns)
  local ok, info = pcall(vim.diagnostic.get_namespace, ns)
  return ok and type(info) == "table" and type(info.name) == "string"
    and vim.startswith(info.name, "straps.findings.") or false
end

function M.reset_diagnostics(bufnr)
  local ns = namespaces[bufnr]
  if ns then pcall(vim.diagnostic.reset, ns) end
end

local function closed(b)
  return not (vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_is_loaded(b))
end
M.closed = closed

local function diagnostic_for(b, it)
  local last = math.max(1, vim.api.nvim_buf_line_count(b))
  local lnum = math.min(math.max(1, tonumber(it.lnum) or 1), last)
  return {
    lnum = lnum - 1,
    col = math.min(math.max(0, (tonumber(it.col) or 0) - 1), #(vim.api.nvim_buf_get_lines(b, lnum - 1, lnum, false)[1] or "")),
    message = it.text ~= "" and it.text or "finding",
    severity = vim.diagnostic.severity.INFO,
    source = "straps",
  }
end

function M.set_diagnostics(bufnr, items, pace)
  pace = pace or function() return true end
  local ns = namespaces[bufnr] or vim.api.nvim_create_namespace("straps.findings." .. bufnr)
  namespaces[bufnr] = ns
  local result = { stopped = nil, closed = 0 }
  local function go_on()
    if not pace() then result.stopped = "cancelled" return false end
    if not is_session(bufnr) then result.stopped = "session closed" return false end
    return true
  end
  local buf_of, by_buf, bufs = {}, {}, {}
  for _, it in ipairs(items) do
    local name = type(it.filename) == "string" and it.filename or ""
    if name ~= "" and not require("straps.state").has_uri_scheme(name) then
      if buf_of[name] == nil then
        if not go_on() then return result end
        local b = vim.fn.bufadd(name)
        local backed = b > 0 and (vim.fn.filereadable(name) == 1 or (vim.api.nvim_buf_is_loaded(b) and vim.bo[b].modified))
        if backed and (by_buf[b] or (pcall(require("straps.registry").call, "fn.load_file_buf", b) and vim.api.nvim_buf_is_loaded(b))) then
          buf_of[name] = b
          if not by_buf[b] then
            by_buf[b] = {}
            bufs[#bufs + 1] = b
          end
        else
          buf_of[name] = false
        end
      end
      local b = buf_of[name]
      if b then table.insert(by_buf[b], it) end
    end
  end
  for _, b in ipairs(bufs) do
    if not go_on() then return result end
    if closed(b) then
      result.closed = result.closed + 1
    else
      local list = {}
      for _, it in ipairs(by_buf[b]) do list[#list + 1] = diagnostic_for(b, it) end
      vim.diagnostic.set(ns, b, list)
    end
  end
  return result
end

function M.agent_diagnostics(buf, opts)
  local out = {}
  for _, d in ipairs(vim.diagnostic.get(buf, opts) or {}) do
    if not M.is_findings_namespace(d.namespace) then out[#out + 1] = d end
  end
  return out
end

function M.stored(bufnr)
  local s = store[bufnr]
  if s then current_items(s) end
  return s
end

--- How the user steps a list of `kind`, for tool results.
function M.nav_hint(kind)
  if kind == "loclist" then return "the user can step them with :lnext/:lprev" end
  if kind == M.STORE_KIND then
    return "this session has no window, so they are kept in its private session store"
      .. " (bulk_replace reads them); the global quickfix list was not touched"
  end
  return "the user can step them with :cnext/:cprev"
end

local function keep_focus(fn)
  local prev = vim.api.nvim_get_current_win()
  pcall(fn)
  if vim.api.nvim_win_is_valid(prev) and vim.api.nvim_get_current_win() ~= prev then
    pcall(vim.api.nvim_set_current_win, prev)
  end
end

function M.set_locations(bufnr, what, open, ctx, pacer)
  local title = what.title
  local items, removed = file_items(what.items or {})
  if ctx then
    local was_session = is_session(bufnr)
    items = with_buffers(items, ctx, pacer)
    if not items or (was_session and not is_session(bufnr)) then return nil, removed end
  end
  local win = M.session_win(bufnr)
  if is_session(bufnr) then
    store_set(bufnr, title, items)
    if win then
      mirror(bufnr, win)
      if open and #items > 0 then
        keep_focus(function() vim.fn.win_execute(win, "lopen") end)
      end
      return "loclist", removed
    end
    return M.STORE_KIND, removed
  end
  if win then
    pcall(vim.fn.setloclist, win, {}, " ", { title = title, items = items })
    if open and #items > 0 then
      keep_focus(function() vim.fn.win_execute(win, "lopen") end)
    end
    return "loclist", removed
  end
  pcall(vim.fn.setqflist, {}, " ", { title = title, items = items })
  if open and #items > 0 then
    keep_focus(function() vim.cmd("botright copen") end)
  end
  return "quickfix", removed
end

--- Read this session's findings list. Returns items(list), kind, win-or-nil.
function M.signature(bufnr)
  local ok, items = pcall(M.get_locations, bufnr)
  if not ok or type(items) ~= "table" then return "" end
  local parts = {}
  for _, e in ipairs(items) do
    parts[#parts + 1] = ("%s:%s:%s"):format(tostring(e.bufnr), tostring(e.lnum), tostring(e.col))
  end
  return table.concat(parts, ",")
end

local approved = {}

local function approval_key(input)
  return table.concat({ tostring(input.pattern), tostring(input.replacement), tostring(input.flags) }, "\0")
end

function M.approve(bufnr, input, signature)
  local by_key = approved[bufnr] or {}
  approved[bufnr] = by_key
  local key = approval_key(input)
  local queue = by_key[key] or {}
  by_key[key] = queue
  queue[#queue + 1] = signature
end

function M.take_approved(bufnr, input)
  local queue = approved[bufnr] and approved[bufnr][approval_key(input)]
  if not queue or #queue == 0 then return nil end
  return table.remove(queue, 1)
end

function M.get_locations(bufnr)
  if is_session(bufnr) then
    local win = M.session_win(bufnr)
    local s = store[bufnr]
    mirror(bufnr, win)
    return s and vim.deepcopy(current_items(s)) or {}, win and "loclist" or M.STORE_KIND, win
  end
  local win = M.session_win(bufnr)
  if win then return vim.fn.getloclist(win), "loclist", win end
  return vim.fn.getqflist(), "quickfix", nil
end

--- Run an ex command on the line of every entry in this session's findings
--- list, the way :ldo/:cdo would, without navigating any window: each entry's
--- buffer is edited through nvim_buf_call, the line is tracked by an extmark
--- (so earlier substitutions that add or remove lines do not shift later
--- entries), and the view of any window showing that buffer is restored.
--- `body` is the command after the range, e.g. "s#a#b#ge | update". Stops at
--- the first failing entry. An entry whose buffer has a URI-scheme name or a
--- non-empty 'buftype' is left alone. Returns ok, err, kind, and the number of
--- distinct buffers left alone.
function M.locations_do(bufnr, body)
  local items, kind, win = M.get_locations(bufnr)
  local ns = vim.api.nvim_create_namespace("straps_findings_do")
  local marks = {}
  local skipped, skipped_seen = 0, {}
  for _, e in ipairs(items) do
    local b = e.bufnr
    if type(b) == "number" and b > 0 and vim.api.nvim_buf_is_valid(b) and not M.is_file_buffer(b) then
      if not skipped_seen[b] then
        skipped_seen[b] = true
        skipped = skipped + 1
      end
    elseif type(b) == "number" and b > 0 and vim.api.nvim_buf_is_valid(b) and (e.lnum or 0) > 0 then
      pcall(require("straps.registry").call, "fn.load_file_buf", b)
      if e.lnum <= vim.api.nvim_buf_line_count(b) then
        marks[#marks + 1] = { buf = b, item = e, id = vim.api.nvim_buf_set_extmark(b, ns, e.lnum - 1, 0, { right_gravity = false }) }
      end
    end
  end
  local ok, err = true, nil
  local started = {}
  for _, m in ipairs(marks) do
    local pos = vim.api.nvim_buf_get_extmark_by_id(m.buf, ns, m.id, {})
    if pos and pos[1] then
      local row = pos[1] + 1
      ok, err = pcall(vim.api.nvim_buf_call, m.buf, function()
        local view = vim.fn.winsaveview()
        if not started[m.buf] then
          vim.cmd("let &l:undolevels = &l:undolevels")
          started[m.buf] = true
        else
          vim.cmd("silent! undojoin")
        end
        local okc, errc = pcall(vim.api.nvim_exec2, "silent keepjumps keeppatterns " .. row .. body, { output = true })
        vim.fn.winrestview(view)
        if not okc then error(errc, 0) end
      end)
      if not ok then break end
    end
  end
  for _, m in ipairs(marks) do
    local tracked, pos = pcall(vim.api.nvim_buf_get_extmark_by_id, m.buf, ns, m.id, {})
    if tracked and pos[1] then m.item.lnum = pos[1] + 1 end
    pcall(vim.api.nvim_buf_del_extmark, m.buf, ns, m.id)
  end
  if is_session(bufnr) and store[bufnr] then
    store[bufnr].items = items
    mirror(bufnr, M.session_win(bufnr))
  elseif kind == "loclist" then
    vim.fn.setloclist(win, {}, "r", { items = items })
  else
    vim.fn.setqflist({}, "r", { items = items })
  end
  return ok, err, kind, skipped
end

return M
