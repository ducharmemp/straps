local uv = vim.uv
local registry = require("straps.registry")
local state = require("straps.state")

local M = {}

local PROJECT_HEAD = "# Project instructions"
local NOTE_HEAD = "[straps] Some tools were renamed after this conversation began. Earlier messages can use the old names. "
  .. "Call the new names, with the parameters in their present definitions."
local NOTE_LINE = "- `%s` is now `%s`."
local DAY = 24 * 60 * 60
local PEER_TIMEOUT = 5000
local FILE_GAP = 5
local SYSTEM_CALLS = "int flock(int fd, int operation); unsigned int alarm(unsigned int seconds);"
local SPARE_BYTES = 64 * 1024 * 1024
local FILES_PER_RECORD = 200
local SOCKET_NAME_BYTES = 100
local BUSY = "sessions are being changed at the moment. Try again later"

local steps = {}
local warned = {}

local function fail(reason) error({ reason = reason }, 0) end

local function reason_of(err)
  if type(err) == "table" and err.reason then return err.reason end
  local text = tostring(err):gsub("^[^\n]-%.lua:%d+: ", "")
  return (text:gsub(": /[^\n]*$", ""))
end

local function check_fields(what, value, allowed)
  assert(type(value) == "table", "straps.migrations: " .. what .. " is a table")
  for key in pairs(value) do
    assert(vim.list_contains(allowed, key), ("straps.migrations: %s has no field %s"):format(what, tostring(key)))
  end
end

