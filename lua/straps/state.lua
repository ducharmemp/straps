-- straps.state: the transcript buffer format. One session = one buffer; the
-- buffer is canonical state. Owns the block grammar, escaping, and the
-- parse to Anthropic-shaped messages. Buffer mutations assume the main loop
-- (callers schedule as needed).

local completion = require("straps.completion")
local registry = require("straps.registry")
local since_you_left = require("straps.since_you_left")
local uv = vim.uv

local M = {}

local MARKER_PREFIX = "%%[straps:"
local ESC_PREFIX = "%%[[esc]]"
local PREFIX_BYTE = MARKER_PREFIX:byte(1)
assert(ESC_PREFIX:byte(1) == PREFIX_BYTE, "straps.state: ESC_PREFIX and MARKER_PREFIX must share a first byte")
local KINDS = {
  system = true,
  user = true,
  assistant = true,
  tool_use = true,
  tool_result = true,
}
local item_kinds = {
  assistant_message = {},
  assistant_commentary = { phase = "commentary" },
  assistant_final_answer = { phase = "final_answer" },
  assistant_null = { phase = vim.NIL },
}

function M.has_visible_text(text)
  return type(text) == "string" and text:find("%S") ~= nil
end

function M.marker_kind(kind, attrs)
  if kind ~= "assistant" or not attrs then return kind end
  for name, item in pairs(item_kinds) do
    if attrs.phase == item.phase then return name end
  end
  return "assistant_message"
end
M.HANDOFF_HEADING = "Historical handoff:"
M.PREDECESSOR_LABEL = "[straps] Predecessor session path: "
local DRAFT_MARKER = "%%[straps:draft]%%"
local drafts = {}
local watched = {}
local block_changes = {}

local function first_marker(bufnr, first, last)
  local offset = vim.api.nvim_buf_get_offset(bufnr, first)
  for row = first, last - 1 do
    local following = vim.api.nvim_buf_get_offset(bufnr, row + 1)
    if following - offset <= #DRAFT_MARKER + 2 and vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] == DRAFT_MARKER then
      return row
    end
    offset = following
  end
end

local function find_draft(bufnr, crossed)
  local lines = vim.api.nvim_buf_line_count(bufnr)
  local row = first_marker(bufnr, 0, lines)
  drafts[bufnr] = { separators = { row }, start = row and row + 1, lines = lines, found = true, crossed = crossed }
end

local function moved_row(row, first, old_last, new_last)
  if first >= row then return row end
  return new_last - math.min(old_last - row, new_last - first)
end

local function undoing(bufnr) return vim.fn.undotree(bufnr).synced == 1 end

local function apply_change(bufnr, draft, first, old_last, new_last)
  local inserted, lines = first_marker(bufnr, first, new_last), vim.api.nvim_buf_line_count(bufnr)
  if first == 0 and new_last == lines and (inserted or undoing(bufnr)) then
    local crossed = draft.crossed or not inserted
    return { separators = { inserted }, start = inserted and inserted + 1, lines = lines, found = true, crossed = crossed }
  end
  local separators, count = {}, #draft.separators
  for _, row in ipairs(draft.separators) do
    if row < first then separators[#separators + 1] = row end
    if row >= old_last then separators[#separators + 1] = row + new_last - old_last end
  end
  local start = draft.start and moved_row(draft.start, first, old_last, new_last)
  local removed = count > 0 and draft.separators[count] >= first and draft.separators[count] < old_last
  local separator = separators[#separators]
  local limit = separator or start
  local accepted = inserted and (removed or not limit or inserted <= limit
    or (not separator and first <= start and undoing(bufnr)))
  local found = draft.found
  if accepted then
    found = found and undoing(bufnr)
  elseif inserted and not separator then
    found = found or undoing(bufnr)
  end
  if accepted then separators[#separators + 1] = inserted end
  separator = separators[#separators]
  if removed and not separator and draft.found and undoing(bufnr) and first_marker(bufnr, new_last, lines) then start = nil end
  local lost = start and not separator and first == old_last and first == draft.start and undoing(bufnr)
  local crossed = draft.crossed or lost
  if crossed and not separator and start and first <= start and start <= new_last and undoing(bufnr) then start = nil end
  if start and not separator and count == 0 and first < draft.start and draft.start < old_last and old_last ~= new_last then
    crossed = true
  end
  return {
    separators = separators,
    start = separator and separator + 1 or start,
    lines = lines,
    found = found,
    crossed = crossed,
  }, not accepted and inserted or nil
end

local function is_damaged_marker(text)
  for kept = 0, #text do
    if text:sub(1, kept) == DRAFT_MARKER:sub(1, kept) and text:sub(kept + 1) == DRAFT_MARKER:sub(#DRAFT_MARKER - #text + kept + 1) then
      return true
    end
  end
  return false
end

local function replace_line(bufnr, row, lines, cursor_after)
  local cursors = {}
  for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
    local cursor = vim.api.nvim_win_get_cursor(win)
    if cursor[1] == row + 1 then cursors[win] = cursor_after(cursor[2]) end
  end
  vim.api.nvim_buf_set_lines(bufnr, row, row + 1, false, lines)
  local count = vim.api.nvim_buf_line_count(bufnr)
  for win, cursor in pairs(cursors) do vim.api.nvim_win_set_cursor(win, { math.min(row + cursor[1], count), cursor[2] }) end
end

local function insert_marker(bufnr, start)
  if start > 0 then
    local prev = vim.api.nvim_buf_get_lines(bufnr, start - 1, start, false)[1]
    vim.api.nvim_buf_set_text(bufnr, start - 1, #prev, start - 1, #prev, { "", DRAFT_MARKER })
  else
    vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { DRAFT_MARKER })
  end
end

local function joined_marker(bufnr, row)
  local text = row >= 0 and vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1]
  if not text or text == DRAFT_MARKER then return text end
  return text, text:find(DRAFT_MARKER, 1, true)
end

local function restore_on_line(bufnr, start, replaced)
  local text, from, to = joined_marker(bufnr, start)
  if from or (replaced and text and is_damaged_marker(text)) then
    local kept = from and text:sub(1, from - 1) .. text:sub(to + 1) or ""
    replace_line(bufnr, start, kept == "" and { DRAFT_MARKER } or { DRAFT_MARKER, kept }, function(column)
      return { 2, math.max(0, math.min(from and column >= to and column - #DRAFT_MARKER or column, #kept)) }
    end)
    return
  end
  text, from, to = joined_marker(bufnr, start - 1)
  if not from then return insert_marker(bufnr, start) end
  local above, below = text:sub(1, from - 1), text:sub(to + 1)
  replace_line(bufnr, start - 1, below == "" and { above, DRAFT_MARKER } or { above, DRAFT_MARKER, below }, function(column)
    if column >= to then return { 3, column - to } end
    return { 1, math.min(column, #above) }
  end)
end

local draft_start

local function open_empty_draft(bufnr)
  local row = vim.api.nvim_buf_line_count(bufnr)
  local _, marker = draft_start(bufnr)
  if marker ~= row - 1 then return end
  vim.api.nvim_buf_set_lines(bufnr, row, row, false, { "" })
  for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
    if vim.api.nvim_win_get_cursor(win)[1] >= row - 1 then vim.api.nvim_win_set_cursor(win, { row + 1, 0 }) end
  end
end

local function restore_marker(bufnr)
  local draft = drafts[bufnr]
  if not draft or not draft.removal or not vim.api.nvim_buf_is_loaded(bufnr) then return end
  local mode = vim.api.nvim_get_mode().mode
  if vim.api.nvim_get_current_buf() == bufnr and (mode:find("^[iR]") or mode:find("^ni")) then
    vim.api.nvim_create_autocmd("InsertLeave", { buffer = bufnr, once = true,
      callback = function() vim.schedule(function() restore_marker(bufnr) end) end })
    return
  end
  local replaced = draft.removal.replaced
  draft.removal = nil
  local start, row = draft_start(bufnr)
  if not start or row or not vim.bo[bufnr].modifiable then return end
  vim.api.nvim_buf_call(bufnr, function()
    vim.cmd("undojoin")
    restore_on_line(bufnr, start, replaced)
    open_empty_draft(bufnr)
  end)
end

local function follow_change(bufnr, tick, first, old_last, new_last)
  local before = drafts[bufnr]
  if not before then return end
  local insertion = before.insertion
  before.insertion = nil
  if insertion and insertion.tick == tick - 1 and new_last == first and (not insertion.seq or insertion.seq == vim.fn.undotree(bufnr).seq_last) then
    if old_last == insertion.first then
      drafts[bufnr] = apply_change(bufnr, insertion.before, first, old_last, first + insertion.count)
      return
    elseif first == insertion.first + insertion.count then
      drafts[bufnr] = apply_change(bufnr, insertion.before, insertion.first, insertion.first + old_last - first, first)
      return
    end
  else
    insertion = nil
  end
  local draft, marker = apply_change(bufnr, before, first, old_last, new_last)
  if insertion and insertion.marker and before.separators[1] and not draft.separators[1] then
    local row = insertion.marker < first and insertion.marker or insertion.marker + new_last - old_last
    draft.separators, draft.start = { row }, row + 1
  end
  if old_last == first then
    local seq = before.start and first >= before.start and vim.fn.undotree(bufnr).seq_last
    draft.insertion = { seq = seq, tick = tick, first = first, count = new_last - first, marker = marker, before = before }
  end
  local removal = not draft.separators[1] and not undoing(bufnr) and before.removal or nil
  if before.separators[1] and not draft.separators[1] and draft.start and not undoing(bufnr) then
    local replaced = first == before.separators[#before.separators] and new_last > first
    if replaced then draft.start = first end
    removal = { replaced = replaced }
    vim.schedule(function() restore_marker(bufnr) end)
  end
  draft.removal = removal
  drafts[bufnr] = draft
end

function draft_start(bufnr)
  if not watched[bufnr] then
    watched[bufnr] = vim.api.nvim_buf_attach(bufnr, false, {
      on_lines = function(_, buf, tick, first, old_last, new_last)
        local seen = block_changes[buf]
        if seen then
          if tick ~= seen.tick + 1 then seen.gap = true end
          seen.tick, seen.first = tick, math.min(seen.first or first, first)
        end
        follow_change(buf, tick, first, old_last, new_last)
        completion.lines_changed(buf, first, old_last, new_last)
      end,
      on_reload = function(_, buf) find_draft(buf, drafts[buf] and drafts[buf].crossed) end,
      on_detach = function(_, buf) watched[buf], drafts[buf], block_changes[buf] = nil, nil, nil end,
    })
  end
  if not drafts[bufnr] then find_draft(bufnr) end
  local draft = drafts[bufnr]
  local row, start = draft.separators[#draft.separators], draft.start
  local added = vim.api.nvim_buf_line_count(bufnr) - draft.lines
  if added == 0 or not start then return start, row end
  for _, candidate in ipairs(row and { row + math.min(added, 0), row + math.max(added, 0) } or {}) do
    if vim.api.nvim_buf_get_lines(bufnr, math.max(candidate, 0), candidate + 1, false)[1] == DRAFT_MARKER then
      return candidate + 1, candidate
    end
  end
  return math.max(start + added, 0)
end

vim.api.nvim_create_autocmd("BufReadPost", {
  callback = function(ev)
    drafts[ev.buf] = nil
    if vim.b[ev.buf].straps_session or vim.bo[ev.buf].filetype == "straps" then draft_start(ev.buf) end
  end,
})

local close_pending = {}
local saved_files = {}
local unloaded_runs = {}

local function buffer_number(bufnr)
  return bufnr == 0 and vim.api.nvim_get_current_buf() or bufnr
end

local function file_stamp(path)
  local st = uv.fs_stat(path)
  return { path = path, size = st and st.size, sec = st and st.mtime.sec, nsec = st and st.mtime.nsec }
end

local function show_save_state()
  pcall(vim.cmd, "redrawstatus!")
end

local function read_bytes(path)
  local file = io.open(path, "rb")
  if not file then return nil end
  local bytes = file:read("*a")
  file:close()
  return bytes
end

local line_ends = { unix = "\n", dos = "\r\n", mac = "\r" }
local UTF8_BOM = "\239\187\191"

function M.unix_text(text, fileformat)
  if fileformat == "mac" then return (text:gsub("[\r\n]", { ["\r"] = "\n", ["\n"] = "\r" })) end
  if fileformat == "dos" then return (text:gsub("\r\n", "\n")) end
  return text
end

local function file_ends(bufnr, written)
  local bo = vim.bo[bufnr]
  local line_end = bo.binary and "\n" or line_ends[bo.fileformat]
  local ended = bo.endofline or (written and bo.fixendofline and not bo.binary)
  return bo.bomb and not bo.binary and UTF8_BOM or "", line_end, ended and line_end or ""
end

local function joined_lines(bufnr, first, last, line_end)
  local text = table.concat(vim.api.nvim_buf_get_lines(bufnr, first, last, false), line_end == "\r" and "\n" or line_end)
  if line_end == "\r" then return M.unix_text(text, "mac") end
  return text
end

local function buffer_bytes(bufnr, written)
  local head, line_end, tail = file_ends(bufnr, written)
  return head .. joined_lines(bufnr, 0, -1, line_end) .. tail
end

function M.live_bytes(bufnr)
  if vim.api.nvim_buf_line_count(bufnr) == 1 and vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1] == ""
    and vim.api.nvim_buf_call(bufnr, function() return vim.fn.wordcount().bytes end) == 0 then return "" end
  return buffer_bytes(bufnr)
end
function M.written_bytes(bufnr)
  return buffer_bytes(bufnr, true)
end

local function saved_ends(bufnr)
  local known = saved_files[bufnr]
  if known and known.path == vim.api.nvim_buf_get_name(bufnr) then return known.head, known.line_end end
  return file_ends(bufnr)
end

function M.saved_fileformat(bufnr)
  local _, line_end = saved_ends(bufnr)
  return line_end == "\r\n" and "dos" or line_end == "\r" and "mac" or "unix"
end

function M.saved_byte_order_mark(bufnr)
  return (saved_ends(bufnr)) ~= ""
end

function M.saved_transcript_text(bufnr, bytes)
  if type(bytes) ~= "string" then return nil end
  local head = saved_ends(bufnr)
  if vim.startswith(bytes, head) then bytes = bytes:sub(#head + 1) end
  return M.unix_text(bytes, M.saved_fileformat(bufnr))
end

local CHUNK_LINES = 256
local first_changed_row = {}

local function track_changes(bufnr)
  vim.api.nvim_buf_attach(bufnr, false, {
    on_lines = function(_, buf, _, row) first_changed_row[buf] = math.min(first_changed_row[buf] or 0, row) end,
    on_reload = function(_, buf) first_changed_row[buf] = 0 end,
    on_detach = function(_, buf) first_changed_row[buf] = nil end,
  })
end

local function written_chunks(bufnr, line_end)
  local known, changed = saved_files[bufnr], first_changed_row[bufnr]
  local chunks = known and known.chunks
  if not changed then track_changes(bufnr) end
  if not changed or not chunks or known.line_end ~= line_end then chunks, changed = {}, 0 end
  first_changed_row[bufnr] = math.huge
  local count = vim.api.nvim_buf_line_count(bufnr)
  for row = math.floor(changed / CHUNK_LINES) * CHUNK_LINES, count - 1, CHUNK_LINES do
    chunks[row / CHUNK_LINES + 1] = joined_lines(bufnr, row, row + CHUNK_LINES, line_end)
  end
  for i = #chunks, math.ceil(count / CHUNK_LINES) + 1, -1 do chunks[i] = nil end
  return chunks
end

local function recorded_bytes(record)
  if record.chunks then return record.head .. table.concat(record.chunks, record.line_end) .. record.tail end
  return record.bytes
end

local function record_file(bufnr, stamp, size)
  if size and stamp.size ~= size then stamp.sec = nil end
  saved_files[bufnr] = stamp
  if vim.b[bufnr].straps_save_error ~= nil then
    vim.b[bufnr].straps_save_error = nil
    show_save_state()
  end
end

local function record_bytes(bufnr, stamp, bytes)
  stamp.bytes = bytes
  record_file(bufnr, stamp, bytes and #bytes)
end

function M.note_saved(bufnr)
  bufnr = buffer_number(bufnr)
  local stamp = file_stamp(vim.api.nvim_buf_get_name(bufnr))
  stamp.head, stamp.line_end, stamp.tail = file_ends(bufnr, true)
  stamp.chunks = written_chunks(bufnr, stamp.line_end)
  local size = #stamp.head + #stamp.tail + #stamp.line_end * (#stamp.chunks - 1)
  for _, chunk in ipairs(stamp.chunks) do size = size + #chunk end
  if stamp.size == #stamp.head and size == #stamp.head + #stamp.line_end then
    stamp.chunks = nil
    return record_bytes(bufnr, stamp, stamp.head)
  end
  record_file(bufnr, stamp, size)
end

local function fitting_notice(texts)
  for _, text in ipairs(texts) do
    if vim.fn.strdisplaywidth(text) <= vim.v.echospace then return text end
  end
  return vim.fn.strcharpart(texts[#texts], 0, math.max(1, vim.v.echospace - 1)) .. "…"
end

M.fitting_notice = fitting_notice

local function predecessor_line(lines)
  for i, line in ipairs(lines) do
    if vim.startswith(line, M.PREDECESSOR_LABEL) and lines[i - 1] == "%%[straps:user]%%" then return line end
  end
end

local function loaded_undofile(path)
  local undodir = vim.go.undodir
  for entry in (undodir:gsub("\\,", "\0") .. ","):gmatch(" *([^,]*),") do
    if vim.fn.isdirectory((entry:gsub("%z", ","))) == 1 then
      vim.go.undodir = entry:gsub("%z", "\\,")
      local ok, undofile = pcall(vim.fn.undofile, path)
      vim.go.undodir = undodir
      assert(ok, undofile)
      if vim.fn.filereadable(undofile) == 1 then return undofile end
    end
  end
end

local function oldest_saved_lines(lines, undofile, entries)
  local scratch = vim.api.nvim_create_buf(false, true)
  vim.bo[scratch].modifiable = true
  local ok, oldest = pcall(vim.api.nvim_buf_call, scratch, function()
    vim.api.nvim_buf_set_lines(scratch, 0, -1, false, lines)
    vim.cmd("silent rundo " .. vim.fn.fnameescape(undofile))
    if not vim.deep_equal(vim.fn.undotree().entries, entries) then return end
    vim.cmd("silent undo 0")
    return vim.api.nvim_buf_get_lines(scratch, 0, -1, false)
  end)
  vim.api.nvim_buf_delete(scratch, { force = true })
  return ok and oldest or nil
end

local function clear_undo(bufnr)
  local bo = vim.bo[bufnr]
  local undolevels, modifiable, readonly, modified = bo.undolevels, bo.modifiable, bo.readonly, bo.modified
  bo.undolevels, bo.modifiable, bo.readonly = -1, true, false
  local ok, err = pcall(vim.cmd, ("lockmarks lua vim.api.nvim_buf_set_text(%d, 0, 0, 0, 0, { '' })"):format(bufnr))
  bo.undolevels, bo.modifiable, bo.readonly, bo.modified = undolevels, modifiable, readonly, modified
  assert(ok, err)
end

local drop_predecessor_undo
function drop_predecessor_undo(bufnr)
  if not vim.bo[bufnr].undofile then return end
  local entries = vim.fn.undotree(bufnr).entries
  if #entries == 0 then return end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local line = predecessor_line(lines)
  local undofile = line and loaded_undofile(vim.api.nvim_buf_get_name(bufnr))
  if not undofile then return end
  if vim.fn.getcmdwintype() ~= "" then
    vim.api.nvim_create_autocmd("CmdwinLeave", { once = true, callback = vim.schedule_wrap(function()
      if vim.api.nvim_buf_is_loaded(bufnr) then pcall(drop_predecessor_undo, bufnr) end
    end) })
    return
  end
  local oldest = oldest_saved_lines(lines, undofile, entries)
  if not oldest or vim.tbl_contains(oldest, line) then return end
  clear_undo(bufnr)
  M.reset_draft(bufnr)
end

function M.note_loaded(bufnr)
  bufnr = buffer_number(bufnr)
  local bo, path = vim.bo[bufnr], vim.api.nvim_buf_get_name(bufnr)
  if bo.modified then
    if bo.fileencoding ~= "utf-8" then bo.fileencoding = "utf-8" end
    return
  end
  pcall(drop_predecessor_undo, bufnr)
  local stamp, bytes = file_stamp(path), read_bytes(path)
  stamp.head, stamp.line_end = file_ends(bufnr)
  local modified = false
  if bytes and not (bo.fileencoding:match("^ucs") or bo.fileencoding:match("^utf%-[13]")) then
    local text = vim.startswith(bytes, UTF8_BOM) and bytes:sub(#UTF8_BOM + 1) or bytes
    text = M.unix_text(text, bo.fileformat)
    local valid = M.utf8_decode(text)
    local lines = vim.split((valid:gsub("\n$", "")), "\n", { plain = true })
    if not vim.deep_equal(lines, vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) then
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
      M.reset_draft(bufnr)
    end
    if valid ~= text then
      modified = true
      bo.readonly = vim.fn.filewritable(path) ~= 1
      vim.schedule(function()
        vim.notify(fitting_notice({
          ("straps: %s holds bytes that are not UTF-8; Straps read each one as Latin-1, and the next save writes UTF-8")
            :format(vim.fs.basename(path)),
          "straps: read invalid UTF-8 as Latin-1; the next save writes UTF-8",
        }), vim.log.levels.WARN)
      end)
    end
  end
  if bo.fileencoding ~= "utf-8" then bo.fileencoding = "utf-8" end
  bo.modified = modified
  record_bytes(bufnr, stamp, bytes)
end

local CONFLICT_COMMANDS = ":w! keeps this buffer's text; :e! loads the file"

local function unsaved_notice(bufnr, reason, conflict)
  return fitting_notice({
    ("straps: %s is not saved: %s"):format(vim.fs.basename(vim.api.nvim_buf_get_name(bufnr)), reason),
    "straps: not saved: " .. reason,
    conflict and "straps: not saved. " .. CONFLICT_COMMANDS or nil,
  })
end

local function note_unsaved(bufnr, reason, conflict)
  local known = vim.b[bufnr].straps_save_error ~= nil
  vim.b[bufnr].straps_save_error = reason
  if known then return end
  local notice = unsaved_notice(bufnr, reason, conflict)
  vim.schedule(function() vim.notify(notice, vim.log.levels.ERROR) end)
  show_save_state()
end

local function same_stamp(known, now)
  return known ~= nil and known.path == now.path and known.size == now.size and known.sec == now.sec and known.nsec == now.nsec
end

local function file_differs(bufnr)
  local known = saved_files[bufnr]
  local now = file_stamp(vim.api.nvim_buf_get_name(bufnr))
  if now.size == nil or same_stamp(known, now) or (known and known.path ~= now.path) then return false end
  local bytes = read_bytes(now.path)
  if known then
    if bytes ~= recorded_bytes(known) then return true end
  elseif bytes ~= "" and bytes ~= buffer_bytes(bufnr, true) then
    return true
  end
  now.head, now.line_end = saved_ends(bufnr)
  record_bytes(bufnr, now, bytes)
  return false
end

function M.save_conflict(bufnr)
  if not file_differs(bufnr) then return nil end
  local recorded = saved_files[bufnr] ~= nil
  return (recorded and "the file changed in another process" or "Straps did not see this buffer load its file")
    .. ". " .. CONFLICT_COMMANDS, recorded
end

local function note_unseen_write(bufnr)
  if vim.bo[bufnr].modified or vim.bo[bufnr].buftype ~= "" then return end
  local now = file_stamp(vim.api.nvim_buf_get_name(bufnr))
  if now.size == nil or same_stamp(saved_files[bufnr], now) then return end
  local bytes = read_bytes(now.path)
  if bytes and bytes == buffer_bytes(bufnr) then
    now.head, now.line_end = file_ends(bufnr)
    record_bytes(bufnr, now, bytes)
  end
end

local function holds_transcript(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  return name ~= "" and (vim.b[bufnr].straps_session or vim.bo[bufnr].filetype == "straps" or name:match("%.straps$") ~= nil)
end

vim.api.nvim_create_autocmd({ "BufReadPost", "BufWritePost" }, {
  group = vim.api.nvim_create_augroup("straps_saved_files", { clear = true }),
  callback = function(ev)
    if not holds_transcript(ev.buf) then return end
    if ev.event == "BufReadPost" then
      M.note_loaded(ev.buf)
    elseif vim.fn.fnamemodify(ev.match, ":p") == vim.api.nvim_buf_get_name(ev.buf) then
      M.note_saved(ev.buf)
    end
  end,
})

local function restore_variables(bufnr, vars, closed)
  local current = vim.b[bufnr]
  for name, value in pairs(vars) do
    if name == "straps_steering" and type(value) == "table" and type(current[name]) == "table" then
      current[name] = vim.list_extend(value, current[name])
    elseif current[name] == nil and not (closed and name == "straps_watchers") then
      current[name] = value
    end
  end
end

function M.restore_session(bufnr, closed)
  local run = unloaded_runs[bufnr]
  if not run or not run.vars or not vim.api.nvim_buf_is_valid(bufnr) then return end
  local vars = run.vars
  run.vars = nil
  restore_variables(bufnr, vars, closed)
end

local function restore_unwritten_lines(bufnr, run)
  if not (run.unwritten or not uv.fs_stat(vim.api.nvim_buf_get_name(bufnr))) then return end
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, run.lines)
  saved_files[bufnr] = run.stamp
  M.reset_draft(bufnr)
  draft_start(bufnr)
end

local function run_active(bufnr)
  local loop = package.loaded["straps.loop"]
  return type(loop) == "table" and type(loop.running) == "function" and loop.running(bufnr)
end

local function keep_running_session(bufnr)
  local vars = {}
  for name, value in pairs(vim.fn.getbufvar(bufnr, "")) do
    if vim.startswith(name, "straps_") and name ~= "straps_save_error" then vars[name] = value end
  end
  unloaded_runs[bufnr] = { vars = vars, stamp = saved_files[bufnr], unwritten = vim.bo[bufnr].modified,
    reread = vim.api.nvim_get_current_buf() == bufnr, lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false) }
  vim.b[bufnr].straps_steering = nil
end

vim.api.nvim_create_autocmd({ "BufEnter", "BufLeave" }, {
  group = vim.api.nvim_create_augroup("straps_reread", { clear = true }),
  callback = function(ev)
    for bufnr, run in pairs(unloaded_runs) do
      if bufnr ~= ev.buf then run.reread = false end
    end
  end,
})

vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile", "BufUnload", "BufWipeout" }, {
  group = vim.api.nvim_create_augroup("straps_unloaded_runs", { clear = true }),
  callback = function(ev)
    if ev.event == "BufReadPost" or ev.event == "BufNewFile" then
      local run = unloaded_runs[ev.buf]
      M.restore_session(ev.buf, not close_pending[ev.buf])
      unloaded_runs[ev.buf] = nil
      if run then
        run.unwritten = run.unwritten and not run.reread
        restore_unwritten_lines(ev.buf, run)
      end
      return
    end
    if ev.event == "BufWipeout" then
      unloaded_runs[ev.buf] = nil
    elseif vim.api.nvim_buf_is_loaded(ev.buf) and vim.b[ev.buf].straps_session == true and run_active(ev.buf) then
      keep_running_session(ev.buf)
    end
    saved_files[ev.buf] = nil
  end,
})

local function session_closed_check(bufnr)
  local reopened_by_run = close_pending[bufnr] == "reopened by run"
  close_pending[bufnr] = nil
  if vim.v.exiting ~= vim.NIL then return end
  local kept = not reopened_by_run and vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr)
  if kept then
    local ok, session = pcall(function() return vim.b[bufnr].straps_session end)
    kept = ok and session == true
  end
  if kept then return end
  pcall(vim.api.nvim_exec_autocmds, "User", { pattern = "StrapsSessionClosed", data = { bufnr = bufnr } })
  M.restore_session(bufnr, true)
end

vim.api.nvim_create_autocmd("BufUnload", {
  group = vim.api.nvim_create_augroup("straps_session_closed", { clear = true }),
  callback = function(ev)
    local ok, session = pcall(function() return vim.b[ev.buf].straps_session end)
    if not ok or session ~= true or close_pending[ev.buf] then return end
    close_pending[ev.buf] = true
    local bufnr = ev.buf
    vim.schedule(function() session_closed_check(bufnr) end)
  end,
})

vim.api.nvim_create_autocmd("FileChangedShellPost", {
  group = vim.api.nvim_create_augroup("StrapsDraftReload", { clear = true }),
  callback = function(ev)
    if vim.b[ev.buf].straps_session and vim.api.nvim_buf_is_loaded(ev.buf) then M.open_draft(ev.buf, { keep_unmodified = true }) end
  end,
})

function M.reset_draft(bufnr)
  drafts[bufnr] = nil
  draft_start(bufnr)
end

function M.draft_row(bufnr)
  local _, row = draft_start(bufnr)
  return row
end

function M.transcript_end(bufnr)
  local start, row = draft_start(bufnr)
  return row or start or vim.api.nvim_buf_line_count(bufnr)
end

function M.transcript_lines(bufnr)
  return vim.api.nvim_buf_get_lines(bufnr, 0, M.transcript_end(bufnr), false)
end

function M.transcript_bytes(bytes)
  if type(bytes) ~= "string" then return nil end
  if bytes == DRAFT_MARKER or vim.startswith(bytes, DRAFT_MARKER .. "\n") then return "" end
  local marker = bytes:find("\n" .. DRAFT_MARKER .. "\n", 1, true)
  if marker then return bytes:sub(1, marker) end
  if vim.endswith(bytes, "\n" .. DRAFT_MARKER) then return bytes:sub(1, -#DRAFT_MARKER - 1) end
  return bytes
end

local function undo_break(bufnr)
  vim.api.nvim_buf_call(bufnr, function() vim.cmd("let &l:undolevels = &l:undolevels") end)
end

function M.repair_draft(bufnr)
  local start, row = draft_start(bufnr)
  if not start or row then return row end
  undo_break(bufnr)
  insert_marker(bufnr, start)
  undo_break(bufnr)
  return start
end
vim.api.nvim_create_autocmd("BufWritePre", {
  callback = function(ev)
    if drafts[ev.buf] and (vim.b[ev.buf].straps_session or vim.bo[ev.buf].filetype == "straps") then
      M.repair_draft(ev.buf)
    end
  end,
})

function M.open_draft(bufnr, opts)
  M.ensure_loaded(bufnr)
  local unmodified = opts and opts.keep_unmodified and not vim.bo[bufnr].modified
  local row = M.repair_draft(bufnr)
  if not row then
    row = vim.api.nvim_buf_line_count(bufnr)
    vim.api.nvim_buf_set_lines(bufnr, row, row, false, { DRAFT_MARKER, "" })
  elseif row + 1 == vim.api.nvim_buf_line_count(bufnr) then
    vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { "" })
  end
  if unmodified then vim.bo[bufnr].modified = false end
end

function M.draft_text(bufnr)
  local start = draft_start(bufnr)
  if start then return table.concat(vim.api.nvim_buf_get_lines(bufnr, start, -1, false), "\n") end
end

function M.prepend_draft(bufnr, text)
  M.open_draft(bufnr)
  local row = M.draft_row(bufnr)
  local lines = vim.split(M.utf8_scrub(text), "\n", { plain = true })
  if M.draft_text(bufnr):find("%S") then
    lines[#lines + 1] = ""
    vim.api.nvim_buf_set_lines(bufnr, row + 1, row + 1, false, lines)
  else
    vim.api.nvim_buf_set_lines(bufnr, row + 1, -1, false, lines)
  end
  completion.finish(bufnr)
  M.persist(bufnr)
end

function M.clear_draft(bufnr)
  M.ensure_loaded(bufnr)
  local row = M.repair_draft(bufnr)
  if row then
    vim.api.nvim_buf_set_lines(bufnr, row + 1, -1, false, { "" })
    M.persist(bufnr)
  end
end

function M.replace_transcript(bufnr, replacement)
  M.ensure_loaded(bufnr)
  local row = M.repair_draft(bufnr)
  if not row then return vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, replacement) end
  local old = M.transcript_lines(bufnr)
  local first, last, new_last = 1, #old, #replacement
  while first <= last and first <= new_last and old[first] == replacement[first] do first = first + 1 end
  while last >= first and new_last >= first and old[last] == replacement[new_last] do
    last, new_last = last - 1, new_last - 1
  end
  vim.api.nvim_buf_set_lines(bufnr, first - 1, last, false, vim.list_slice(replacement, first, new_last))
end

-- A content line that would read as a marker (or as an escape) gets the
-- escape prefix prepended on append; parse strips exactly one prefix.
local function escape_line(line)
  if vim.startswith(line, MARKER_PREFIX) or vim.startswith(line, ESC_PREFIX) then
    return ESC_PREFIX .. line
  end
  return line
end

--- Escape one content line for the transcript, exactly as append does. Public
--- because writers that bypass append — anything editing block content in
--- place with nvim_buf_set_lines — must apply the same escaping, or a line
--- that reads as a marker splits the block it was written into.
function M.escape_line(line)
  return escape_line(line)
end

local function unescape_line(line)
  if vim.startswith(line, ESC_PREFIX) then
    return line:sub(#ESC_PREFIX + 1)
  end
  return line
end
M.unescape_line = unescape_line

function M.utf8_cut(s, n)
  if #s <= n then
    return s
  end
  return s:sub(1, n + vim.str_utf_start(s, n + 1))
end

local URI_SCHEME = "^%a[%w+.-]*://"

function M.has_uri_scheme(name)
  return type(name) == "string" and name:match(URI_SCHEME) ~= nil
end

local function absolute(path)
  local full = vim.fn.fnamemodify(path, ":p")
  if full:sub(1, 1) == "/" or M.has_uri_scheme(full) then return full end
  return vim.fn.getcwd() .. "/" .. full
end

function M.file_path(path, tool)
  if M.has_uri_scheme(path) then
    error((tool and tool .. ": " or "") .. "not a file path: " .. path, 0)
  end
  if vim.fn.fnamemodify(path, ":p"):sub(1, 1) ~= "/" and vim.fn.getcwd() == "" then
    error((tool and tool .. ": " or "") .. "the working directory does not exist, so a full path is needed: " .. path, 0)
  end
  local full = absolute(path)
  if tool == "move_file" or tool == "move_files" or tool == "delete_file" or tool == "delete_files" then
    require("straps.run_records").observe(full)
  end
  return full
end

local MAX_LINKS = 40

local function components(path)
  local parts = {}
  for part in path:gmatch("[^/]+") do
    if part ~= "." then parts[#parts + 1] = part end
  end
  return parts
end

local function lexical(parts)
  local out = {}
  for _, part in ipairs(parts) do
    if part == ".." then out[#out] = nil else out[#out + 1] = part end
  end
  return "/" .. table.concat(out, "/")
end

local function follow(full)
  local pending, at, resolved, links, missing, unread = components(full), 1, {}, {}, false, false
  while at <= #pending do
    local part = pending[at]
    at = at + 1
    if part == ".." then
      resolved[#resolved] = nil
      missing = false
    elseif missing then
      resolved[#resolved + 1] = part
    else
      local here = "/" .. table.concat(resolved, "/") .. (#resolved > 0 and "/" or "") .. part
      local stat, _, code = uv.fs_lstat(here)
      unread = unread or code ~= nil and code ~= "ENOENT" and code ~= "ENOTDIR"
      local target = stat and stat.type == "link" and uv.fs_readlink(here)
      unread = unread or stat ~= nil and stat.type == "link" and not target
      if target then
        links[#links + 1] = here
        if #links > MAX_LINKS then return lexical(components(full)), links, false end
        if target:sub(1, 1) == "/" then resolved = {} end
        local rest = components(target)
        for i = at, #pending do rest[#rest + 1] = pending[i] end
        pending, at = rest, 1
      else
        missing = not stat
        resolved[#resolved + 1] = part
      end
    end
  end
  local target = "/" .. table.concat(resolved, "/")
  return target, links, not unread and #target < 4096
end

function M.path_key(path)
  local full = absolute(path)
  if M.has_uri_scheme(full) then return path end
  local real = uv.fs_realpath(full)
  if real then return real end
  return (follow(full))
end

function M.path_links(path)
  if M.has_uri_scheme(absolute(path)) then return {}, true end
  local home, rest = path:match("^(~[^/]*)(.*)$")
  local full = path
  if home then
    full = absolute(home) .. rest
  elseif path:sub(1, 1) ~= "/" then
    full = vim.fn.getcwd() .. "/" .. path
  end
  local target, links, complete = follow(full)
  return links, complete and target == M.path_key(path)
end

local function file_buffer(b)
  local name = vim.api.nvim_buf_get_name(b)
  if name == "" or M.has_uri_scheme(name) then return nil end
  if vim.bo[b].buftype ~= "" then return nil end
  return name
end

function M.find_buf(path)
  local full = absolute(path)
  local candidates = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    local name = file_buffer(b)
    if name == full then return b end
    if name then candidates[#candidates + 1] = { b, name } end
  end
  local key = M.path_key(full)
  for _, c in ipairs(candidates) do
    if M.path_key(c[2]) == key then return c[1] end
  end
  return nil
end

function M.file_text(path)
  local buf = M.find_buf(path)
  if buf and vim.api.nvim_buf_is_loaded(buf) then
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  end
  local resolves, full = pcall(M.file_path, path)
  if resolves and vim.fn.filereadable(full) == 1 then
    return table.concat(vim.fn.readfile(full), "\n")
  end
  return ""
end

function M.simulate_edit(name, input, old)
  if type(input) ~= "table" or type(old) ~= "string" then return nil end
  if name == "write_file" then
    return ((input.content or ""):gsub("\n$", ""))
  elseif name == "patch_file" then
    local hunks = input.hunks
    if type(hunks) ~= "table" or #hunks == 0 then return nil end
    local lines = vim.split(old, "\n", { plain = true })
    local normalized = {}
    for _, h in ipairs(hunks) do
      local s, e = tonumber(h.start_line), tonumber(h.end_line)
      if not s or not e or s % 1 ~= 0 or e % 1 ~= 0 or type(h.new_text) ~= "string" then return nil end
      if s < 1 or e < s - 1 or s > #lines + 1 or e > #lines then return nil end
      if type(h.expected_old_text) == "string" then
        local actual = e >= s and table.concat(vim.list_slice(lines, s, e), "\n") or ""
        if actual ~= h.expected_old_text:gsub("\n$", "") then return nil end
      end
      normalized[#normalized + 1] = { s = s, e = e, text = h.new_text }
    end
    table.sort(normalized, function(a, b) return a.s < b.s end)
    for i = 2, #normalized do
      if normalized[i].s <= normalized[i - 1].e then return nil end
    end
    for i = #normalized, 1, -1 do
      local h = normalized[i]
      local repl = h.text == "" and {} or vim.split(h.text, "\n", { plain = true })
      if repl[#repl] == "" then table.remove(repl) end
      for j = h.e, h.s, -1 do table.remove(lines, j) end
      for j = #repl, 1, -1 do table.insert(lines, h.s, repl[j]) end
    end
    return table.concat(lines, "\n")
  elseif name == "edit_file" then
    local olds, news = input.old_string, input.new_string or ""
    if type(olds) ~= "string" or olds == "" then return nil end
    local parts, idx, count = {}, 1, 0
    while true do
      local s, e = string.find(old, olds, idx, true)
      if not s then break end
      count = count + 1
      parts[#parts + 1] = old:sub(idx, s - 1)
      parts[#parts + 1] = news
      idx = e + 1
    end
    if count == 0 or (count > 1 and not input.replace_all) then return nil end
    parts[#parts + 1] = old:sub(idx)
    return table.concat(parts)
  end
  return nil
end

local REPLACEMENT = "\239\191\189"
M.REPLACEMENT = REPLACEMENT

local byte = string.byte

local function seq_len(s, j, c)
  local len, lo, hi = 0, 0x80, 0xBF
  if c >= 0xC2 and c <= 0xDF then
    len = 2
  elseif c >= 0xE0 and c <= 0xEF then
    len = 3
    if c == 0xE0 then lo = 0xA0 elseif c == 0xED then hi = 0x9F end
  elseif c >= 0xF0 and c <= 0xF4 then
    len = 4
    if c == 0xF0 then lo = 0x90 elseif c == 0xF4 then hi = 0x8F end
  else
    return nil
  end
  local b = byte(s, j + 1)
  if not b or b < lo or b > hi then
    return nil
  end
  for k = j + 2, j + len - 1 do
    b = byte(s, k)
    if not b or b < 0x80 or b > 0xBF then
      return nil
    end
  end
  return len
end

local function scrub_by_byte(s, latin1)
  local n, i, start, out = s:len(), 1, 1, nil
  while i <= n do
    local c = byte(s, i)
    if c < 0x80 then
      i = i + 1
    else
      local len = seq_len(s, i, c)
      if len then
        i = i + len
      else
        out = out or {}
        out[#out + 1] = s:sub(start, i - 1)
        out[#out + 1] = latin1 and vim.fn.nr2char(c, true) or REPLACEMENT
        i = i + 1
        start = i
      end
    end
  end
  if not out then
    return s
  end
  out[#out + 1] = s:sub(start)
  return table.concat(out)
end

function M.utf8_decode(s)
  if M.utf8_scrub(s) == s then return s end
  return scrub_by_byte(s, true)
end

local jit_status = type(rawget(_G, "jit")) == "table" and jit.status or nil
local BYTE_SCAN_MIN = 1024

function M.utf8_scrub(s)
  if jit_status and #s >= BYTE_SCAN_MIN and jit_status() then
    return scrub_by_byte(s)
  end
  if not s:find("[\128-\255]") then
    return s
  end
  local out, i, start = {}, 1, 1
  while true do
    local j = s:find("[\128-\255]", i)
    if not j then
      break
    end
    local len = seq_len(s, j, byte(s, j))
    if len then
      i = j + len
    else
      out[#out + 1] = s:sub(start, j - 1)
      out[#out + 1] = REPLACEMENT
      i = j + 1
      start = i
    end
  end
  if start == 1 then
    return s
  end
  out[#out + 1] = s:sub(start)
  return table.concat(out)
end

function M.utf8_split(s)
  for back = 1, math.min(3, #s) do
    local c = byte(s, -back)
    if c >= 0xC2 and c <= 0xF4 then
      local len = c < 0xE0 and 2 or c < 0xF0 and 3 or 4
      local rest = back < len and s:sub(-back)
      for _, filler in ipairs(rest and { "\128", "\191" } or {}) do
        if seq_len(rest .. filler:rep(len - back), 1, c) then return s:sub(1, -back - 1), rest end
      end
      break
    elseif c < 0x80 then
      break
    end
  end
  return s, ""
end

M._utf8_scrub_by_byte = scrub_by_byte
M._utf8_scrub_byte_scan_min = BYTE_SCAN_MIN

local NOTICE_PREFIX = "[straps] "
local AGENT_FRAME = "[straps] from agent %s (buffer %d): %s"

--- Classify a user block's content: nil for the user's own words,
--- { from = "harness" } for a harness notice, or
--- { from = "agent", bufnr = N, label = "..." } for a peer message built by
--- M.agent_message. Matches the RAW first non-blank line, untrimmed: parse
--- keeps leading whitespace, so an indented lookalike is the user's text to
--- the model and must stay the user's text on screen.
function M.notice_of(content)
  if type(content) ~= "string" then
    return nil
  end
  local first
  for _, line in ipairs(vim.split(content, "\n", { plain = true })) do
    if not line:match("^%s*$") then
      first = line
      break
    end
  end
  if not first or first:sub(1, #NOTICE_PREFIX) ~= NOTICE_PREFIX then
    return nil
  end
  local label, bufnr = first:match("^%[straps%] from agent (.-) %(buffer (%d+)%): ")
  if label then
    return { from = "agent", bufnr = tonumber(bufnr), label = label }
  end
  return { from = "harness" }
end

--- The content of a peer message: `[straps] from agent <label> (buffer N):
--- <text>`. The label is stamped here, at send time, so the block attributes
--- itself without any lookup — a buffer number alone names a different
--- session after a restart. A continuation line that itself starts with the
--- notice prefix is indented one space: only the first line of a message may
--- speak for its sender, so a body cannot imitate the harness or another
--- agent further down.
function M.agent_message(label, bufnr, text)
  local lines = vim.split(text, "\n", { plain = true })
  for i = 2, #lines do
    if lines[i]:sub(1, #NOTICE_PREFIX) == NOTICE_PREFIX then
      lines[i] = " " .. lines[i]
    end
  end
  return AGENT_FRAME:format(tostring(label), bufnr, table.concat(lines, "\n"))
end

-- Returns kind, attrs, inline for a marker line, or nil if the line isn't a
-- marker. Only tool markers carry JSON attrs; for user/assistant/system any
-- trailing text is treated as the block's first content line (people type
-- directly on the prompt marker line), never silently dropped.
local function match_marker(line)
  local kind, rest = line:match("^%%%%%[straps:([a-z_]+)%]%%%%(.*)$")
  if kind == "user_seed" then
    local count, digest = rest:match("^ (%d+) ([a-f0-9]+)$")
    return "user", { seed = true, lines = tonumber(count), digest = digest }, nil
  end
  if kind == "user_original" or kind == "user_submitted" then
    local count, digest = rest:match("^ (%d+) ([a-f0-9]+)$")
    local tag = kind == "user_original" and "original" or "latest"
    if rest == " editable" then return "user", { submitted_human = tag, editable = true }, nil end
    return "user", { submitted_human = tag, lines = tonumber(count), digest = digest }, nil
  end
  local item = item_kinds[kind]
  if not item and not KINDS[kind] then
    return nil
  end
  if kind == "tool_use" or kind == "tool_result" then
    local attrs = nil
    local json = rest:match("^ (.+)$")
    if json then
      local ok, decoded = pcall(vim.json.decode, json)
      if ok and type(decoded) == "table" then
        attrs = decoded
      end
    end
    return kind, attrs, nil
  end
  local inline = rest:gsub("^ ", "", 1)
  return item and "assistant" or kind, item and vim.tbl_extend("force", {}, item), inline ~= "" and inline or nil
end
M.match_marker = match_marker

local function block_content(kind, attrs, lines, is_last)
  local first, last = 1, #lines
  if kind == "user" and attrs and attrs.lines then
    if not is_last and last > attrs.lines and lines[last] == "" then last = last - 1 end
  elseif attrs and (kind == "assistant" or attrs.editable) then
    if not is_last and lines[last] == "" then last = last - 1 end
  else
    while first <= last and lines[first]:match("^%s*$") do first = first + 1 end
    while last >= first and lines[last]:match("^%s*$") do last = last - 1 end
  end
  return table.concat(lines, "\n", first, last)
end

-- Buffer lines -> { {kind, attrs, content}, ... }. Total: garbage before the
-- first marker is ignored; content is trimmed of leading/trailing blank lines.
local function parse_blocks(bufnr)
  local blocks = {}
  local cur = nil
  for _, line in ipairs(M.transcript_lines(bufnr)) do
    local prefixed = line:byte(1) == PREFIX_BYTE
    local kind, attrs, inline
    if prefixed then kind, attrs, inline = match_marker(line) end
    if kind then
      cur = { kind = kind, attrs = attrs, lines = { inline } }
      blocks[#blocks + 1] = cur
    elseif cur then
      cur.lines[#cur.lines + 1] = prefixed and unescape_line(line) or line
    end
  end
  for i, b in ipairs(blocks) do
    b.content = block_content(b.kind, b.attrs, b.lines, i == #blocks)
    b.lines = nil
  end
  return blocks
end
M.block_texts = parse_blocks

--- Parse the transcript into { system = string|nil, messages = message[] }
--- shaped for the Anthropic Messages API. Runs of assistant + tool_use blocks
--- and runs of tool_result blocks each collapse into one message; adjacent
--- same-role messages are merged (the API requires alternation).
function M.parse(bufnr, first_block)
  local blocks = parse_blocks(bufnr)
  local system = nil
  local start = 1
  if blocks[1] and blocks[1].kind == "system" then
    system = blocks[1].content
    start = 2
  end

  local messages = {}
  local invalid_tool_use
  -- tool_use ids of the CURRENT assistant message, not yet answered. The API
  -- requires a tool_result's tool_use_id to name a tool_use in the immediately
  -- preceding assistant message, so the set resets whenever a NEW assistant
  -- message begins (an EMPTY assistant marker pushes nothing and so never
  -- resets — the pre-provider marker between a batch's use and result must
  -- not orphan the pair). Consumed on pairing, so a duplicate result for the
  -- same id is caught too.
  local open_tool_uses = {}
  local function push(role, part)
    local last = messages[#messages]
    if last and last.role == role then
      last.content[#last.content + 1] = part
    else
      if role == "assistant" then
        open_tool_uses = {} -- reset BEFORE the caller records this part's id
      end
      messages[#messages + 1] = { role = role, content = { part } }
    end
  end
  -- An orphaned tool_result (its tool_use lost — e.g. a stray edit deleted the
  -- marker line) would 400 at the API, so it is downgraded to plain user text.
  -- Downgrades are DEFERRED until the tool_result run they sit in ends, so the
  -- text never lands ahead of a valid tool_result in the same user message.
  local pending_orphans = {}
  local function flush_orphans()
    for _, text in ipairs(pending_orphans) do
      push("user", { type = "text", text = text })
    end
    pending_orphans = {}
  end

  for i = math.max(start, first_block or 1), #blocks do
    local b = blocks[i]
    if b.kind ~= "tool_result" then
      flush_orphans()
    end
    if b.kind == "user" then
      if b.content ~= "" then -- empty user block (the prompt area) is dropped
        push("user", { type = "text", text = b.content })
      end
    elseif b.kind == "assistant" then
      if b.content ~= "" then -- empty assistant text is omitted
        push("assistant", { type = "text", text = b.content, phase = b.attrs and b.attrs.phase })
      end
    elseif b.kind == "tool_use" then
      local id = b.attrs and b.attrs.id
      local name = b.attrs and b.attrs.name
      -- A tool_use with no id/name (marker attrs failed to decode) is invalid
      -- to the API; skip it rather than ship a null-id block that 400s.
      if id and name then
        local ok, input = pcall(vim.json.decode, b.content ~= "" and b.content or "{}")
        if not ok or type(input) ~= "table" or (#input > 0 and vim.islist(input)) then
          invalid_tool_use = invalid_tool_use or i
          input = vim.empty_dict()
        elseif next(input) == nil then
          input = vim.empty_dict()
        end
        push("assistant", {
          type = "tool_use",
          id = id,
          name = name,
          input = input,
        })
        open_tool_uses[id] = true
      end
    elseif b.kind == "tool_result" then
      local id = b.attrs and b.attrs.id
      -- Likewise, a tool_result with no id cannot be paired to a tool_use.
      if id then
        if open_tool_uses[id] then
          open_tool_uses[id] = nil
          push("user", {
            type = "tool_result",
            tool_use_id = id,
            content = b.content,
            is_error = (b.attrs and b.attrs.is_error) or false,
          })
        else
          -- Orphan: no open tool_use with this id (marker lost, duplicate
          -- result, or a result stranded past a later assistant message).
          pending_orphans[#pending_orphans + 1] =
            ("[straps: orphaned tool result (id %s) — its tool_use block is"
              .. " missing from the transcript]\n\n%s"):format(id, b.content)
        end
      end
    end
  end
  flush_orphans()

  return { system = system, messages = messages, invalid_tool_use = invalid_tool_use }
end

function M.pair_tool_uses(messages)
  for i = #messages, 1, -1 do
    if messages[i].role == "assistant" then
      local reply = messages[i + 1]
      local answered, results = {}, 0
      for _, part in ipairs(reply and reply.content or {}) do
        if part.type == "tool_result" then answered[part.tool_use_id], results = true, results + 1 end
      end
      local missing = {}
      for _, part in ipairs(messages[i].content) do
        if part.type == "tool_use" and not answered[part.id] then
          answered[part.id] = true
          missing[#missing + 1] = { type = "tool_result", tool_use_id = part.id, is_error = true,
            content = "[straps: the result of this call is missing from the transcript]" }
        end
      end
      if #missing > 0 and not reply then
        table.insert(messages, i + 1, { role = "user", content = missing })
      else
        for n, part in ipairs(missing) do table.insert(reply.content, results + n, part) end
      end
    end
  end
  return messages
end

function M.messages(bufnr, first_block)
  return M.parse(bufnr, first_block).messages
end
--- Public block index for compaction & friends (1-based):
--- { {kind, attrs, marker_lnum, first_lnum, last_lnum}, ... }.
--- The content range excludes the marker line itself; last_lnum is the last
--- line before the NEXT marker (or the end of the transcript, which stops
--- above the draft region), so the blank separator line the
--- writer puts before the next marker — and any other trailing blank lines —
--- ARE included in the range. Compact implementations replace the whole
--- range, so that's fine. Empty content => first_lnum > last_lnum.
--- Reuses the marker matcher; parse behavior is unchanged. Buffer 0 means
--- the current buffer.
---
--- Cached per buffer on changedtick and transcript_end: foldtext asks for the
--- index once per closed fold on every redraw. A miss finds the rows that
--- start with the marker prefix with matchbufline and reads only those rows.
--- A miss keeps the blocks whose marker lines stand above the first changed
--- line, which is the smallest first row among the on_lines events since the
--- last scan, and scans from that line to the transcript end. When the
--- transcript end of the last scan or of this call is a smaller row than that
--- line, it keeps the blocks above the smaller of the two ends and scans from
--- there. It scans from the top when there is no earlier scan, when no
--- on_lines event arrived since that scan, when an event's tick is not the
--- tick before it plus one (for the first event, the scan's tick plus one),
--- and when the last event's tick is not the buffer's changedtick. A reload
--- and an unload replace the text without an on_lines event and raise the
--- tick, so the next miss scans from the top. The cache check compares only
--- the tick and the transcript end, so a call returns the list of the last
--- scan whenever the text changed while the tick and the transcript end did
--- not. An inccommand preview does that. It
--- changes the text and raises the tick by one without an on_lines event,
--- further typing changes the preview text at the same tick, an accepted
--- substitution keeps that tick, and a cancel restores the text and the earlier
--- tick. Three examples, each wrong until the next change of the tick: a call
--- during the preview, further typing in the command line, then a call; a call
--- during the preview of an earlier command text, then the substitution
--- accepted; a call during the preview, the cancel, then one edit that leaves
--- the transcript end where it was, with no call between the cancel and the
--- edit, because the edit raises the tick to the preview's tick. The first call
--- during a preview and a call right after a cancel miss and scan from the top.
--- The cache had these faults before a miss kept blocks. A kept row is never
--- below zero, because transcript_end can return a negative number. The detach
--- callback drops the buffer's record of events so that the record of an
--- unloaded or wiped buffer does not stay in memory.
--- The outer array is fresh on every call (sort or truncate it freely); the
--- block tables inside are shared with the cache and with later calls for as
--- long as their marker rows stand above every change, so callers must treat
--- them as read-only. The cache never writes to a table it has returned. A
--- line change bumps the tick and a draft-boundary move changes
--- transcript_end; either makes the next call scan.
local blocks_cache = {}
local MARKER_PATTERN = [[\%#=1\m\C^%%\[straps:]]

function M.list_blocks(bufnr)
  if bufnr == 0 then bufnr = vim.api.nvim_get_current_buf() end
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local last = M.transcript_end(bufnr)
  local hit = blocks_cache[bufnr]
  if not (hit and hit.tick == tick and hit.last == last) then
    for b in pairs(blocks_cache) do
      if not vim.api.nvim_buf_is_valid(b) then
        blocks_cache[b], block_changes[b] = nil, nil
      end
    end
    local blocks, kept = {}, 0
    local seen = block_changes[bufnr]
    if hit and seen and seen.first and not seen.gap and seen.tick == tick then
      kept = math.max(0, math.min(seen.first, hit.last, last))
      for i, block in ipairs(hit.blocks) do
        if block.marker_lnum > kept then break end
        blocks[i] = block
      end
      local open = blocks[#blocks]
      if open then
        blocks[#blocks] = { kind = open.kind, attrs = open.attrs, marker_lnum = open.marker_lnum, first_lnum = open.first_lnum,
          last_lnum = last }
      end
    end
    block_changes[bufnr] = { tick = tick }
    if last > kept then
      for _, match in ipairs(vim.fn.matchbufline(bufnr, MARKER_PATTERN, kept + 1, last)) do
        local lnum = match.lnum
        local kind, attrs = match_marker(vim.api.nvim_buf_get_lines(bufnr, lnum - 1, lnum, false)[1])
        if kind then
          if blocks[#blocks] then
            blocks[#blocks].last_lnum = lnum - 1
          end
          blocks[#blocks + 1] = {
            kind = kind,
            attrs = attrs,
            marker_lnum = lnum,
            first_lnum = lnum + 1,
            last_lnum = last,
          }
        end
      end
    end
    hit = { tick = tick, last = last, blocks = blocks }
    blocks_cache[bufnr] = hit
  end
  local out = {}
  for i, b in ipairs(hit.blocks) do
    out[i] = b
  end
  return out
end

function M.assistant_turn_start(blocks, count)
  if count <= 0 then return #blocks + 1 end
  local start
  for i = #blocks, 1, -1 do
    local kind = blocks[i].kind
    if kind == "assistant" or kind == "tool_use" then
      start = i
    elseif start then
      count = count - 1
      if count == 0 then return start end
      start = nil
    end
  end
  if count == 1 then return start end
end

local function holds_user_answer(bufnr, block, tool)
  if tool ~= "ask_user" and tool ~= "ask_app" then return false end
  local first = ""
  for _, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, block.first_lnum - 1, block.last_lnum, false)) do
    if line:find("%S") then
      first = line
      break
    end
  end
  if tool == "ask_user" then return first:find("^user answered") ~= nil or first:find("^user chose option") ~= nil end
  local ok, message = pcall(vim.json.decode, first)
  return ok and type(message) == "table" and (type(message.note) == "string" or type(message.reply_to) == "string")
end

function M.user_answers(bufnr, blocks)
  local answers, questions, calls = {}, {}, {}
  for i, block in ipairs(blocks) do
    local attrs = block.attrs or {}
    if block.kind == "tool_use" and attrs.id and attrs.name then
      calls[attrs.id] = i
    elseif block.kind == "tool_result" and attrs.is_error ~= true then
      local call = attrs.id and calls[attrs.id]
      if call and holds_user_answer(bufnr, block, blocks[call].attrs.name) then answers[i], questions[call] = true, true end
    end
  end
  return answers, questions
end

function M._blocks_cache_size()
  local n = 0
  for _ in pairs(blocks_cache) do
    n = n + 1
  end
  return n
end

local function with_pin(bufnr, mutate)
  M.ensure_loaded(bufnr)
  M.repair_draft(bufnr)
  local last = M.transcript_end(bufnr)
  local pinned = {}
  local editing = vim.api.nvim_get_mode().mode:match("^[iR]") and vim.api.nvim_get_current_win()
  for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
    if win ~= editing and last > 0 and vim.api.nvim_win_get_cursor(win)[1] == last and since_you_left.follow(win, bufnr) then
      pinned[#pinned + 1] = win
    end
  end
  mutate()
  local new_last = M.transcript_end(bufnr)
  for _, win in ipairs(pinned) do
    vim.api.nvim_win_set_cursor(win, { math.max(1, new_last), 0 })
  end
end

local function buffer_is_blank(bufnr)
  return (M.draft_row(bufnr) or vim.api.nvim_buf_line_count(bufnr)) == 1
    and vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1] == ""
end

--- Directory holding file-backed session transcripts. config.session_dir when
--- set, else stdpath("data")/straps/sessions. Ensures it exists (mkdir -p).
--- pcall-safe: returns the dir, or nil if it can't be created.
function M.session_dir()
  local ok, dir = pcall(function()
    local d
    local sok, straps = pcall(require, "straps")
    if sok and type(straps) == "table" and rawget(straps, "config")
      and straps.config.session_dir then
      d = straps.config.session_dir
    else
      d = vim.fn.stdpath("data") .. "/straps/sessions"
    end
    vim.fn.mkdir(d, "p")
    if vim.fn.isdirectory(d) == 0 then
      error("session_dir is not a directory: " .. tostring(d))
    end
    -- Resolve symlinks (e.g. macOS TMPDIR: /var/folders/... -> /private/var/
    -- folders/...) so every path this module builds from the dir agrees with
    -- vim.fn.bufadd's buffer name, which nvim already resolves internally.
    -- Without this, new_session()'s path and list_sessions()'s paths
    -- can describe the same file with two different strings, and any
    -- string-equality comparison between them (ui.all_sessions' loaded/saved
    -- exclusion, tests) silently fails to match.
    return vim.uv.fs_realpath(d) or d
  end)
  if ok then
    return dir
  end
  return nil
end

--- Best-effort write of a file-backed session buffer to its file. No-op unless
--- the buffer is normal (buftype == ""), has a name, and is valid — so the
--- scratch buffers tests build directly are never touched. noautocmd keeps the
--- write from firing user autocmds / LSP / our own hooks. Never throws.
function M.persist(bufnr)
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr)) then
    return
  end
  if vim.bo[bufnr].buftype ~= "" then
    return
  end
  bufnr = buffer_number(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" or M.has_uri_scheme(name) then
    return
  end
  -- Nothing to write if the buffer is already in sync with its file; skip the
  -- write so we do not churn the file's mtime (which reorders list_sessions)
  -- on no-op block boundaries.
  local reason, conflict
  local ran, failure = pcall(vim.api.nvim_buf_call, bufnr, function()
    M.repair_draft(bufnr)
    if not vim.bo[bufnr].modified then return end
    reason = M.save_conflict(bufnr)
    conflict = reason ~= nil
    if conflict then return end
    local ok, err = pcall(M.write_transcript, bufnr)
    if ok then return M.note_saved(bufnr) end
    reason = require("straps.buffer_save").error_line(err)
  end)
  if not ran and vim.bo[bufnr].modified then reason = require("straps.buffer_save").error_line(failure) end
  if reason then note_unsaved(bufnr, reason, conflict) end
end

function M.write_transcript(bufnr)
  local known, name = saved_files[bufnr], vim.api.nvim_buf_get_name(bufnr)
  local force = known and known.path == name and not vim.bo[bufnr].readonly and vim.fn.filewritable(name) == 1
  vim.api.nvim_buf_call(bufnr, function() vim.cmd(force and "silent noautocmd write!" or "silent noautocmd write") end)
end

function M.with_transcript_options(load)
  local modelines, encodings, formats = vim.o.modelines, vim.go.fileencodings, vim.go.fileformats
  vim.o.modelines, vim.go.fileencodings = 0, "utf-8"
  vim.go.fileformats = formats:find("mac", 1, true) and "unix,dos,mac" or "unix,dos"
  local ok, err = pcall(load)
  vim.o.modelines, vim.go.fileencodings, vim.go.fileformats = modelines, encodings, formats
  assert(ok, err)
end

local function load_transcript(bufnr)
  M.with_transcript_options(function() vim.fn.bufload(bufnr) end)
  if not saved_files[bufnr] then M.note_loaded(bufnr) end
end

-- Apply the durable session buffer options (buftype="" so :w / persist work).
-- On nvim >= 0.12, also sets fsync=false: the buffer is the state and the
-- file is a mirror rewritten at every block boundary, so persist()'s :write
-- need not fsync each time.
local function apply_session_opts(bufnr)
  vim.bo[bufnr].buftype = ""
  vim.bo[bufnr].bufhidden = "hide"
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].filetype = "straps"
  vim.b[bufnr].straps_session = true
  if vim.fn.has("nvim-0.12") == 1 then
    vim.bo[bufnr].fsync = false
  end
end

function M.ensure_loaded(bufnr)
  bufnr = buffer_number(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then return end
  if vim.api.nvim_buf_is_loaded(bufnr) then return note_unseen_write(bufnr) end
  local path = vim.api.nvim_buf_get_name(bufnr)
  if path == "" or M.has_uri_scheme(path) or vim.bo[bufnr].buftype ~= "" then return end
  M.restore_session(bufnr, not close_pending[bufnr])
  local run = unloaded_runs[bufnr]
  unloaded_runs[bufnr] = nil
  load_transcript(bufnr)
  apply_session_opts(bufnr)
  if run then restore_unwritten_lines(bufnr, run) end
  draft_start(bufnr)
  if close_pending[bufnr] then close_pending[bufnr] = "reopened by run" end
end

-- Path of the companion metadata file (durable session title, pinned
-- provider and per-session model) for a transcript: "<name>.straps" ->
-- "<name>.straps.meta". JSON, best-effort.
local function meta_path(transcript_path)
  return transcript_path .. ".meta"
end

-- The decoded companion metadata table for a transcript. {} when the file is
-- absent, not readable or blank; {} plus a reason when its text is not a JSON
-- object, so the next write replaces it with the fields straps knows now.
local function read_meta(mp)
  if vim.fn.filereadable(mp) == 0 then return {} end
  local text = table.concat(vim.fn.readfile(mp), "\n")
  if vim.trim(text) == "" then return {} end
  local ok, decoded = pcall(vim.json.decode, text)
  if ok and type(decoded) == "table" and text:match("^%s*{") then return decoded end
  return {}, mp .. " is not a JSON object"
end

-- Set metadata fields, keeping the others; a false value clears its
-- field. The file is written to "<mp>.tmp" and renamed over mp, so a crash
-- mid-write leaves the old file; when no field remains, the file is removed.
local function write_meta_fields(mp, fields)
  local meta = read_meta(mp)
  for key, value in pairs(fields) do
    if value == false then meta[key] = nil else meta[key] = value end
  end
  if next(meta) == nil then
    if vim.fn.filereadable(mp) == 1 then assert(os.remove(mp)) end
    return
  end
  local tmp = mp .. ".tmp"
  if vim.fn.writefile({ vim.json.encode(meta) }, tmp) ~= 0 then error("cannot write " .. tmp) end
  local ok, err = vim.uv.fs_rename(tmp, mp)
  if not ok then
    os.remove(tmp)
    error(err)
  end
end
M._write_meta_fields = write_meta_fields -- exposed for tests

local function _canon_path(path)
  if not path or path == "" then return path end
  local abs = vim.fn.fnamemodify(path, ":p")
  return abs
end
local summary_cache = {}
local _cache_hits, _cache_misses, _cache_stores, _cache_prunes = 0, 0, 0, 0

local function _stat_fields(p)
  local st = p and uv.fs_stat(p) or nil
  if not st then
    return 0, 0, 0, 0, 0
  end
  local ms, mns = 0, 0
  if type(st.mtime) == "table" then
    ms = st.mtime.sec or 0
    mns = st.mtime.nsec or 0
  end
  local cs, cns = 0, 0
  if type(st.ctime) == "table" then
    cs = st.ctime.sec or 0
    cns = st.ctime.nsec or 0
  end
  return st.size or 0, ms, mns, cs, cns
end

local function _cache_key_stats(path)
  local t_size, t_ms, t_mns, t_cs, t_cns = _stat_fields(path)
  local mp = meta_path(path)
  local m_size, m_ms, m_mns, m_cs, m_cns = _stat_fields(mp)
  return t_size, t_ms, t_mns, t_cs, t_cns, m_size, m_ms, m_mns, m_cs, m_cns
end

function M.clear_session_summary_cache()
  summary_cache = {}
  _cache_hits, _cache_misses, _cache_stores, _cache_prunes = 0, 0, 0, 0
end

function M._session_summary_cache_stats()
  local n = 0
  for _ in pairs(summary_cache) do n = n + 1 end
  return { hits = _cache_hits, misses = _cache_misses, stores = _cache_stores, prunes = _cache_prunes, size = n }
end

local function _stream_first_prompt(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local in_user = false
  local first = nil
  local have_inline = false
  local body = {}
  local function has_content()
    return first ~= nil and first:match("%S") ~= nil
  end
  local function is_prompt()
    if not has_content() then return false end
    return not M.notice_of(first)
  end
  local ok, res = pcall(function()
    for line in f:lines() do
      local kind, _, inline = match_marker(line)
      if kind then
        if is_prompt() then
          break
        end
        in_user = (kind == "user")
        have_inline = false
        first = nil
        body = {}
        if in_user and inline and inline ~= "" then
          first = inline
          have_inline = true
          body[#body + 1] = inline
        end
      elseif in_user then
        local s = unescape_line(line)
        if not have_inline or s:match("%S") then
          if not first and s:match("%S") then
            first = s
          end
          body[#body + 1] = s
        end
      end
    end
    if not is_prompt() then
      return nil
    end
    local text = table.concat(body, "\n")
    text = vim.trim(text)
    text = text:gsub("%s+", " ")
    return text ~= "" and text or nil
  end)
  pcall(function() f:close() end)
  if ok then return res end
  return nil
end

--- The user-set title for a session transcript, or nil. Read from the
--- companion "<path>.meta" JSON file ({ title = "..." }). pcall-safe.
function M.session_title(path)
  local ap = _canon_path(path)
  local ok, title = pcall(function()
    local decoded = read_meta(meta_path(ap))
    if type(decoded.title) == "string" and decoded.title ~= "" then
      return decoded.title
    end
    return nil
  end)
  return ok and title or nil
end

function M.session_meta_path(path)
  return meta_path(_canon_path(path))
end

function M.session_title_meta(path)
  local meta = read_meta(M.session_meta_path(path))
  return meta.title, meta.generated_by, meta.generated_title
end

--- Set (or clear, with nil/"") the durable title for a session transcript,
--- written to its companion "<path>.meta" JSON file. Returns true on success,
--- or false plus the error.
function M.set_session_title(path, title)
  local ap = _canon_path(path)
  local ok, err = pcall(function()
    write_meta_fields(meta_path(ap), { title = (title ~= nil and title ~= "") and title or false })
    summary_cache[ap] = nil
  end)
  if ok then return true end
  return false, tostring(err)
end

--- The pin saved for a session transcript, read from the companion
--- "<path>.meta" JSON file ({ provider, model, model_entry }). Returns the
--- provider, the model, a reason when the file is not a JSON object, and the
--- model's saved list entry; each is nil when absent. pcall-safe.
function M.session_pin(path)
  local ap = _canon_path(path)
  local ok, meta, why = pcall(read_meta, meta_path(ap))
  if not ok then return nil, nil, tostring(meta) end
  local function str(v) return (type(v) == "string" and v ~= "") and v or nil end
  local entry = type(meta.model_entry) == "table" and meta.model_entry or nil
  return str(meta.provider), str(meta.model), why, entry
end

--- Pin the session buffer's backend: provider, model (nil when none is
--- resolved yet) and the model's list entry (nil when unlisted). Sets vim.b
--- straps_provider and the provider slot's buf_model_var, and for a
--- file-backed buffer writes { provider, model, model_entry } to the
--- transcript's .meta file, which open_session_file restores. When the model
--- is unchanged and no entry is given, the saved entry is kept. A failed write
--- warns once until a write succeeds, because a resume would then use the
--- global provider. Returns true when the pin is set, false plus the error
--- when the .meta write failed, nil for a non-session buffer, and nil plus an
--- error for an unknown provider name (nothing is pinned).
function M.set_session_pin(bufnr, provider, model, entry)
  if type(provider) ~= "string" or provider == ""
    or not vim.api.nvim_buf_is_valid(bufnr) or vim.b[bufnr].straps_session ~= true then
    return nil
  end
  local providers = require("straps.provider")
  if not providers.is_provider(provider) then return nil, providers.unknown_provider_error(provider) end
  if type(model) ~= "string" or model == "" then model = nil end
  if type(entry) ~= "table" or entry.id ~= model then entry = nil end
  local saved = vim.b[bufnr].straps_pin_saved
  if entry == nil and type(saved) == "table" and saved.provider == provider and saved.model == model
    and type(saved.entry) == "string" then
    local ok_decode, kept = pcall(vim.json.decode, saved.entry)
    if ok_decode and type(kept) == "table" and kept.id == model then entry = kept end
  end
  vim.b[bufnr].straps_provider = provider
  if model then
    vim.b[bufnr][providers.provider_slot(provider).buf_model_var] = model
  end
  if vim.bo[bufnr].buftype ~= "" then return true end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then return true end
  local mp = meta_path(_canon_path(name))
  local entry_json
  if entry then
    local ok_encode, encoded = pcall(vim.json.encode, entry)
    if ok_encode then entry_json = encoded else entry = nil end
  end
  if type(saved) == "table" and saved.provider == provider and saved.model == model and saved.entry == entry_json
    and saved.path == name and vim.fn.filereadable(mp) == 1 then
    return true
  end
  local ok, err = pcall(write_meta_fields, mp, { provider = provider, model = model or false, model_entry = entry or false })
  if ok then
    vim.b[bufnr].straps_pin_saved = { provider = provider, model = model, entry = entry_json, path = name }
    vim.b[bufnr].straps_pin_warned = nil
    return true
  end
  if not vim.b[bufnr].straps_pin_warned then
    vim.b[bufnr].straps_pin_warned = true
    vim.notify(("straps: could not save this session's provider to %s (%s); a resume will use the global provider")
      :format(mp, tostring(err)), vim.log.levels.WARN)
  end
  return false, tostring(err)
end
function M.codex_session_id(bufnr)
  local valid = bufnr and vim.api.nvim_buf_is_valid(bufnr)
  local id = valid and vim.b[bufnr].straps_codex_session_id or nil
  local mp
  if valid and vim.b[bufnr].straps_session == true and vim.bo[bufnr].buftype == "" then
    local name = vim.api.nvim_buf_get_name(bufnr)
    if name ~= "" then mp = meta_path(_canon_path(name)) end
  end
  if (type(id) ~= "string" or id == "") and mp then
    local stored = read_meta(mp).codex_session_id
    if type(stored) == "string" and stored ~= "" then id = stored end
  end
  if type(id) ~= "string" or id == "" then
    id = require("straps.oauth").uuid4()
    if mp then pcall(write_meta_fields, mp, { codex_session_id = id }) end
  end
  id = id:sub(1, 64)
  if valid then vim.b[bufnr].straps_codex_session_id = id end
  return id
end
--- A one-line summary of a transcript, read directly from disk (no buffer
--- load): the durable title when set, else the first non-empty user prompt,
--- else nil. Escaped/marker lines are unescaped; the summary is trimmed and
--- collapsed to a single line. pcall-safe; nil on any error.
function M.session_summary(path)
  local ap = _canon_path(path)
  local ok, summary = pcall(function()
    if vim.fn.filereadable(ap) == 0 then
      return nil
    end
    local t_size, t_ms, t_mns, t_cs, t_cns, m_size, m_ms, m_mns, m_cs, m_cns = _cache_key_stats(ap)
    local hit = summary_cache[ap]
    if hit and hit.t_size == t_size and hit.t_mtime_s == t_ms and hit.t_mtime_ns == t_mns
      and hit.t_ctime_s == t_cs and hit.t_ctime_ns == t_cns
      and hit.m_size == m_size and hit.m_mtime_s == m_ms and hit.m_mtime_ns == m_mns
      and hit.m_ctime_s == m_cs and hit.m_ctime_ns == m_cns then
      _cache_hits = _cache_hits + 1
      return hit.sum
    end
    _cache_misses = _cache_misses + 1
    local title = M.session_title(ap)
    local sum
    if title then
      sum = title
    else
      sum = _stream_first_prompt(ap)
    end
    summary_cache[ap] = {
      sum = sum,
      t_size = t_size, t_mtime_s = t_ms, t_mtime_ns = t_mns, t_ctime_s = t_cs, t_ctime_ns = t_cns,
      m_size = m_size, m_mtime_s = m_ms, m_mtime_ns = m_mns, m_ctime_s = m_cs, m_ctime_ns = m_cns,
    }
    _cache_stores = _cache_stores + 1
    return sum
  end)
  return ok and summary or nil
end

--- List *.straps transcripts in session_dir as
--- { {path, name, mtime, summary}, ... }, sorted most-recent first. `summary`
--- is the durable title or first user prompt (state.session_summary), nil when
--- the transcript has no prompt yet. opts.exclude omits a set of absolute
--- paths; opts.limit returns only that many of the most recent sessions and
--- reads no other transcript. pcall-safe; {} on any error or missing dir.
function M.list_sessions(opts)
  local ok, result = pcall(function()
    local dir = M.session_dir()
    if not dir then
      return {}
    end
    for p, _ in pairs(summary_cache) do
      if vim.startswith(p, dir .. "/") and not uv.fs_stat(p) then
        summary_cache[p] = nil
        _cache_prunes = _cache_prunes + 1
      end
    end
    local exclude = (type(opts) == "table" and type(opts.exclude) == "table") and opts.exclude or nil
    local entries = {}
    local root = vim.fn.fnamemodify(dir, ":p"):gsub("/+$", "")
    for name in vim.fs.dir(root) do
      local abs = root .. "/" .. name
      local wanted = vim.endswith(name, ".straps") and not vim.startswith(name, ".") and not (exclude and exclude[abs])
      local stat = wanted and uv.fs_stat(abs)
      if stat then entries[#entries + 1] = { path = abs, name = name, mtime = stat.mtime.sec } end
    end
    table.sort(entries, function(a, b)
      return a.mtime > b.mtime
    end)
    if type(opts) == "table" and opts.limit then entries = vim.list_slice(entries, 1, opts.limit) end
    for _, entry in ipairs(entries) do entry.summary = M.session_summary(entry.path) end
    return entries
  end)
  if ok and type(result) == "table" then
    return result
  end
  return {}
end

--- Open an existing transcript file as a session buffer. Reuses the buffer if
--- one already names the path, else bufadd + bufload; applies the session
--- buffer options (buftype="", swapfile=false, filetype="straps",
--- fsync=false on 0.12+) and restores the pin from the transcript's .meta file
--- (session_pin): vim.b straps_provider when it is unset, the provider's model
--- variable when that is unset too, and the saved model entry into the
--- provider's model list. A .meta file that is not a JSON object restores
--- nothing and warns; the next successful request replaces it. A transcript
--- with assistant turns and no saved provider warns once that it will use the
--- global provider (a transcript copied without its .meta, or one older than
--- the pin). Returns the bufnr.
function M.open_session_file(path)
  local abspath = vim.fn.fnamemodify(path, ":p")
  local bufnr = vim.fn.bufnr(abspath)
  if bufnr == -1 then bufnr = vim.fn.bufadd(abspath) end
  local _, scoped = registry.scope_parent(bufnr)
  if not scoped and not vim.b[bufnr].straps_session then
    require("straps.session_tools").resumed(bufnr, abspath)
  end
  if not vim.api.nvim_buf_is_loaded(bufnr) then
    load_transcript(bufnr)
  elseif vim.bo[bufnr].fileencoding ~= "utf-8" then
    M.note_loaded(bufnr)
  end
  vim.bo[bufnr].buftype = ""
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].filetype = "straps"
  vim.b[bufnr].straps_session = true
  draft_start(bufnr)
  if vim.fn.has("nvim-0.12") == 1 then
    vim.bo[bufnr].fsync = false
  end
  local pinned, model, why, entry = M.session_pin(abspath)
  local current = vim.b[bufnr].straps_provider
  local has_provider = current ~= nil and current ~= ""
  if why then
    vim.b[bufnr].straps_pin_saved = nil
    vim.notify("straps: " .. why .. "; " .. (has_provider
      and ("this session keeps provider " .. current .. ", and its next successful request rewrites the file")
      or "this session uses the global provider, and its next successful request rewrites the file"),
      vim.log.levels.WARN)
  elseif pinned and not has_provider then
    vim.b[bufnr].straps_provider = pinned
    local providers = require("straps.provider")
    if model and providers.is_provider(pinned) then
      local var = providers.provider_slot(pinned).buf_model_var
      local have = vim.b[bufnr][var]
      if have == nil or have == "" then vim.b[bufnr][var] = model end
      local ok_straps, straps = pcall(require, "straps")
      if ok_straps and type(straps) == "table" then
        providers.merge_model_entry(pinned, entry, rawget(straps, "config"))
      end
    end
    vim.b[bufnr].straps_pin_saved = {
      provider = pinned, model = model, entry = entry and vim.json.encode(entry) or nil,
      path = vim.api.nvim_buf_get_name(bufnr),
    }
  elseif not pinned and not has_provider then
    local ok_loop, loop = pcall(require, "straps.loop")
    local running = ok_loop and type(loop.running) == "function" and loop.running(bufnr)
    local found = 0
    if not running then
      for _, block in ipairs(M.list_blocks(bufnr)) do
        if block.kind == "assistant" then found = block.marker_lnum; break end
      end
    end
    if found > 0 then
      vim.schedule(function()
        vim.notify(fitting_notice({
          ("straps: %s has no saved provider; it will use the global provider (pick one with :StrapsProvider)")
            :format(vim.fs.basename(abspath)),
          "straps: no saved provider; using the global one (:StrapsProvider)",
        }), vim.log.levels.WARN)
      end)
    end
  end
  return bufnr
end

--- Append a block: marker line (+ compact-JSON attrs), then escaped content.
function M.append(bufnr, kind, attrs, text)
  local marker = MARKER_PREFIX .. M.marker_kind(kind, attrs) .. "]%%"
  if attrs and kind ~= "assistant" then
    marker = marker .. " " .. vim.json.encode(attrs)
  end
  local lines = { marker }
  if text ~= nil and text ~= "" then
    for _, l in ipairs(vim.split(M.utf8_scrub(text), "\n", { plain = true })) do
      lines[#lines + 1] = escape_line(l)
    end
  end
  local output = kind == "tool_use" or kind == "tool_result"
    or (kind == "assistant" and text ~= nil and text ~= "")
    or (kind == "user" and since_you_left.wants_output(bufnr) and M.notice_of(text) ~= nil)
  with_pin(bufnr, function()
    local tail = M.draft_row(bufnr) or vim.api.nvim_buf_line_count(bufnr)
    local row
    if buffer_is_blank(bufnr) then
      row = 0
      vim.api.nvim_buf_set_lines(bufnr, 0, tail, false, lines)
    else
      row = tail + 1
      table.insert(lines, 1, "")
      vim.api.nvim_buf_set_lines(bufnr, tail, tail, false, lines)
    end
    if output then since_you_left.output(bufnr, row) end
  end)
  -- Block boundary: persist a file-backed buffer (no-op on scratch buffers).
  M.persist(bufnr)
end

function M.holds_assistant_marker(bufnr, row, phase)
  return vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] == MARKER_PREFIX .. M.marker_kind("assistant",
    { phase = phase }) .. "]%%"
end

function M.set_marker_phase(bufnr, row, from, to)
  M.ensure_loaded(bufnr)
  local old, new = M.marker_kind("assistant", { phase = from }), M.marker_kind("assistant", { phase = to })
  vim.api.nvim_buf_set_text(bufnr, row, #MARKER_PREFIX, row, #MARKER_PREFIX + #old, { new })
  M.persist(bufnr)
end

local line_length_ns = vim.api.nvim_create_namespace("straps.line_length")

local function line_length(bufnr, row)
  local id = vim.api.nvim_buf_set_extmark(bufnr, line_length_ns, row, 2147483647, { strict = false })
  local col = vim.api.nvim_buf_get_extmark_by_id(bufnr, line_length_ns, id, {})[2]
  vim.api.nvim_buf_del_extmark(bufnr, line_length_ns, id)
  return col
end

local function write_text(bufnr, locate, text, output)
  local first_row
  with_pin(bufnr, function()
    local row = locate()
    if not row then return end
    local pieces = vim.split(M.utf8_scrub(text), "\n", { plain = true })
    for index = 2, #pieces do pieces[index] = escape_line(pieces[index]) end
    if row < 0 then
      pieces[1] = escape_line(pieces[1])
      vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, pieces)
      first_row = 0
    else
      local width = line_length(bufnr, row)
      local head = vim.api.nvim_buf_get_text(bufnr, row, 0, row, math.min(width, #MARKER_PREFIX), {})[1]
      local mk, minline
      if head == MARKER_PREFIX then
        local kind, _, inline = match_marker(vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1])
        mk, minline = kind, inline
      end
      first_row = mk and not minline and row + 1 or row
      if pieces[1] == "" and #pieces > 1 and first_row == row and width > 0 then first_row = row + 1 end
      if mk and not minline then
        pieces[1] = escape_line(pieces[1])
        vim.api.nvim_buf_set_lines(bufnr, row + 1, row + 1, false, pieces)
      else
        local column, line = width, head .. pieces[1]
        if (width < #MARKER_PREFIX and vim.startswith(line, MARKER_PREFIX)) or (width < #ESC_PREFIX and vim.startswith(line, ESC_PREFIX)) then
          column, pieces[1] = 0, ESC_PREFIX .. line
        end
        vim.api.nvim_buf_set_text(bufnr, row, column, row, width, pieces)
      end
    end
  end)
  if output and first_row and text ~= "" then since_you_left.output(bufnr, first_row) end
  return first_row ~= nil
end

--- Append raw text at the buffer tail (streaming deltas into the current
--- block); text may contain "\n".
function M.append_text(bufnr, text, output)
  write_text(bufnr, function() return M.transcript_end(bufnr) - 1 end, text, output)
end

local function block_end(bufnr, marker)
  local last, at = M.transcript_end(bufnr), marker + 1
  while at < last do
    local lines = vim.api.nvim_buf_get_lines(bufnr, at, math.min(at + 256, last), false)
    for i, line in ipairs(lines) do
      if vim.startswith(line, MARKER_PREFIX) and match_marker(line) then return at + i - 2, true end
    end
    at = at + #lines
  end
  return last - 1, false
end

function M.append_block_text(bufnr, marker, written, text)
  return write_text(bufnr, function()
    if marker >= M.transcript_end(bufnr) then return nil end
    local row, followed = block_end(bufnr, marker)
    local blank = #written:match("\n*$") + 1
    if followed and row - blank >= marker then
      local tail = vim.api.nvim_buf_get_lines(bufnr, row - blank + 1, row + 1, false)
      if vim.iter(tail):all(function(line) return line == "" end) then row = row - 1 end
    end
    return row
  end, text, true)
end

function M.insert_before_trailing_user(bufnr, text, lines)
  M.ensure_loaded(bufnr)
  if not lines then
    lines = { MARKER_PREFIX .. "user]%%" }
    for _, line in ipairs(vim.split(M.utf8_scrub(text), "\n", { plain = true })) do lines[#lines + 1] = escape_line(line) end
  end
  lines[#lines + 1] = ""
  with_pin(bufnr, function()
    local blocks = M.list_blocks(bufnr)
    local row = blocks[#blocks].marker_lnum - 1
    vim.api.nvim_buf_set_lines(bufnr, row, row, false, lines)
    if since_you_left.wants_output(bufnr) and M.notice_of(text) ~= nil then since_you_left.output(bufnr, row) end
  end)
  M.persist(bufnr)
end

--- Append an empty user marker unless the last block already is one.
function M.ensure_trailing_user(bufnr)
  M.ensure_loaded(bufnr)
  local blocks = parse_blocks(bufnr)
  local last = blocks[#blocks]
  if last and last.kind == "user" and last.content == "" then
    M.persist(bufnr) -- block boundary reached with nothing to append
    return
  end
  M.append(bufnr, "user", nil, "") -- appends + persists
end

--- Fill the trailing EMPTY user block with text (the launch path: an
--- instruction from the command line, stdin piped into the session). Lines go
--- through escape_line like append's, so piped text that reads as a marker
--- cannot forge a block. Errors unless the last block is an empty user block.
function M.seed_user(bufnr, text, instruction)
  M.ensure_loaded(bufnr)
  text = M.utf8_scrub(text)
  local blocks = parse_blocks(bufnr)
  local last = blocks[#blocks]
  if not (last and last.kind == "user" and last.content == "") then
    error("straps.state.seed_user: the transcript does not end on an empty user block", 0)
  end
  local lines = {}
  for _, l in ipairs(vim.split(text, "\n", { plain = true })) do
    lines[#lines + 1] = escape_line(l)
  end
  with_pin(bufnr, function()
    local tail = M.draft_row(bufnr) or vim.api.nvim_buf_line_count(bufnr)
    if instruction ~= nil then
      local n = instruction == "" and 0 or #vim.split(instruction, "\n", { plain = true })
      table.insert(lines, 1, ("%%%%[straps:user_seed]%%%% %d %s"):format(n, vim.fn.sha256(n .. ":" .. text)))
      vim.api.nvim_buf_set_lines(bufnr, M.list_blocks(bufnr)[#blocks].marker_lnum - 1, tail, false, lines)
    else
      vim.api.nvim_buf_set_lines(bufnr, tail, tail, false, lines)
    end
  end)
  M.persist(bufnr)
end

--- Add text to the trailing user block (creating one when the transcript ends
--- elsewhere), after a blank line when the block already has content. Lines
--- are escaped like seed_user's.
function M.add_to_trailing_user(bufnr, text)
  M.ensure_loaded(bufnr)
  if M.last_user_text(bufnr) == nil then
    M.append(bufnr, "user", nil, "")
  end
  local lines = (M.last_user_text(bufnr) or "") ~= "" and { "" } or {}
  for _, l in ipairs(vim.split(M.utf8_scrub(text), "\n", { plain = true })) do
    lines[#lines + 1] = escape_line(l)
  end
  with_pin(bufnr, function()
    local tail = M.draft_row(bufnr) or vim.api.nvim_buf_line_count(bufnr)
    vim.api.nvim_buf_set_lines(bufnr, tail, tail, false, lines)
  end)
  M.persist(bufnr)
end

--- Repair a transcript that was interrupted mid-tool (Neovim killed, or the
--- process died, while a tool was in flight): persist() runs at block
--- boundaries, so the file can hold a tool_use whose tool_result was never
--- appended, and the API rejects an unpaired tool_use. Appends an error
--- tool_result for each such block so the transcript is sendable again, then
--- restores the trailing user block (the tail was a tool marker, so there was
--- nowhere to type). Returns the number of results appended.
---
--- Only a TRAILING orphan run is healed — one where nothing but tool blocks
--- follows the first unpaired tool_use, which is exactly the shape an interrupt
--- leaves. An orphan with later user/assistant conversation after it is a
--- hand-mangled transcript, not an interrupted one: appending a result at the
--- end would not pair it (the result must sit in the user message immediately
--- following its tool_use), so it is left alone to fail loudly at send.
--- A session with a live run is likewise left alone; see the guard below.
function M.heal_interrupted(bufnr)
  -- Never heal a session that is still RUNNING: a tool in flight looks exactly
  -- like an interrupted one (its tool_use is written, its result is not), and
  -- resuming can land on a live buffer — open_session_file reuses the loaded
  -- buffer for a path, and while a subagent runs the newest saved session is
  -- that running child, which is what bare :StrapsResume picks. Healing there
  -- would tell the model a tool failed while it is still working, and the real
  -- result lands afterwards, leaving two results for one tool_use_id.
  local ok_loop, loop = pcall(require, "straps.loop")
  if ok_loop and loop.running(bufnr) then
    return 0
  end
  local blocks = M.list_blocks(bufnr)
  local paired = {} -- tool_use id -> true once a tool_result answers it
  for _, b in ipairs(blocks) do
    local id = b.attrs and b.attrs.id
    if id and b.kind == "tool_result" then
      paired[id] = true
    end
  end
  -- First unpaired tool_use, and whether only tool blocks follow it.
  local first_orphan
  for i, b in ipairs(blocks) do
    local id = b.attrs and b.attrs.id
    if b.kind == "tool_use" and id and not paired[id] then
      first_orphan = i
      break
    end
  end
  if not first_orphan then
    return 0
  end
  for i = first_orphan, #blocks do
    local kind = blocks[i].kind
    if kind ~= "tool_use" and kind ~= "tool_result" then
      return 0 -- conversation resumed after the orphan: not an interrupt
    end
  end
  local n = 0
  for i = first_orphan, #blocks do
    local b = blocks[i]
    local id = b.attrs and b.attrs.id
    if b.kind == "tool_use" and id and not paired[id] then
      M.append(bufnr, "tool_result", { id = id, is_error = true },
        "run interrupted before this tool finished")
      paired[id] = true
      n = n + 1
    end
  end
  M.ensure_trailing_user(bufnr)
  return n
end

--- Content of the trailing user block, or nil if the last block isn't user.
function M.last_user_text(bufnr)
  local blocks = M.list_blocks(bufnr)
  local block = blocks[#blocks]
  if not (block and block.kind == "user") then return nil end
  local marker = vim.api.nvim_buf_get_lines(bufnr, block.marker_lnum - 1, block.marker_lnum, false)[1]
  local _, _, inline = match_marker(marker)
  local lines = { inline }
  for _, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, block.first_lnum - 1, block.last_lnum, false)) do
    lines[#lines + 1] = unescape_line(line)
  end
  return block_content("user", block.attrs, lines, true)
end

local session_n = 0

local function create_session_file(dir)
  while true do
    session_n = session_n + 1
    local path = vim.fn.fnamemodify(dir .. "/" .. os.date("%Y%m%d-%H%M%S") .. "-" .. session_n .. ".straps", ":p")
    local fd, err, code = uv.fs_open(path, "wx", 420)
    if fd then
      uv.fs_close(fd)
      return path
    end
    if code ~= "EEXIST" then error(err, 0) end
  end
end

--- Create a durable, file-backed session buffer: buffer name = an absolute
--- <date>-<n>.straps path under session_dir(), buftype="" so :w works; then
--- system block + trailing empty user marker, persisted to disk. If the dir
--- can't be created/written, degrade to an ephemeral nofile buffer
--- (straps://session/n, notify once) so the harness still runs.
--- @param opts table? forwarded to fn.system_prompt (e.g. { subagent = true,
---   readonly = true, tools = {...} } from tool.spawn, so the composed
---   prompt can adapt to the child's shape).
function M.new_session(opts)
  local bufnr
  local dir = M.session_dir()
  if dir then
    local path
    local ok = pcall(function()
      path = create_session_file(dir)
      local b = vim.fn.bufadd(path)
      require("straps.quiet_load").with_ignored({ "BufEnter", "BufWinEnter" }, function() load_transcript(b) end)
      apply_session_opts(b)
      bufnr = b
    end)
    if not ok then
      if path then os.remove(path) end
      bufnr = nil
    end
  end
  if not bufnr then
    -- Ephemeral fallback: no persistence, but the harness still runs.
    session_n = session_n + 1
    bufnr = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(bufnr, "straps://session/" .. session_n)
    vim.bo[bufnr].buftype = "nofile"
    vim.bo[bufnr].bufhidden = "hide"
    vim.bo[bufnr].swapfile = false
    vim.bo[bufnr].filetype = "straps"
    vim.b[bufnr].straps_session = true
    pcall(vim.notify,
      "straps: session dir unavailable — using an ephemeral (unsaved) transcript",
      vim.log.levels.WARN)
  end

  -- fn.system_prompt is registered by provider.register(); fall back so a
  -- bare registry (e.g. in tests) still yields a usable session.
  local prompt = registry.try_call("fn.system_prompt", opts)
    or "You are Cinch, a coding agent running inside Neovim via straps.nvim."
  M.append(bufnr, "system", nil, prompt) -- persists (block boundary)
  M.ensure_trailing_user(bufnr) -- persists
  return bufnr
end

for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
  if vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].buftype == "" and holds_transcript(bufnr) then M.note_loaded(bufnr) end
end

return M