local function trimmed(text)
  assert(type(text) == "string" and text:find("%S"), "straps.migrations: a paragraph needs the texts old and new")
  local lines = vim.split(text, "\n", { plain = true })
  while not lines[1]:find("%S") do table.remove(lines, 1) end
  while not lines[#lines]:find("%S") do table.remove(lines) end
  return table.concat(lines, "\n")
end

local function checked_tools(tools, id)
  for old, change in pairs(tools) do
    assert(type(old) == "string" and old:find("^[%w_-]+$"), "straps.migrations: invalid tool name " .. tostring(old))
    check_fields(old, change, { "to", "input" })
    assert(type(change.to) == "string" and change.to:find("^[%w_-]+$"), "straps.migrations: " .. old .. " needs a new name in the field to")
    assert(change.input == nil or vim.is_callable(change.input), "straps.migrations: " .. old .. ".input is a function")
    assert(change.to ~= old or change.input, "straps.migrations: " .. old .. " changes neither name nor input")
    assert(not registry.is_default("tool." .. old), "straps.migrations: " .. old .. " is a tool of Straps")
    for _, other in ipairs(steps) do
      local known = other.id ~= id and other.tools[old]
      assert(not known or known.to == change.to, ("straps.migrations: %s gives %s another name"):format(other.id, old))
    end
  end
  return vim.deepcopy(tools)
end

local function checked_paragraphs(paragraphs)
  assert(vim.islist(paragraphs), "straps.migrations: paragraphs is a list")
  return vim.tbl_map(function(pair)
    check_fields("a paragraph", pair, { "old", "new" })
    local old, new = trimmed(pair.old), trimmed(pair.new)
    assert(old ~= new, "straps.migrations: old and new are the same paragraph")
    return { old = old, new = new }
  end, paragraphs)
end

function M.register(step)
  check_fields("a step", step, { "id", "tools", "paragraphs" })
  assert(type(step.id) == "string" and step.id:find("^[%w][%w%._/-]*$"), "straps.migrations: a step needs an id")
  assert(step.tools == nil or type(step.tools) == "table", "straps.migrations: tools is a table")
  local caller, at = debug.getinfo(2, "S").source, #steps + 1
  for i, known in ipairs(steps) do
    if known.id == step.id then
      assert(known.caller == caller, "straps.migrations: another file registered the step " .. step.id)
      at = i
    end
  end
  steps[at] = {
    id = step.id, caller = caller, tools = checked_tools(step.tools or {}, step.id),
    paragraphs = checked_paragraphs(step.paragraphs or {}),
  }
  M.schedule()
end

local function names_word(text, name)
  local at = 1
  while true do
    local first, last = text:find(name, at, true)
    if not first then return false end
    if not text:sub(first - 1, first - 1):find("[%w_-]") and not text:sub(last + 1, last + 1):find("[%w_-]") then return true end
    at = last + 1
  end
end

local function trimmed_edit(first, old, new)
  local head = 0
  while head < #old and head < #new and old[head + 1] == new[head + 1] do head = head + 1 end
  local tail = 0
  while tail < #old - head and tail < #new - head and old[#old - tail] == new[#new - tail] do tail = tail + 1 end
  if head == #old and head == #new then return nil end
  return { first = first + head, last = first + #old - 1 - tail, lines = vim.list_slice(new, head + 1, #new - tail) }
end

local function items_of(lines, is_raw)
  return vim.tbl_map(function(line)
    return is_raw and { text = state.unescape_line(line), raw = line } or { text = line, raw = state.escape_line(line) }
  end, lines)
end

local function slice_equals(items, at, part)
  for i, line in ipairs(part) do if not items[at + i - 1] or items[at + i - 1].text ~= line then return false end end
  return (at == 1 or items[at - 1].text == "") and (not items[at + #part] or items[at + #part].text == "")
end

local function known_paragraphs(active)
  local by_head, seen = {}, {}
  local function add(text)
    if seen[text] then return end
    seen[text] = true
    local new = text
    for _, step in ipairs(active) do
      for _, pair in ipairs(step.paragraphs) do if new == pair.old then new = pair.new end end
    end
    local lines = vim.split(text, "\n", { plain = true })
    by_head[lines[1]] = by_head[lines[1]] or {}
    table.insert(by_head[lines[1]], { lines = lines, new = new ~= text and vim.split(new, "\n", { plain = true }) or nil })
  end
  for _, list in ipairs({ steps, active }) do
    for _, step in ipairs(list) do for _, pair in ipairs(step.paragraphs) do add(pair.old) add(pair.new) end end
  end
  for _, list in pairs(by_head) do table.sort(list, function(a, b) return #a.lines > #b.lines end) end
  return by_head
end

local function places_of(items, by_head)
  local before, after, places, at = {}, {}, nil, 1
  places = before
  while at <= #items do
    local list, found = by_head[items[at].text], nil
    if items[at].text == PROJECT_HEAD then places = after end
    for _, one in ipairs(list or {}) do found = found or slice_equals(items, at, one.lines) and one or nil end
    if list then places[#places + 1] = { at = at, count = found and #found.lines, new = found and found.new } end
    at = at + (found and #found.lines or 1)
  end
  return before, after
end

local function with_new_paragraphs(items, active)
  local before, after = places_of(items, known_paragraphs(active))
  local places = #before > 0 and before or { after[#after] }
  for i = #places, 1, -1 do
    local place = places[i]
    if place.new then
      local rest = vim.list_slice(items, place.at + place.count)
      items = vim.list_extend(vim.list_extend(vim.list_slice(items, 1, place.at - 1), items_of(place.new)), rest)
    end
  end
  return items
end

local function final_name(name, active)
  for _, step in ipairs(active) do name = step.tools[name] and step.tools[name].to or name end
  return name
end

local function split_at_note(items)
  local lines, head = vim.tbl_map(function(item) return item.text end, items), nil
  for at, line in ipairs(lines) do if line == NOTE_HEAD then head = at end end
  return lines, head, table.concat(vim.list_slice(lines, 1, (head or #lines + 1) - 1), "\n")
end

local function with_note(items, body, renamed, active)
  local lines, head = split_at_note(items)
  local out, listed, added = vim.list_slice(items), {}, {}
  for at = (head or #lines) + 1, #lines do
    local old, new = lines[at]:match("^%- `([%w_-]+)` is now `([%w_-]+)`%.$")
    if old then
      listed[old] = true
      if final_name(new, active) ~= new then out[at] = items_of({ NOTE_LINE:format(old, final_name(new, active)) })[1] end
    end
  end
  for _, step in ipairs(active) do
    for old, change in pairs(step.tools) do
      if change.to ~= old and not listed[old] and (renamed[old] or names_word(body, old)) then
        listed[old] = true
        added[#added + 1] = NOTE_LINE:format(old, final_name(old, active))
      end
    end
  end
  if #added == 0 then return out end
  table.sort(added)
  return vim.list_extend(vim.list_extend(out, items_of(head and {} or { "", NOTE_HEAD })), items_of(added))
end

local function system_edit(block, lines_of, renamed, active)
  local shown = lines_of(block.first_lnum, block.last_lnum)
  local last = #shown
  while last > 0 and not shown[last]:find("%S") do last = last - 1 end
  local old = vim.list_slice(shown, 1, last)
  local items = items_of(old, true)
  local _, _, body = split_at_note(items)
  items = with_note(with_new_paragraphs(items, active), body, renamed, active)
  return trimmed_edit(block.first_lnum, old, vim.tbl_map(function(item) return item.raw end, items))
end

local function exact_number(text)
  local sign, whole, part, power = text:match("^(%-?)(%d+)%.?(%d*)[eE]?([+-]?%d*)$")
  if not whole then return nil end
  local digits, exponent = (whole .. part):gsub("^0+", ""), (tonumber(power) or 0) - #part
  local kept = digits:gsub("0+$", "")
  return kept == "" and "0" or ("%s%se%d"):format(sign, kept, exponent + #digits - #kept)
end

local function loses_data(text)
  local at, objects = 1, {}
  while true do
    local first, char = text:match('()([%[%]{}"%-%w])', at)
    if not first then return false end
    at = first + 1
    if char == "{" or char == "[" then
      objects[#objects + 1] = {}
    elseif char == "}" or char == "]" then
      objects[#objects] = nil
    elseif char == '"' then
      local stop = first + 1
      while text:sub(stop, stop) ~= '"' do stop = stop + (text:sub(stop, stop) == "\\" and 2 or 1) end
      at = stop + 1
      if text:find("^%s*:", at) then
        local key, keys = vim.json.decode(text:sub(first, stop)), objects[#objects]
        if keys[key] then return true end
        keys[key] = true
      end
    else
      local number = text:match("^[%w.+-]+", first)
      at = first + #number
      local ok, written = pcall(function() return vim.json.encode(vim.json.decode(number)) end)
      if not ok or exact_number(number) ~= exact_number(written) then return true end
    end
  end
end

local function changed_input(change, content)
  local ok, input = pcall(vim.json.decode, content:find("%S") and content or "{}")
  if not ok or type(input) ~= "table" or #input > 0 and vim.islist(input) then return nil end
  local new = change.input(vim.deepcopy(input))
  assert(new == nil or type(new) == "table" and (next(new) == nil or not vim.islist(new)), "input returned no table with names")
  return new and not vim.deep_equal(new, input) and new or nil
end

local function call_edits(block, lines_of, renamed, active)
  local name, content, edits = block.attrs.name, nil, {}
  local shown = lines_of(block.first_lnum, block.last_lnum)
  local last = #shown
  while last > 0 and not shown[last]:find("%S") do last = last - 1 end
  local body = vim.list_slice(shown, 1, last)
  for _, step in ipairs(active) do
    local change = step.tools[name]
    if change then
      if change.to ~= name then renamed[name] = true end
      if change.input then
        local text = content or table.concat(vim.tbl_map(state.unescape_line, body), "\n")
        local ok, new = pcall(changed_input, change, text)
        if not ok then fail(("%s, %s: %s"):format(step.id, name, reason_of(new))) end
        if new and not content and loses_data(text) then return {}, true end
        if new then content = require("straps.loop").pretty_json(new) end
      end
      name = change.to
    end
  end
  if name ~= block.attrs.name then
    local marker = lines_of(block.marker_lnum, block.marker_lnum)[1]
    local new, count = marker:gsub('("name"%s*:%s*")' .. vim.pesc(block.attrs.name) .. '"', "%1" .. name:gsub("%%", "%%%%") .. '"')
    local _, attrs = state.match_marker(new)
    assert(count == 1 and vim.deep_equal(attrs, vim.tbl_extend("force", block.attrs, { name = name })), "a call has an unusual first line")
    edits[#edits + 1] = { first = block.marker_lnum, last = block.marker_lnum, lines = { new } }
  end
  if content then
    edits[#edits + 1] = trimmed_edit(block.first_lnum, body, vim.split(content, "\n", { plain = true }))
  end
  return edits, false
end

local function ids(list) return vim.tbl_map(function(step) return step.id end, list) end

local function planned(blocks, lines_of, active)
  local edits, renamed, wanted, kept = {}, {}, {}, 0
  for _, step in ipairs(active) do for old in pairs(step.tools) do wanted[old] = true end end
  for _, block in ipairs(blocks) do
    if block.kind == "tool_use" and block.attrs and block.attrs.id and wanted[block.attrs.name] then
      local found, is_kept = call_edits(block, lines_of, renamed, active)
      vim.list_extend(edits, found)
      if is_kept then kept = kept + 1 end
    end
  end
  if blocks[1] and blocks[1].kind == "system" then
    local edit = system_edit(blocks[1], lines_of, renamed, active)
    if edit then table.insert(edits, 1, edit) end
  end
  return edits, kept
end

local function blocks_of(lines)
  local blocks = {}
  local last = #lines
  for at, line in ipairs(lines) do
    if line == "%%[straps:draft]%%" then last = at - 1 break end
    local kind, attrs
    if line:sub(1, 2) == "%%" then kind, attrs = state.match_marker(line) end
    if kind then
      if blocks[#blocks] then blocks[#blocks].last_lnum = at - 1 end
      blocks[#blocks + 1] = { kind = kind, attrs = attrs, marker_lnum = at, first_lnum = at + 1 }
    end
  end
  if blocks[#blocks] then blocks[#blocks].last_lnum = last end
  return blocks
end

local function edited(lines, edits)
  local out, at = {}, 1
  for _, edit in ipairs(edits) do
    vim.list_extend(out, lines, at, edit.first - 1)
    vim.list_extend(out, edit.lines)
    at = edit.last + 1
  end
  return vim.list_extend(out, lines, at, #lines)
end

local function plan_lines(lines, active)
  return planned(blocks_of(lines), function(first, last) return vim.list_slice(lines, first, last) end, active)
end

local function check_result(before, after, active)
  local old, new = blocks_of(before), blocks_of(after)
  local function shape(block) return { block.kind, (block.attrs or {}).id } end
  assert(vim.deep_equal(vim.tbl_map(shape, old), vim.tbl_map(shape, new)), "the change damages a block")
  if #plan_lines(after, active) == 0 then return end
  local again = vim.tbl_filter(function(step) return #plan_lines(after, { step }) > 0 end, active)
  error("a step changes its result again: " .. table.concat(ids(#again > 0 and again or active), ", "), 0)
end

local function mentions(text, active)
  for _, step in ipairs(active) do
    for old in pairs(step.tools) do if text:find(old, 1, true) then return true end end
    for _, pair in ipairs(step.paragraphs) do if text:find(pair.old:match("[^\n]*"), 1, true) then return true end end
  end
  return false
end

local function check_bytes(text)
  assert(not vim.startswith(text, "\239\187\191"), "it starts with a byte order mark")
  assert(not text:match("^[^\n]*"):find("\r$"), "it has Windows line endings")
  assert(state.utf8_scrub(text) == text, "it holds bytes that are not UTF-8")
end

function M.rewrite(text, active)
  active = active or steps
  if not mentions(text, active) then return text, nil, 0 end
  local lines = vim.split(text, "\n", { plain = true })
  local kept = 0
  local ok, result = pcall(function()
    local edits
    edits, kept = plan_lines(lines, active)
    if #edits == 0 then return text end
    check_bytes(text)
    local after = edited(lines, edits)
    check_result(lines, after, active)
    return table.concat(after, "\n")
  end)
  if ok then return result, nil, kept end
  return nil, reason_of(result)
end

local function base() return vim.fn.stdpath("data") .. "/straps/migrations" end

local function read(path)
  local file, err = io.open(path, "rb")
  if not file then return nil, err end
  local bytes = file:read("*a")
  file:close()
  return bytes
end

local function sync_folder(path)
  local fd = uv.fs_open(path, "r", 0)
  if not fd then return end
  uv.fs_fsync(fd)
  uv.fs_close(fd)
end

local function write_all(fd, bytes)
  local at = 0
  while at < #bytes do
    local count = assert(uv.fs_write(fd, at == 0 and bytes or bytes:sub(at + 1), at))
    assert(count > 0, "nothing was written")
    at = at + count
  end
  assert(uv.fs_fsync(fd))
end

local function set_other_time(path, time)
  for _, more in ipairs({ 2e-6, 1e-3, 1 }) do
    local wanted = time.sec + time.nsec / 1e9 + more
    assert(uv.fs_utime(path, wanted, wanted))
    local now = assert(uv.fs_stat(path)).mtime
    if now.sec ~= time.sec or now.nsec ~= time.nsec then return end
  end
  error("the file time cannot be changed", 0)
end

local function replace(path, bytes, opts)
  local fd, tmp = uv.fs_mkstemp(vim.fs.dirname(path) .. "/" .. vim.fs.basename(path):sub(1, 200) .. ".XXXXXX")
  assert(fd, tmp)
  local written
  local ok, err = pcall(function()
    write_all(fd, bytes)
    assert(uv.fs_fchmod(fd, opts.mode))
    assert(uv.fs_close(fd))
    fd = nil
    if opts.time then set_other_time(tmp, opts.time) end
    if opts.expected then assert(read(path) == opts.expected, "it changed meanwhile") end
    written = assert(uv.fs_stat(tmp))
    assert(uv.fs_rename(tmp, path))
  end)
  if fd then uv.fs_close(fd) end
  if not ok then
    uv.fs_unlink(tmp)
    error(err, 0)
  end
  sync_folder(vim.fs.dirname(path))
  return written
end

local function all_strings(list)
  if type(list) ~= "table" then return false end
  for key, value in pairs(list) do if type(key) ~= "number" or type(value) ~= "string" then return false end end
  return true
end

local function is_number(value) return type(value) == "number" and value > -math.huge and value < math.huge end

local function is_time(time) return type(time) == "table" and is_number(time.sec) and is_number(time.nsec) end

local function is_counts(counts)
  return type(counts) == "table" and is_number(counts.changed) and is_number(counts.failed) and is_number(counts.kept)
end

local RECORD_PARTS = {
  files = function(known) return is_time(known) and is_number(known.size) and all_strings(known.steps) end,
  restored = all_strings,
  named = function(reason) return type(reason) == "string" end,
}

local function read_record()
  local path = base() .. "/record.json"
  local text = read(path)
  local ok, data = pcall(vim.json.decode, text or uv.fs_stat(path) and "" or "{}")
  local is_whole = ok and type(data) == "table"
  local record = { damaged = is_whole and {} or { "record.json" } }
  for name, is_valid in vim.spairs(RECORD_PARTS) do
    record[name] = {}
    local part = is_whole and data[name] or nil
    if part ~= nil and type(part) ~= "table" then record.damaged[#record.damaged + 1] = name end
    for path, value in pairs(type(part) == "table" and part or {}) do
      if is_valid(value) then record[name][path] = value else record.damaged[#record.damaged + 1] = vim.fs.basename(tostring(path)) end
    end
  end
  record.waiting = is_whole and type(data.waiting) == "string" and data.waiting or nil
  local counts = is_whole and data.unreported or nil
  if is_counts(counts) then record.unreported = counts elseif counts ~= nil then record.damaged[#record.damaged + 1] = "unreported" end
  return record
end

local function name_damage(record)
  if #record.damaged == 0 then return end
  local what = "straps: skipped damaged entries of the migration record"
  vim.notify(state.fitting_notice({ what .. ": " .. table.concat(record.damaged, ", "), what }), vim.log.levels.WARN)
end

local function write_record(record)
  local filled = { version = 1, waiting = record.waiting, unreported = record.unreported }
  for _, name in ipairs({ "files", "restored", "named" }) do
    filled[name] = next(record[name]) and record[name] or vim.empty_dict()
  end
  replace(base() .. "/record.json", vim.json.encode(filled), { mode = 384 })
end

local function system_calls()
  local ffi = require("ffi")
  ffi.cdef(SYSTEM_CALLS)
  return ffi.C.flock, ffi.C.alarm
end

local function missing_call()
  local ok, err = pcall(system_calls)
  return not ok and reason_of(err) or nil
end

local function lock()
  local flock = system_calls()
  vim.fn.mkdir(base(), "p", 448)
  local fd = assert(uv.fs_open(base() .. "/lock", "a", 384))
  if flock(fd, 6) == 0 then return fd end
  uv.fs_close(fd)
end

local batch

local function new_batch()
  local root = base() .. "/backups"
  vim.fn.mkdir(root, "p", 448)
  local name, more = ("%s/%s-%d"):format(root, os.date("%Y%m%d-%H%M%S"), uv.os_getpid()), 1
  local dir = name
  while uv.fs_stat(dir) do dir, more = name .. "-" .. more, more + 1 end
  assert(uv.fs_mkdir(dir, 448))
  batch = { dir = dir, count = 0, kept = 0 }
  sync_folder(root)
end

local function need_space(dir, bytes)
  local disk = uv.fs_statfs(dir)
  assert(not disk or disk.bavail * disk.bsize > 2 * #bytes + SPARE_BYTES, "the disk is almost full")
end

local function backup(path, bytes)
  vim.fn.mkdir(base(), "p", 448)
  need_space(base(), bytes)
  if not (batch and uv.fs_stat(batch.dir)) then new_batch() end
  batch.count = batch.count + 1
  local name = ("%d-%s"):format(batch.count, vim.fs.basename(path):sub(-180))
  local fd = assert(uv.fs_open(batch.dir .. "/" .. name, "wx", 384))
  local ok, err = pcall(write_all, fd, bytes)
  uv.fs_close(fd)
  return name, not ok and err or nil
end

local function manifest_of(dir) return dir .. "/manifest.jsonl" end

local function cut_manifest(size)
  local fd = uv.fs_open(manifest_of(batch.dir), "r+", 384)
  if not fd then return end
  uv.fs_ftruncate(fd, size)
  uv.fs_close(fd)
end

local function manifest_size() return (uv.fs_stat(manifest_of(batch.dir)) or { size = 0 }).size end

local function note_backup(entry)
  local fd = assert(uv.fs_open(manifest_of(batch.dir), "a", 384))
  local line = "\n" .. vim.json.encode(entry) .. "\n"
  local count, err = uv.fs_write(fd, line, -1)
  local synced = uv.fs_fsync(fd)
  uv.fs_close(fd)
  assert(count == #line and synced, err or "the list of backups was not written")
  sync_folder(batch.dir)
end

local function forget_backup(name, size)
  if batch.kept == 0 then
    vim.fn.delete(batch.dir, "rf")
    batch = nil
    return
  end
  uv.fs_unlink(batch.dir .. "/" .. name)
  cut_manifest(size)
end

local function with_backup(path, bytes, facts, change, is_changed)
  local name, problem = backup(path, bytes)
  local size, is_noted = manifest_size(), false
  local sec, usec = uv.gettimeofday()
  local entry = vim.tbl_extend("force", facts, { path = path, file = name, before = vim.fn.sha256(bytes), made = sec + usec / 1e6 })
  local ok, err = pcall(function()
    if problem then error(problem, 0) end
    note_backup(entry)
    is_noted = true
    change()
  end)
  if ok or is_noted and is_changed() then batch.kept = batch.kept + 1 else forget_backup(name, size) end
  if not ok then error(err, 0) end
  return entry
end

local function note_saved(entry, bufnr)
  local options = vim.bo[bufnr]
  local ends = options.endofline or options.fixendofline and not options.binary
  local text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n") .. (ends and "\n" or "")
  if read(entry.path) ~= text then return end
  local size = manifest_size()
  if not pcall(note_backup, vim.tbl_extend("force", entry, { after = vim.fn.sha256(text) })) then cut_manifest(size) end
end

local function check_writable(path, stat)
  assert(uv.fs_access(path, "W"), "it is read-only")
  assert(uv.fs_access(vim.fs.dirname(path), "W"), "its folder is read-only")
  assert(stat.nlink == 1, "it has a second name on disk")
end

local function own_tools(path)
  local text, out = read(path .. ".tools.json"), {}
  local ok, data = pcall(vim.json.decode, text or "{}")
  for _, tool in ipairs(ok and type(data) == "table" and type(data.tools) == "table" and data.tools or {}) do
    if type(tool) == "table" and type(tool.name) == "string" then out[tool.name:gsub("^tool%.", "")] = true end
  end
  return out
end

local function still_defined(step)
  for old, change in pairs(step.tools) do
    if change.to ~= old and registry.get("tool." .. old) then return old end
  end
end

local function active_for(path, restored, bufnr)
  local own, undone = path ~= "" and own_tools(path) or {}, {}
  for _, id in ipairs(restored[path] or {}) do undone[id] = true end
  local out, waiting, held = {}, {}, nil
  local previous = registry.set_active_scope(bufnr)
  for _, step in ipairs(steps) do
    if not undone[step.id] then
      for old in pairs(step.tools) do if own[old] then held = "it defines its own tool " .. old end end
      local defined = not held and still_defined(step)
      if defined then waiting[#waiting + 1] = { step = step, tool = defined } else out[#out + 1] = step end
    end
  end
  registry.set_active_scope(previous)
  if held then return nil, held end
  return out, waiting
end

local function short(path) return vim.fs.basename(path) end

local function warn_once(path, reason)
  local key = path .. "\n" .. reason
  if warned[key] then return end
  warned[key] = true
  vim.notify(state.fitting_notice({
    ("straps: %s keeps old tool names: %s"):format(path == "" and "this session" or short(path), reason),
    "straps: old tool names stay: " .. reason,
  }), vim.log.levels.WARN)
end

local function kept_text(count)
  return ("%d old tool call%s stay%s unchanged, because numbers or repeated keys in the input would be lost"):format(
    count, count == 1 and "" or "s", count == 1 and "s" or "")
end

local function change_buffer(bufnr, path, active)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local edits, kept = plan_lines(lines, active)
  if #edits == 0 then return nil, kept end
  local wanted = edited(lines, edits)
  check_result(lines, wanted, active)
  local function shows(text) return vim.deep_equal(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), text) end
  local function change()
    vim.api.nvim_buf_call(bufnr, function() vim.cmd("let &l:undolevels = &l:undolevels") end)
    local problem
    for i = #edits, 1, -1 do
      local ok, err = pcall(vim.api.nvim_buf_set_lines, bufnr, edits[i].first - 1, edits[i].last, false, edits[i].lines)
      if not ok then problem = tostring(err):match("[^\n]*") end
    end
    if not problem then return end
    if not shows(wanted) then error(problem, 0) end
    local what = "straps: another plugin failed while a session got new tool names"
    vim.notify(state.fitting_notice({ what .. ": " .. reason_of(problem), what }), vim.log.levels.WARN)
  end
  local _, _, missing = uv.fs_stat(path)
  if vim.bo[bufnr].buftype ~= "" or path == "" or missing == "ENOENT" then
    change()
    return nil, kept
  end
  local on_disk = read(path)
  assert(on_disk, "its file cannot be read")
  check_bytes(on_disk)
  local entry = with_backup(path, on_disk, { steps = ids(active), time = assert(uv.fs_stat(path)).mtime }, change,
    function() return not shows(lines) end)
  return entry, kept
end

local function path_of(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  return name ~= "" and uv.fs_realpath(name) or name
end

local function change_open(bufnr, path, restored)
  local tick, was_saved, entry, kept = vim.api.nvim_buf_get_changedtick(bufnr), not vim.bo[bufnr].modified, nil, 0
  local ok, err = pcall(function()
    local function lines_of(first, last) return vim.api.nvim_buf_get_lines(bufnr, first - 1, last, false) end
    local edits, left = planned(state.list_blocks(bufnr), lines_of, steps)
    kept = left
    if #edits == 0 then return end
    local active, held = active_for(path, restored or read_record().restored, bufnr)
    if not active then error(held, 0) end
    entry, kept = change_buffer(bufnr, path, active)
  end)
  local is_changed = vim.api.nvim_buf_get_changedtick(bufnr) ~= tick
  if is_changed then
    state.persist(bufnr)
    if entry and was_saved and not vim.bo[bufnr].modified then note_saved(entry, bufnr) end
  end
  return ok, err, is_changed, kept
end

function M.check(bufnr)
  if #steps == 0 then return end
  local path = path_of(bufnr)
  local ok, err, is_changed, kept = change_open(bufnr, path)
  if not ok then return warn_once(path, reason_of(err)) end
  if is_changed and kept > 0 then warn_once(path, kept_text(kept)) end
end

local function peer_command()
  local script = debug.getinfo(1, "S").source:sub(2):gsub("migrations%.lua$", "migration_peers.lua")
  local command = { vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-n" }
  local address = vim.fn.tempname()
  if #address <= SOCKET_NAME_BYTES then vim.list_extend(command, { "--listen", address }) end
  return vim.list_extend(vim.list_extend(command, { "-l", script }), vim.fn.serverlist())
end

local function answer_of(result)
  local encoded = (result.stdout or ""):match("^ok (%S+)$")
  if result.code == 0 and encoded then
    local held = {}
    for _, name in ipairs(vim.mpack.decode(vim.base64.decode(encoded))) do held[uv.fs_realpath(name) or name] = true end
    return held
  end
  return nil, (result.stdout or ""):match("^no (.+)$")
end

function M.ask_peers(done)
  local asked, is_settled = "", false
  local function settle(held, problem)
    if is_settled then return end
    is_settled = true
    local last = asked:match(".*asking ([^\n]+)\n")
    done(held, problem or last and last .. ": no answer" or "the question to other Neovims failed")
  end
  local function note_asked(_, data) asked = asked .. (data or "") end
  local child = vim.system(peer_command(), { stderr = note_asked }, vim.schedule_wrap(function(result)
    local ok, held, problem = pcall(answer_of, result)
    settle(ok and held or nil, ok and problem or not ok and tostring(held) or nil)
  end))
  vim.defer_fn(function()
    if is_settled then return end
    child:kill(9)
    settle()
  end, PEER_TIMEOUT)
end

local function open_here()
  local out = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_is_loaded(buf) and vim.api.nvim_buf_get_name(buf) or ""
    if name:find("%.straps$") then out[uv.fs_realpath(name) or name] = buf end
  end
  for _, buf in ipairs(require("straps.loop").running_sessions()) do out[path_of(buf)] = buf end
  return out
end

local function ready_ids()
  return ids(vim.tbl_filter(function(step) return not still_defined(step) end, steps))
end

local function is_done(known, stat, wanted)
  if type(known) ~= "table" or known.size ~= stat.size or known.sec ~= stat.mtime.sec or known.nsec ~= stat.mtime.nsec then return false end
  return vim.iter(wanted):all(function(id) return vim.list_contains(known.steps, id) end)
end

local function note_done(record, path, stat, applied)
  record.files[path] = { size = stat.size, sec = stat.mtime.sec, nsec = stat.mtime.nsec, steps = applied }
  record.named[path] = nil
end

local function is_recent(stat) return stat.mtime.sec >= os.time() - DAY end

local function change_file(path, restored, is_chosen)
  local stat = assert(uv.fs_stat(path))
  if stat.type ~= "file" then fail("it is not a session file") end
  if is_recent(stat) and not is_chosen then return end
  local bytes = assert(read(path))
  if not mentions(bytes, steps) then return stat, 0 end
  local active, held = active_for(path, restored)
  if not active then
    local edits, kept = plan_lines(vim.split(bytes, "\n", { plain = true }), steps)
    if #edits == 0 then return stat, kept end
    error(held, 0)
  end
  local new, reason, kept = M.rewrite(bytes, active)
  if not new then fail(reason) end
  if new == bytes then return stat, kept end
  check_writable(path, stat)
  need_space(vim.fs.dirname(path), new)
  with_backup(path, bytes, { after = vim.fn.sha256(new), steps = ids(active), time = stat.mtime }, function()
    stat = replace(path, new, { mode = stat.mode % 4096, time = stat.mtime, expected = bytes })
  end, function() return read(path) ~= bytes end)
  return stat, kept, true
end

local pass, again, timer

local function write_progress()
  pass.record.unreported = { changed = pass.changed, failed = pass.failed, kept = pass.kept }
  write_record(pass.record)
end

local function finish()
  local ended = pass
  pass = nil
  ended.record.unreported = nil
  local ok, err = pcall(write_record, ended.record)
  uv.fs_close(ended.lock)
  local changed, failed, kept = ended.changed, ended.failed, ended.kept
  if changed + failed + kept > 0 then
    vim.notify(state.fitting_notice({
      ("straps: new tool names in %d saved session%s; %d session%s and %d call%s keep old names. See :checkhealth straps"):format(
        changed, changed == 1 and "" or "s", failed, failed == 1 and "" or "s", kept, kept == 1 and "" or "s"),
      ("straps: migrated %d, failed %d, calls left %d. :checkhealth straps"):format(changed, failed, kept),
    }), failed + kept > 0 and vim.log.levels.WARN or nil)
  end
  if not ok then
    vim.notify(state.fitting_notice({ "straps: no migration record: " .. reason_of(err) }), vim.log.levels.WARN)
  end
  if again then
    again = nil
    M.schedule()
  end
end

local function handle(path)
  local applied = ready_ids()
  local ok, stat, kept, is_changed = pcall(change_file, path, pass.record.restored)
  if ok and not stat then return end
  if ok then
    pass.changed, pass.kept = pass.changed + (is_changed and 1 or 0), pass.kept + kept
    return note_done(pass.record, path, stat, applied)
  end
  local _, _, missing = uv.fs_stat(path)
  if missing == "ENOENT" then return end
  local reason = reason_of(stat)
  if pass.record.named[path] ~= reason then pass.failed = pass.failed + 1 end
  pass.record.named[path] = reason
end

local function next_file(held)
  if pass.is_quitting then return end
  local path = table.remove(pass.files)
  if not path then return finish() end
  local ok, err = pcall(function()
    if not held[path] and not open_here()[path] then handle(path) end
    if #pass.files > 0 and #pass.files % FILES_PER_RECORD == 0 then write_progress() end
  end)
  if not ok then
    vim.notify(state.fitting_notice({ "straps: the migration stopped: " .. reason_of(err) }), vim.log.levels.WARN)
    pass.files = {}
  end
  vim.defer_fn(function() next_file(held) end, FILE_GAP)
end

local function candidates(record, wanted)
  local dir, out, listed = state.session_dir(), {}, {}
  for _, name in ipairs(dir and vim.fn.glob(vim.fn.escape(dir, "\\*?[{`$") .. "/*.straps", true, true) or {}) do
    local path = uv.fs_realpath(name)
    local stat = path and uv.fs_stat(path)
    if stat and stat.type == "file" and not listed[path] then
      listed[path] = true
      if not is_recent(stat) and not is_done(record.files[path], stat, wanted) then out[#out + 1] = path end
    end
  end
  for _, list in ipairs({ record.files, record.named }) do
    for path in pairs(list) do if not uv.fs_stat(path) then list[path] = nil end end
  end
  return out
end

function M.run()
  if pass then
    again = true
    return
  end
  local wanted = ready_ids()
  if #wanted == 0 or #vim.api.nvim_list_uis() == 0 or not registry.get("fn.provider") or missing_call() then return end
  local ok, held = pcall(lock)
  if not ok then
    vim.notify(state.fitting_notice({ "straps: saved sessions keep old tool names: " .. reason_of(held) }), vim.log.levels.WARN)
    return
  end
  if not held then return end
  local record = read_record()
  name_damage(record)
  local before = record.unreported or { changed = 0, failed = 0, kept = 0 }
  pass = { lock = held, record = record, changed = before.changed, failed = before.failed, kept = before.kept, files = {} }
  vim.api.nvim_create_autocmd("VimLeavePre", { group = vim.api.nvim_create_augroup("straps_migration_pass", { clear = true }),
    callback = function()
      if not pass then return end
      pass.is_quitting = true
      pcall(write_progress)
    end })
  record.waiting = nil
  local function wait_for(problem)
    if pass.is_quitting then return end
    record.waiting, pass.files = problem, {}
    finish()
  end
  local started, err = pcall(function()
    pass.files = candidates(record, wanted)
    if #pass.files == 0 then return finish() end
    M.ask_peers(function(open, problem)
      if not open then return wait_for(problem) end
      next_file(open)
    end)
  end)
  if not started and pass then wait_for(reason_of(err)) end
end

function M.running() return pass ~= nil end

local function refuse_own_tools()
  for i = #steps, 1, -1 do
    for old in vim.spairs(steps[i].tools) do
      if registry.is_default("tool." .. old) then
        vim.notify(("straps: refused the migration step %s: %s is a tool of Straps"):format(steps[i].id, old), vim.log.levels.ERROR)
        table.remove(steps, i)
        break
      end
    end
  end
end

function M.schedule()
  refuse_own_tools()
  if #steps == 0 then return end
  if timer and not timer:is_closing() then timer:close() end
  timer = nil
  if #vim.api.nvim_list_uis() == 0 then
    vim.api.nvim_create_autocmd("UIEnter", { group = vim.api.nvim_create_augroup("straps_migrations", { clear = true }), once = true,
      callback = function() M.schedule() end })
    return
  end
  timer = vim.defer_fn(M.run, 1000)
end

local function damage_of(entry, dir)
  if type(entry) ~= "table" or type(entry.path) ~= "string" then return "no path" end
  local is_valid = type(entry.file) == "string" and entry.file == vim.fs.basename(entry.file) and type(entry.before) == "string"
    and (entry.after == nil or type(entry.after) == "string") and is_number(entry.made) and is_time(entry.time)
    and all_strings(entry.steps)
  if not is_valid then return short(entry.path) end
  if (uv.fs_stat(dir .. "/" .. entry.file) or {}).type ~= "file" then return short(entry.path) .. ", its copy is missing" end
end

local function add_new(list, more)
  for _, one in ipairs(more) do if not vim.list_contains(list, one) then list[#list + 1] = one end end
end

local function runs_of(dir)
  local runs, latest, count, damaged = { {} }, {}, {}, {}
  local number = 1
  for gap, line in (read(manifest_of(dir)) or ""):gmatch("(\n*)([^\n]+)") do
    number = number + #gap
    local ok, entry = pcall(vim.json.decode, line)
    local damage = not ok and "no JSON" or damage_of(entry, dir)
    if damage then
      damaged[#damaged + 1] = ("line %d of manifest.jsonl is damaged (%s)"):format(number, damage)
    else
      local run = latest[entry.path]
      if not run or run.last_file ~= entry.file and run.tail ~= entry.before then
        run = vim.tbl_extend("force", entry, { hashes = { [entry.before] = true }, steps = {} })
        latest[entry.path], count[entry.path] = run, (count[entry.path] or 0) + 1
        runs[count[entry.path]] = runs[count[entry.path]] or {}
        table.insert(runs[count[entry.path]], run)
      end
      run.tail, run.last_file = entry.after, entry.file
      if entry.after then run.hashes[entry.after] = true end
      add_new(run.steps, entry.steps)
    end
  end
  return runs, damaged
end

function M.backups()
  local out, root = {}, base() .. "/backups"
  for name, kind in vim.fs.dir(root) do
    if kind == "directory" then
      local dir, size = root .. "/" .. name, 0
      for file in vim.fs.dir(dir) do size = size + (uv.fs_stat(dir .. "/" .. file) or { size = 0 }).size end
      local runs, damaged = runs_of(dir)
      for i, entries in ipairs(runs) do
        out[#out + 1] = { name = i == 1 and name or name .. "/" .. i, folder = name, number = i, dir = dir, size = i == 1 and size or 0,
          entries = entries, damaged = i == 1 and damaged or {} }
      end
    end
  end
  table.sort(out, function(a, b) return a.folder > b.folder or a.folder == b.folder and a.number > b.number end)
  return out
end

local function later_of(entry, all)
  local later = {}
  for _, one in ipairs(all) do
    for _, other in ipairs(one.entries) do
      if other.path == entry.path and other.made > entry.made then later[#later + 1] = { entry = other, name = one.name } end
    end
  end
  table.sort(later, function(a, b) return a.entry.made < b.entry.made end)
  return later
end

local function names_with_work(entry, later)
  local names, tail = {}, entry.tail
  for _, one in ipairs(later) do
    if one.entry.before ~= tail then names[#names + 1] = one.name end
    tail = one.entry.tail
  end
  return names
end

local function restore_entry(entry, dir, record, later, is_forced)
  if open_here()[entry.path] then return nil, "it is open" end
  local now = read(entry.path)
  if not now then return nil, uv.fs_stat(entry.path) and "it cannot be read" or "it was deleted" end
  local hash, stat = vim.fn.sha256(now), assert(uv.fs_stat(entry.path))
  if hash ~= entry.before then
    check_writable(entry.path, stat)
    if not entry.hashes[hash] and not is_forced then return nil, names_with_work(entry, later) end
  end
  local undone = vim.list_slice(record.restored[entry.path] or {})
  add_new(undone, entry.steps)
  for _, one in ipairs(later) do add_new(undone, one.entry.steps) end
  local old = assert(read(dir .. "/" .. entry.file))
  assert(vim.fn.sha256(old) == entry.before, "its backup is damaged")
  record.restored[entry.path], record.files[entry.path] = undone, nil
  write_record(record)
  if hash == entry.before then return true end
  local function put() replace(entry.path, old, { mode = stat.mode % 4096, time = entry.time, expected = now }) end
  local function is_changed() return read(entry.path) ~= now end
  if entry.hashes[hash] then put() else
    with_backup(entry.path, now, { after = entry.before, steps = {}, time = stat.mtime }, put, is_changed)
  end
  return true
end

function M.restore(name, only)
  local chosen
  local held = not pass and lock()
  assert(held, "straps: " .. BUSY)
  local all = M.backups()
  for _, one in ipairs(all) do if one.name == name then chosen = one end end
  if not chosen then uv.fs_close(held) end
  assert(chosen, "straps: there is no backup " .. tostring(name))
  batch = nil
  local record, count, left, used = read_record(), 0, only and {} or vim.list_slice(chosen.damaged), {}
  if not only then name_damage(record) end
  for _, entry in ipairs(chosen.entries) do
    if not only or only[entry.path] then
      local ok, done, reason = pcall(restore_entry, entry, chosen.dir, record, later_of(entry, all), only ~= nil)
      if ok and done then
        count = count + 1
      elseif ok and type(reason) == "table" then
        used[entry.path] = reason
      else
        left[#left + 1] = short(entry.path) .. ": " .. (ok and reason or reason_of(done))
      end
    end
  end
  uv.fs_close(held)
  return count, left, used
end

local function used_lines(used)
  local lines = {}
  for path, names in vim.spairs(used) do
    lines[#lines + 1] = short(path) .. (#names > 0 and ": later work is in the backup " .. table.concat(names, ", ") or "")
  end
  return lines
end

local function ask_about(used)
  local lines = used_lines(used)
  local shown = table.concat(vim.list_slice(lines, 1, 10), "\n") .. (#lines > 10 and ("\nand %d more"):format(#lines - 10) or "")
  local question = "These sessions were changed after this migration, or a write was interrupted:\n\n%s\n\n"
    .. "Put the text from before the migration back? Straps keeps a copy of the present text."
  return vim.fn.confirm(question:format(shown), "&Yes\n&No", 2) == 1
end

function M.restore_command(name)
  local function run(wanted)
    local ok, count, left, used = pcall(M.restore, wanted)
    if not ok then return vim.notify(reason_of(count), vim.log.levels.ERROR) end
    if next(used) and ask_about(used) then
      local more, others
      ok, more, others = pcall(M.restore, wanted, used)
      if not ok then return vim.notify(reason_of(more), vim.log.levels.ERROR) end
      count, used = count + more, {}
      vim.list_extend(left, others)
    end
    for _, line in ipairs(used_lines(used)) do left[#left + 1] = "changed since then: " .. line end
    vim.notify(("straps: restored %d session%s%s"):format(count, count == 1 and "" or "s",
      #left > 0 and ". Skipped:\n" .. table.concat(left, "\n") or ""), #left > 0 and vim.log.levels.WARN or nil)
  end
  if name and name ~= "" then return run(name) end
  local list = M.backups()
  if #list == 0 then return vim.notify("straps: no session was changed by a migration") end
  vim.ui.select(list, { prompt = "Restore the sessions of", format_item = function(one)
    return ("%s  (%d session%s)"):format(one.name, #one.entries, #one.entries == 1 and "" or "s")
  end }, function(one) if one then run(one.name) end end)
end

local function split_marks(marks)
  local known, unknown = {}, {}
  for _, id in ipairs(marks or {}) do
    local list = vim.list_contains(ids(steps), id) and known or unknown
    list[#list + 1] = id
  end
  return known, unknown
end

local UNAVAILABLE = {
  running = "a run is active. Wait for its end or stop it with :StrapsStop",
  context = "a context operation is active",
  fault = "a context transaction requires reconciliation",
}

local function refuse_unavailable(bufnr)
  if not bufnr then return end
  local is_free, reason = require("straps.loop").can_start(bufnr)
  if not is_free then fail(UNAVAILABLE[reason]) end
end

local function buffer_of(target)
  if target.bufnr and vim.api.nvim_buf_is_loaded(target.bufnr) then return target.bufnr end
  return open_here()[target.path]
end

local function steps_that_wait(path, bufnr, restored)
  local lines = bufnr and vim.api.nvim_buf_get_lines(bufnr, 0, -1, false) or vim.split(assert(read(path)), "\n", { plain = true })
  local _, waiting = active_for(path, restored, bufnr)
  return vim.tbl_filter(function(one)
    local ok, edits = pcall(plan_lines, lines, { one.step })
    return not ok or #edits > 0
  end, type(waiting) == "table" and waiting or {})
end

local function migrate_one(target, record, open)
  local bufnr = buffer_of(target)
  if bufnr then target.path = path_of(bufnr) end
  local path = target.path
  refuse_unavailable(bufnr)
  if open[path] then fail("another Neovim has it open") end
  local _, unknown = split_marks(record.restored[path])
  local restored, result, stat = { [path] = unknown }, { unknown = unknown }, nil
  if bufnr then
    local conflict = state.save_conflict(bufnr)
    if conflict then fail(conflict) end
    local ok, err
    ok, err, result.is_changed, result.kept = change_open(bufnr, path, restored)
    if not ok then error(err, 0) end
    result.is_unsaved = result.is_changed and path ~= "" and vim.bo[bufnr].buftype == "" and vim.bo[bufnr].modified
  else
    stat, result.kept, result.is_changed = change_file(path, restored, true)
  end
  result.waiting = steps_that_wait(path, bufnr, restored)
  record.restored[path], record.files[path], record.named[path] = #unknown > 0 and unknown or nil, nil, nil
  if stat then note_done(record, path, stat, ready_ids()) end
  return result
end

function M.migrate(targets, done)
  if pass then return done(nil, BUSY) end
  local function change_all(open, problem)
    if not open then return done(nil, "not every other Neovim answered: " .. problem) end
    local ok, held = pcall(function() return not pass and lock() end)
    if not ok or not held then return done(nil, ok and BUSY or reason_of(held)) end
    local record = read_record()
    name_damage(record)
    local results = vim.tbl_map(function(target)
      local is_done_here, result = pcall(migrate_one, target, record, open)
      return is_done_here and result or { reason = reason_of(result) }
    end, targets)
    local is_written, err = pcall(write_record, record)
    uv.fs_close(held)
    done(results, not is_written and "no migration record: " .. reason_of(err) or nil)
  end
  local started, err = pcall(M.ask_peers, change_all)
  if not started then done(nil, reason_of(err)) end
end

local function result_text(target, result)
  local name = target.path == "" and "this session" or short(target.path)
  if result.reason then return name .. " was not migrated: " .. result.reason, true end
  local notes = {}
  if result.is_unsaved then notes[#notes + 1] = "only the buffer has the change, because the file could not be saved" end
  if result.kept > 0 then notes[#notes + 1] = kept_text(result.kept) end
  for _, one in ipairs(result.waiting) do
    notes[#notes + 1] = ("the step %s waits, because the tool %s is still defined"):format(one.step.id, one.tool)
  end
  if #result.unknown > 0 then
    notes[#notes + 1] = "no loaded plugin registers the restored step " .. table.concat(result.unknown, ", ")
  end
  local head = result.is_changed and " has new tool names" or #notes > 0 and " was not changed" or " has nothing to migrate"
  return name .. head .. (#notes > 0 and ": " .. table.concat(notes, "; ") or ""), #notes > 0 or not result.is_changed
end

local function note_in_messages(text)
  local options = { more = vim.o.more, messagesopt = vim.o.messagesopt }
  vim.o.more, vim.o.messagesopt = false, options.messagesopt:gsub("hit%-enter", "wait:0")
  vim.api.nvim_echo({ { text } }, true, {})
  vim.cmd.redraw()
  for name, value in pairs(options) do vim.o[name] = value end
end

local function show(text, short, level)
  local shown = state.fitting_notice(text:find("\n") and { short } or { text, short })
  if shown ~= text then note_in_messages(text) end
  vim.notify(shown, level)
end

local function show_results(targets, results, problem, is_all)
  if not results then
    return show("straps: nothing was migrated: " .. problem, "straps: nothing was migrated. :messages has the reason", vim.log.levels.WARN)
  end
  local lines, changed = {}, 0
  for i, result in ipairs(results) do
    local text, is_notable = result_text(targets[i], result)
    if result.is_changed then changed = changed + 1 end
    if is_notable or not is_all then lines[#lines + 1] = text end
  end
  if is_all then
    table.insert(lines, 1, ("new tool names in %d of %d restored session%s"):format(changed, #targets, #targets == 1 and "" or "s"))
  end
  if problem then lines[#lines + 1] = problem end
  local is_plain = #lines == 1 and (is_all or results[1].is_changed)
  local head = is_all and lines[1] or changed == 1 and "new tool names in the session" or "the session was not changed"
  show("straps: " .. table.concat(lines, "\n"), ("straps: %s. See :messages"):format(head), not is_plain and vim.log.levels.WARN or nil)
end

local function restored_targets()
  local out = {}
  for path, marks in vim.spairs(read_record().restored) do
    if #split_marks(marks) > 0 and uv.fs_stat(path) then out[#out + 1] = { path = path } end
  end
  return out
end

local function migrate_and_show(targets, is_all)
  M.migrate(targets, function(results, problem) show_results(targets, results, problem, is_all) end)
end

function M.migrate_command(chosen)
  if #steps == 0 then return vim.notify("straps: no plugin has registered a migration") end
  local target = { bufnr = chosen.bufnr, path = chosen.bufnr and path_of(chosen.bufnr) or uv.fs_realpath(chosen.path) or chosen.path }
  local ok, err = pcall(refuse_unavailable, buffer_of(target))
  if not ok then return show_results({ target }, { { reason = reason_of(err) } }) end
  migrate_and_show({ target })
end

function M.migrate_restored_command()
  if #steps == 0 then return vim.notify("straps: no plugin has registered a migration") end
  local targets = restored_targets()
  if #targets == 0 then return vim.notify("straps: no restored session waits for a registered migration") end
  local question = ("Give %d restored session%s the new tool names again? Straps copies each file first."):format(
    #targets, #targets == 1 and "" or "s")
  if vim.fn.confirm(question, "&Yes\n&No", 2) == 1 then migrate_and_show(targets, true) end
end

local function old_names()
  local out = {}
  for _, step in ipairs(steps) do
    for name, change in pairs(step.tools) do if change.to ~= name then out[#out + 1] = name end end
  end
  table.sort(out)
  return out
end

function M.status()
  local record, defined = read_record(), {}
  for _, step in ipairs(steps) do defined[#defined + 1] = still_defined(step) end
  return { steps = ids(steps), waiting = record.waiting, named = record.named, damaged = record.damaged, defined = defined,
    missing_call = missing_call(), old_names = old_names(), folder = base() .. "/backups" }
end

function M.names_old(text)
  for _, name in ipairs(old_names()) do if names_word(text, name) then return name end end
end

return M
