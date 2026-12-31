-- straps/layers/files.lua — the FILES layer: buffered file I/O (read/write/
-- edit/patch), its concurrent-editor primitives, and the after-write hook.
-- tools.lua registers the layer's prompt-fragment slot, fn.system_prompt_layer.files, which returns ''.

local M = {}

function M.register_tools()
  local registry = require("straps.registry")
  local define = registry.define_default

  -- ---------------------------------------------------------------- read_file

  define({
    name = "tool.read_file",
    kind = "tool",
    capability = "read",
    doc = "Read a file through its Neovim buffer, so open unsaved changes are"
      .. " the source of truth (matching edit/write paths). A note is prepended"
      .. " when the file changed on disk since load or was modified by another"
      .. " session (a competing editor). Returns the content with"
      .. " 1-based line numbers in the form '  N<TAB>line'. Parameters: path"
      .. " (required) — absolute or cwd-relative path of the file to read; offset"
      .. " (optional, default 1) — 1-based line number to start reading from; limit"
      .. " (optional) — maximum number of lines to return. At most 2000 lines are"
      .. " returned per call; if the file has more, the output ends with a truncation"
      .. " note telling you the next offset to use.",
    input_schema = {
      type = "object",
      properties = {
        path = { type = "string", description = "Path of the file to read." },
        offset = { type = "integer", description = "1-based line number to start from (default 1)." },
        limit = { type = "integer", description = "Maximum number of lines to return (capped at 2000)." },
      },
      required = { "path" },
    },
    source = [==[
return function(input, ctx)
  local path = input.path
  if type(path) ~= "string" or path == "" then
    error("read_file: path must be a non-empty string", 0)
  end
  local full = require("straps.state").file_path(path, "read_file")
  local existing = -1
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b) == full then existing = b break end
  end
  if existing == -1 and vim.fn.filereadable(full) ~= 1 then
    error("read_file: cannot open " .. tostring(path) .. ": no such file", 0)
  end
  local buf = vim.fn.bufadd(full)
  if not buf or buf == 0 then
    error("read_file: could not create a buffer for " .. tostring(path), 0)
  end
  local registry = require("straps.registry")
  local ok_load, load_err = pcall(registry.call, "fn.load_file_buf", buf)
  if not ok_load then
    error("read_file: could not load " .. tostring(path) .. " (is it a directory?): " .. tostring(load_err), 0)
  end

  -- Concurrent-editor checks: reads surface a competing editor as a NOTE,
  -- not an error — a safe reload refreshes the content below; a modified
  -- buffer stays the source of truth and is returned as-is.
  local notes = {}
  local st, rerr = registry.call("fn.reconcile_buf", buf)
  if st == nil then
    notes[#notes + 1] = "note: " .. input.path .. " " .. tostring(rerr)
  elseif st == "reloaded" then
    notes[#notes + 1] = "note: " .. input.path .. " changed on disk since it was"
      .. " last loaded — an external process or another agent is editing it;"
      .. " reloaded, this read returns the new content"
  end
  local wok, werr = registry.call("fn.check_writer", ctx and ctx.bufnr, buf)
  if wok == nil then
    notes[#notes + 1] = "note: " .. input.path .. " " .. tostring(werr)
  end
  registry.call("fn.mark_seen", ctx and ctx.bufnr, buf, false)

  local total = vim.api.nvim_buf_line_count(buf)
  local offset = math.max(1, math.floor(tonumber(input.offset) or 1))
  local limit = math.min(math.floor(tonumber(input.limit) or 2000), 2000)
  if offset > total then
    local msg = string.format("read_file: %s has %d lines; offset %d is past the end", input.path, total, offset)
    if #notes > 0 then msg = table.concat(notes, "\n") .. "\n" .. msg end
    return msg
  end
  local last = math.min(total, offset + limit - 1)
  local out = {}
  for _, n in ipairs(notes) do out[#out + 1] = n end
  local lines = vim.api.nvim_buf_get_lines(buf, offset - 1, last, false)
  for i = offset, last do
    out[#out + 1] = string.format("  %d\t%s", i, lines[i - offset + 1])
  end
  if last < total then
    out[#out + 1] = string.format(
      "[truncated: showing lines %d-%d of %d; call read_file again with offset=%d to continue]",
      offset, last, total, last + 1)
  end
  return table.concat(out, "\n")
end
]==],
  })

  -- --------------------------------------------------------------- write_file

  define({
    name = "tool.write_file",
    kind = "tool",
    capability = "edit",
    doc = "Write content to a file, creating parent directories as needed and"
      .. " overwriting the file if it exists. The write goes THROUGH the file's"
      .. " Neovim buffer (loaded/created as needed and reused if already open, so"
      .. " unsaved user changes are respected): the whole buffer is replaced in a"
      .. " single undoable step and then written to disk, so the change lands in"
      .. " the file's native undo history — the user can revert it with `u`,"
      .. " `:earlier`, or undotree. Fails with a clear error when the file"
      .. " changed under this session (another agent or external process is"
      .. " editing it) — re-read the file and reapply the change. When the save fails,"
      .. " or the content has a character the file's encoding cannot represent, the call"
      .. " errors and the buffer returns to its text before the call. After writing,"
      .. " hook.after_write fires; if it"
      .. " returns a string (e.g. linter output), it is appended to the tool"
      .. " result. Parameters: path (required) — destination file path; content"
      .. " (required) — the complete new file contents.",
    input_schema = {
      type = "object",
      properties = {
        path = { type = "string", description = "Destination file path." },
        content = { type = "string", description = "Complete file contents to write." },
      },
      required = { "path", "content" },
    },
    source = [==[
return function(input, ctx)
  local registry = require("straps.registry")
  local path = input.path
  if type(path) ~= "string" or path == "" then
    error("write_file: path must be a non-empty string", 0)
  end
  if type(input.content) ~= "string" then
    error("write_file: content must be a string; pass an empty string to write an empty file", 0)
  end
  local full = require("straps.state").file_path(path, "write_file")
  local dir = vim.fn.fnamemodify(full, ":h")
  if dir ~= "" and dir ~= "." and vim.fn.isdirectory(dir) == 0 then
    vim.fn.mkdir(dir, "p")
  end

  -- Get (or create) the file's buffer and load it, WITHOUT wiping an already
  -- open buffer: bufadd returns the existing bufnr if the file is open, and
  -- fn.load_file_buf is a no-op when it is already loaded (unsaved user changes stay).
  local bok, buf = pcall(vim.fn.bufadd, full)
  if not bok or not buf or buf == 0 then
    error("write_file: could not create a buffer for " .. tostring(path) .. ": " .. tostring(buf), 0)
  end
  local lok, lerr = pcall(registry.call, "fn.load_file_buf", buf)
  if not lok then
    error("write_file: could not load " .. tostring(path) .. " (is it a directory?): " .. tostring(lerr), 0)
  end

  -- Concurrent-editor checks: a disk change under the buffer or another
  -- session's unseen write is an ERROR for the agent to react to (re-read,
  -- reapply) — never a merge. A safe reload only refreshes what the next
  -- read returns; this write never lands on content the caller has not seen.
  local st, rerr = registry.call("fn.reconcile_buf", buf)
  if st == nil then
    error("write_file: " .. tostring(path) .. " " .. tostring(rerr), 0)
  elseif st == "reloaded" then
    error("write_file: " .. tostring(path) .. " changed on disk since its buffer"
      .. " was loaded — another agent or external process is editing this file;"
      .. " the buffer has been reloaded from disk, re-read the file and reapply"
      .. " your change if it still applies", 0)
  end
  local wok, werr = registry.call("fn.check_writer", ctx and ctx.bufnr, buf)
  if wok == nil then
    error("write_file: " .. tostring(path) .. " " .. tostring(werr), 0)
  end

  -- Split content into buffer lines. A trailing "\n" in the content maps to the
  -- file's final EOL (the buffer's implicit trailing newline), NOT an extra
  -- blank line; content with no trailing newline is written without one.
  local content = input.content
  if vim.bo[buf].fileformat == "dos" then content = content:gsub("\r\n", "\n") end
  local lines = vim.split(content, "\n", { plain = true })
  local eol = true
  if content ~= "" and lines[#lines] == "" then
    table.remove(lines) -- drop the "" produced by the trailing newline
  else
    eol = false -- no trailing newline in the requested content
  end

  local save_note = registry.call("fn.save_file_buf", buf, "write_file", path, function()
    vim.bo[buf].fixendofline = false
    vim.bo[buf].endofline = eol
    if vim.b[buf].straps_quiet_load then vim.b[buf].straps_tool_nofixeol = true end
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  end)

  registry.call("fn.mark_seen", ctx and ctx.bufnr, buf, true)

  local n = vim.api.nvim_buf_line_count(buf)
  local result = string.format(
    "wrote %s (%d line%s) — undo with u in the buffer", path, n, n == 1 and "" or "s")
  if type(save_note) == "string" then result = result .. "\n" .. save_note end
  local hook_results, hook_errors = registry.call_hooks("hook.after_write", path, ctx)
  for _, extra in ipairs(hook_results) do
    if type(extra) == "string" and extra ~= "" then
      result = result .. "\n" .. extra
    end
  end
  for _, e in ipairs(hook_errors) do
    result = result .. "\n[hook " .. e.name .. " error: " .. e.err .. "]"
  end
  return result
end
]==],
  })

  -- ---------------------------------------------------------------- edit_file

  define({
    name = "tool.edit_file",
    kind = "tool",
    capability = "edit",
    doc = "Edit a file by exact plain-text replacement. old_string is matched"
      .. " literally (no regex or Lua patterns) against the file's CURRENT buffer"
      .. " contents (so unsaved user edits are seen). Errors if old_string is not"
      .. " found, or if it occurs more than once and replace_all is not true —"
      .. " include enough surrounding context to make it unique. The edit is"
      .. " applied through the file's buffer as a single undoable step and then"
      .. " written to disk, so it lands in the file's native undo history — the"
      .. " user can revert it with `u`, `:earlier`, or undotree. Fails with a"
      .. " clear error when the file changed under this session (another agent"
      .. " or external process is editing it) — re-read and reapply. When the save fails,"
      .. " or the new text has a character the file's encoding cannot represent, the call"
      .. " errors and the buffer returns to its text before the call."
      .. " hook.after_write"
      .. " fires (its string return, if any, is appended to the result)."
      .. " Parameters: path (required); old_string (required) — exact text to"
      .. " replace; new_string (required) — replacement text, empty to delete the match; replace_all"
      .. " (optional, default false) — replace every occurrence.",
    input_schema = {
      type = "object",
      properties = {
        path = { type = "string", description = "Path of the file to edit." },
        old_string = { type = "string", description = "Exact text to find (plain text, no patterns)." },
        new_string = { type = "string", description = "Text to replace it with." },
        replace_all = { type = "boolean", description = "Replace all occurrences (default false)." },
      },
      required = { "path", "old_string", "new_string" },
    },
    source = [==[
return function(input, ctx)
  local registry = require("straps.registry")
  local path = input.path
  local old, new = input.old_string, input.new_string
  if type(path) ~= "string" or path == "" then
    error("edit_file: path must be a non-empty string", 0)
  end
  if type(old) ~= "string" or old == "" then
    error("edit_file: old_string must be a non-empty string", 0)
  end
  if type(new) ~= "string" then
    error("edit_file: new_string must be a string; pass an empty string to delete the matched text", 0)
  end
  local full = require("straps.state").file_path(path, "edit_file")

  -- Load (or reuse) the file's buffer; the buffer's current lines are the
  -- haystack, so an already-open buffer's unsaved edits are matched as-is.
  local bok, buf = pcall(vim.fn.bufadd, full)
  if not bok or not buf or buf == 0 then
    error("edit_file: could not create a buffer for " .. tostring(path) .. ": " .. tostring(buf), 0)
  end
  local lok, lerr = pcall(registry.call, "fn.load_file_buf", buf)
  if not lok then
    error("edit_file: could not load " .. tostring(path) .. " (is it a directory?): " .. tostring(lerr), 0)
  end

  -- Concurrent-editor checks BEFORE reading the haystack: a disk change or
  -- another session's unseen write is an ERROR for the agent (re-read,
  -- reapply) — never a merge; the edit never matches against stale content.
  local st, rerr = registry.call("fn.reconcile_buf", buf)
  if st == nil then
    error("edit_file: " .. tostring(path) .. " " .. tostring(rerr), 0)
  elseif st == "reloaded" then
    error("edit_file: " .. tostring(path) .. " changed on disk since its buffer"
      .. " was loaded — another agent or external process is editing this file;"
      .. " the buffer has been reloaded from disk, re-read the file and reapply"
      .. " your change if it still applies", 0)
  end
  local wok, werr = registry.call("fn.check_writer", ctx and ctx.bufnr, buf)
  if wok == nil then
    error("edit_file: " .. tostring(path) .. " " .. tostring(werr), 0)
  end

  if vim.bo[buf].fileformat == "dos" then old, new = (old:gsub("\r\n", "\n")), (new:gsub("\r\n", "\n")) end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local text = table.concat(lines, "\n")

  -- Count occurrences with plain-text find (no Lua patterns).
  local count, pos = 0, 1
  while true do
    local s, e = string.find(text, old, pos, true)
    if not s then break end
    count = count + 1
    pos = e + 1
  end
  if count == 0 then
    error("edit_file: old_string not found in " .. path, 0)
  end
  if count > 1 and not input.replace_all then
    error(string.format(
      "edit_file: old_string matches %d times in %s; add more context to make it unique, or set replace_all=true",
      count, path), 0)
  end

  -- Map a 0-based byte offset in `text` (lines joined by "\n") to a buffer
  -- (row, col) position, both 0-based, col in bytes within the line.
  local function pos_of(off)
    local row = 0
    while row < #lines do
      local llen = #lines[row + 1]
      if off <= llen then
        return row, off
      end
      off = off - llen - 1 -- consume the line and its joining newline
      row = row + 1
    end
    return row, off
  end

  local save_note = registry.call("fn.save_file_buf", buf, "edit_file", path, function()
    if input.replace_all then
      -- Rebuild the whole text once and set every line in a single undoable
      -- step, so one `u` reverts all replacements.
      local parts, idx = {}, 1
      while true do
        local s, e = string.find(text, old, idx, true)
        if not s then break end
        parts[#parts + 1] = text:sub(idx, s - 1)
        parts[#parts + 1] = new
        idx = e + 1
      end
      parts[#parts + 1] = text:sub(idx)
      local out = table.concat(parts)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(out, "\n", { plain = true }))
    else
      -- Single occurrence: a precise set_text over just the matched byte range.
      local s, e = string.find(text, old, 1, true)
      local srow, scol = pos_of(s - 1)
      local erow, ecol = pos_of(e)
      vim.api.nvim_buf_set_text(buf, srow, scol, erow, ecol, vim.split(new, "\n", { plain = true }))
    end
  end)

  registry.call("fn.mark_seen", ctx and ctx.bufnr, buf, true)

  local n = input.replace_all and count or 1
  local result = string.format(
    "edited %s (%d replacement%s) — undo with u in the buffer",
    path, n, n == 1 and "" or "s")
  if type(save_note) == "string" then result = result .. "\n" .. save_note end
  local hook_results, hook_errors = registry.call_hooks("hook.after_write", path, ctx)
  for _, extra in ipairs(hook_results) do
    if type(extra) == "string" and extra ~= "" then
      result = result .. "\n" .. extra
    end
  end
  for _, e in ipairs(hook_errors) do
    result = result .. "\n[hook " .. e.name .. " error: " .. e.err .. "]"
  end
  return result
end
]==],
  })

  -- --------------------------------------------------------------- patch_file

  define({
    name = "tool.patch_file",
    kind = "tool",
    capability = "edit",
    doc = "Apply one or more structured line-range hunks to a file through its"
      .. " live Neovim buffer. Each hunk is {start_line, end_line, new_text,"
      .. " expected_old_text?}: 1-based inclusive lines to replace; for insertion,"
      .. " set end_line to start_line-1. Hunks are validated for overlap/staleness,"
      .. " buffer edit, saved to disk, and hook.after_write fires. Fails with a"
      .. " clear error when the file changed under this session (another agent"
      .. " or external process is editing it) — re-read and reapply. When the save fails,"
      .. " or the new text has a character the file's encoding cannot represent, the call"
      .. " errors and the buffer returns to its text before the call. This is the"
      .. " structured alternative to exact-string edit_file when line ranges are"
      .. " already known. Parameters: path (required); hunks (required array).",
    input_schema = {
      type = "object",
      properties = {
        path = { type = "string", description = "Path of the file to patch." },
        hunks = {
          type = "array",
          description = "Line hunks: {start_line, end_line, new_text}. Use end_line=start_line-1 for insertion.",
          items = {
            type = "object",
            properties = {
              start_line = { type = "integer", description = "1-based first line to replace, or insertion point." },
              end_line = { type = "integer", description = "1-based last line to replace; may be start_line-1 for insertion." },
              new_text = { type = "string", description = "Replacement text for this range." },
              expected_old_text = { type = "string", description = "Optional exact text expected in the live buffer range before patching." },
            },
            required = { "start_line", "end_line", "new_text" },
          },
        },
      },
      required = { "path", "hunks" },
    },
    source = [==[
return function(input, ctx)
  local registry = require("straps.registry")
  local path = input.path
  if type(path) ~= "string" or path == "" then
    error("patch_file: path must be a non-empty string", 0)
  end
  if type(input.hunks) ~= "table" or #input.hunks == 0 then
    error("patch_file: hunks must be a non-empty array", 0)
  end
  local full = require("straps.state").file_path(path, "patch_file")
  local bok, buf = pcall(vim.fn.bufadd, full)
  if not bok or not buf or buf == 0 then
    error("patch_file: could not create a buffer for " .. tostring(path) .. ": " .. tostring(buf), 0)
  end
  local lok, lerr = pcall(registry.call, "fn.load_file_buf", buf)
  if not lok then
    error("patch_file: could not load " .. tostring(path) .. " (is it a directory?): " .. tostring(lerr), 0)
  end

  -- Concurrent-editor checks BEFORE validating ranges: a disk change or
  -- another session's unseen write is an ERROR for the agent (re-read,
  -- reapply) — never a merge; hunks never apply to stale line numbers.
  local st, rerr = registry.call("fn.reconcile_buf", buf)
  if st == nil then
    error("patch_file: " .. tostring(path) .. " " .. tostring(rerr), 0)
  elseif st == "reloaded" then
    error("patch_file: " .. tostring(path) .. " changed on disk since its buffer"
      .. " was loaded — another agent or external process is editing this file;"
      .. " the buffer has been reloaded from disk, re-read the file and reapply"
      .. " your change if it still applies", 0)
  end
  local wok, werr = registry.call("fn.check_writer", ctx and ctx.bufnr, buf)
  if wok == nil then
    error("patch_file: " .. tostring(path) .. " " .. tostring(werr), 0)
  end

  local line_count = vim.api.nvim_buf_line_count(buf)
  local function without_cr(text)
    return vim.bo[buf].fileformat == "dos" and type(text) == "string" and text:gsub("\r\n", "\n") or text
  end
  local hunks, problems = {}, {}
  for i, h in ipairs(input.hunks) do
    local s, e = tonumber(h.start_line), tonumber(h.end_line)
    local text = without_cr(h.new_text)
    if not s or not e or s % 1 ~= 0 or e % 1 ~= 0 or type(text) ~= "string" then
      problems[#problems + 1] = ("#%d: needs integer start_line/end_line and string new_text"):format(i)
    elseif s < 1 or e < s - 1 then
      problems[#problems + 1] = ("#%d: invalid range %s-%s"):format(i, tostring(s), tostring(e))
    elseif s > line_count + 1 or e > line_count then
      problems[#problems + 1] = ("#%d: range %d-%d outside file with %d lines"):format(i, s, e, line_count)
    else
      hunks[#hunks + 1] = {
        idx = i,
        s = math.floor(s),
        e = math.floor(e),
        text = text,
        expected = type(h.expected_old_text) == "string" and without_cr(h.expected_old_text) or nil,
      }
    end
  end
  table.sort(hunks, function(a, b) return a.s < b.s end)
  for i = 2, #hunks do
    if hunks[i].s <= hunks[i - 1].e then
      problems[#problems + 1] = ("#%d overlaps #%d"):format(hunks[i].idx, hunks[i - 1].idx)
    end
  end
  local live_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local function slice_lines(lines, first, last)
    local out = {}
    for i = first, last do out[#out + 1] = lines[i] end
    return out
  end
  for _, h in ipairs(hunks) do
    if h.expected ~= nil then
      local actual = ""
      if h.e >= h.s then
        actual = table.concat(slice_lines(live_lines, h.s, h.e), "\n")
      end
      local expected = h.expected:gsub("\n$", "")
      if actual ~= expected then
        problems[#problems + 1] = ("#%d: expected_old_text mismatch at %d-%d"):format(h.idx, h.s, h.e)
      end
    end
  end
  if #problems > 0 then
    error("patch_file: refused:\n" .. table.concat(problems, "\n"), 0)
  end

  local function split_replacement(text)
    if text == "" then return {} end
    local lines = vim.split(text, "\n", { plain = true })
    if lines[#lines] == "" then table.remove(lines) end
    return lines
  end

  local save_note = registry.call("fn.save_file_buf", buf, "patch_file", path, function()
    for i = #hunks, 1, -1 do
      local h = hunks[i]
      vim.api.nvim_buf_set_lines(buf, h.s - 1, h.e, false, split_replacement(h.text))
    end
  end)
  registry.call("fn.mark_seen", ctx and ctx.bufnr, buf, true)

  local result = string.format("patched %s (%d hunk%s) — undo with u in the buffer",
    path, #hunks, #hunks == 1 and "" or "s")
  if type(save_note) == "string" then result = result .. "\n" .. save_note end
  local hook_results, hook_errors = registry.call_hooks("hook.after_write", path, ctx)
  for _, extra in ipairs(hook_results) do
    if type(extra) == "string" and extra ~= "" then
      result = result .. "\n" .. extra
    end
  end
  for _, e in ipairs(hook_errors) do
    result = result .. "\n[hook " .. e.name .. " error: " .. e.err .. "]"
  end
  return result
end
]==],
  })

  -- --------------------------------------------------------- fn.load_file_buf

  define({
    name = "fn.load_file_buf",
    kind = "fn",
    doc = "Load a file buffer for a tool. Called as (buf) -> loaded_now; raises what bufload raises."
      .. " A buffer that is not loaded and whose name starts with a URI scheme (term://, oil://, zipfile://) is"
      .. " refused with 'load_file_buf: not a file path: <name>' and is not loaded."
      .. " An already loaded buffer is returned untouched (false). Otherwise the buffer is loaded with"
      .. " OptionSet, BufReadPre, BufRead/BufReadPost, BufNewFile, BufEnter, BufWinEnter, BufLeave and"
      .. " BufWinLeave ignored, so plugins that attach on those events (gitsigns, for one) skip files an"
      .. " agent only reads. Then :filetype detect runs (when detection is on, so FileType, LSP and"
      .. " tree-sitter attach as usual), then BufReadPost runs inside the buffer for each augroup in"
      .. " config.quiet_load_groups (default { 'nvim.editorconfig' }; false runs none) and for"
      .. " StrapsFindingsMarks, with modelines applied after each; an error in one group is reported with"
      .. " vim.notify at WARN and does not stop the others. The buffer is marked b:straps_quiet_load;"
      .. " the first time it appears in a window (floats included), BufReadPost runs for every group."
      .. " BufReadPre never runs for it. A file whose name matches a BufReadPre or BufReadCmd autocmd"
      .. " pattern other than * (gzip's *.gz) loads with every event, because those"
      .. " plugins produce the buffer contents. While a one-shot (once) BufReadPre, BufRead, BufReadPost or"
      .. " BufNewFile autocmd with pattern * exists, the load fires every event, so plugins that set"
      .. " themselves up on the first read (snacks bigfile) still do. config.quiet_tool_loads = false loads every file with"
      .. " every event. A redefined tool that calls vim.fn.bufload directly fires every event.",
    source = [==[
return function(buf)
  local loaded = require("straps.quiet_load").load(buf)
  require("straps.run_records").observe(buf)
  return loaded
end
]==],
  })

  -- ---------------------------------------------------------- fn.arm_conflict

  define({
    name = "fn.arm_conflict",
    kind = "fn",
    doc = "Called as (buf). Creates the buffer-local straps_reconcile_<buf> augroup that clears"
      .. " b:straps_conflict on the buffer's next BufReadPost or BufWritePost, then deletes itself."
      .. " fn.reconcile_buf calls it when it records a conflict; the first-display BufReadPost of a"
      .. " quietly loaded buffer calls it again after restoring the flag.",
    source = [==[
return function(buf)
  local grp = vim.api.nvim_create_augroup("straps_reconcile_" .. buf, { clear = true })
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufWritePost" }, {
    group = grp,
    buffer = buf,
    callback = function()
      vim.b[buf].straps_conflict = nil
      pcall(vim.api.nvim_del_augroup_by_name, "straps_reconcile_" .. buf)
    end,
  })
end
]==],
  })

  -- --------------------------------------------------------- fn.reconcile_buf

  -- Detection primitive for out-of-band DISK changes under a loaded file
  -- buffer (another Neovim instance, a shell tool, a formatter). The buffered
  -- write tools call it before editing so a stale buffer is surfaced to the
  -- agent as an error instead of a W12 prompt or a silent overwrite. The fn
  -- only detects and refreshes; policy (error vs note) lives at each call
  -- site. A registry fn rather than a local because tool sources are separate
  -- compiled chunks (no shared upvalues) and late-binding is the house style.
  define({
    name = "fn.reconcile_buf",
    kind = "fn",
    doc = "Detect an out-of-band disk change under a loaded file buffer."
      .. " Called as (buf, opts?) -> status, err: 'clean' (disk unchanged or"
      .. " nothing to do), 'reloaded' (disk changed, buffer was unmodified,"
      .. " buffer re-read from disk so subsequent reads see reality), or"
      .. " nil + error message (conflict: modified buffer, deleted file, or"
      .. " opts.no_reload suppressing the reload — buffer kept as-is). It reloads a buffer marked"
      .. " b:straps_quiet_load (see fn.load_file_buf) with the same events ignored."
      .. " On a conflict it calls fn.arm_conflict.",
    source = [==[
return function(buf, opts)
  -- Unmodified + changed on disk: reload so later reads see reality, return
  -- "reloaded" (callers decide whether that is an error), unless
  -- opts.no_reload — then report a conflict instead (used by undo_edit,
  -- where a reload would mutate the undo tree it navigates).
  -- Modified + changed on disk, or file deleted: keep the buffer, nil + err.
  opts = opts or {}
  if not vim.api.nvim_buf_is_loaded(buf) then return "clean" end
  if vim.bo[buf].buftype ~= "" then return "clean" end

  local function conflict_err(deleted)
    if deleted then
      return nil, "deleted on disk; its buffer still holds the last-known content"
    end
    return nil, "changed on disk"
      .. (vim.bo[buf].modified and " while its buffer has unsaved changes;"
        .. " resolve in the buffer (or discard) before editing through it"
        or "; buffer not reloaded")
  end

  -- Sticky conflict: Vim CONSUMES the staleness once FileChangedShell has
  -- handled it — a second :checktime reports nothing — so a detected
  -- conflict is remembered on the buffer and only cleared when the buffer
  -- actually re-syncs with disk (re-read or written, via the autocmd
  -- fn.arm_conflict creates, or the safe reload here once the buffer is no longer modified).
  if vim.b[buf].straps_conflict then
    local name = vim.api.nvim_buf_get_name(buf)
    local gone = name == "" or vim.fn.filereadable(name) == 0
    if gone or vim.bo[buf].modified or opts.no_reload then
      return conflict_err(gone)
    end
    -- No longer modified and reloads are allowed: re-sync from disk. The
    -- reload lands as a NEW undo state when 'undoreload' permits (default:
    -- files under 10000 lines), so u usually still works.
    local okr = pcall(function()
      vim.api.nvim_buf_call(buf, function() vim.cmd("silent noautocmd edit!") end)
      if vim.b[buf].straps_session then require("straps.state").note_loaded(buf) end
    end)
    if not okr then return conflict_err(false) end
    vim.b[buf].straps_conflict = nil
    vim.b[buf].straps_tool_nofixeol = nil
    pcall(vim.api.nvim_del_augroup_by_name, "straps_reconcile_" .. buf)
    return "reloaded"
  end

  local conflict, reloaded, deleted, benign = false, false, false, false
  local au = vim.api.nvim_create_autocmd("FileChangedShell", {
    buffer = buf,
    callback = function()
      -- "deleted": fcs_choice=reload does not work for a deleted file; a
      -- later write would recreate it from buffer content the caller never
      -- chose to assert — treat as conflict.
      if vim.v.fcs_reason == "deleted" then
        vim.v.fcs_choice = "" -- keep buffer, no prompt
        conflict, deleted = true, true
      elseif vim.bo[buf].modified or opts.no_reload then
        vim.v.fcs_choice = "" -- keep buffer, no prompt
        conflict = true
      else
        -- "time" (touch) / "mode" (chmod): content is identical (Vim
        -- compares before reporting "time"), so the reload below only
        -- re-syncs Vim's recorded stat — report it as "clean", no error.
        benign = vim.v.fcs_reason == "time" or vim.v.fcs_reason == "mode"
        vim.v.fcs_choice = "reload"
        reloaded = true
      end
    end,
  })
  -- 'autoread' (on by default) makes checktime reload an unmodified buffer
  -- WITHOUT firing FileChangedShell — the callback above would never run and
  -- a real reload would be invisible. Suppress it buffer-locally so the
  -- autocmd is always the decision point ('autoread' is global-local;
  -- "setlocal autoread<" restores the global-following state).
  vim.api.nvim_buf_call(buf, function()
    vim.cmd("setlocal noautoread")
    -- checktime with a buffer argument: bare :checktime scans ALL buffers
    -- and would fire FileChangedShell for buffers we do not own.
    if vim.b[buf].straps_quiet_load then
      local quiet = require("straps.quiet_load")
      pcall(quiet.with_ignored, quiet.IGNORED_EVENTS, function() vim.cmd("checktime " .. buf) end)
    else
      pcall(vim.cmd, "checktime " .. buf)
    end
    vim.cmd("setlocal autoread<")
  end)
  pcall(vim.api.nvim_del_autocmd, au)
  if conflict then
    -- Remember the (now consumed) conflict; clear it when the buffer truly
    -- re-syncs with disk: re-read (user :e/:e!) or written (user :w!).
    vim.b[buf].straps_conflict = true
    require("straps.registry").call("fn.arm_conflict", buf)
    return conflict_err(deleted)
  end
  if benign then return "clean" end
  if reloaded then vim.b[buf].straps_tool_nofixeol = nil end
  return reloaded and "reloaded" or "clean"
end
]==],
  })

  -- ---------------------------------------------------------- fn.check_writer

  -- Detection primitive for SAME-instance concurrent sessions, which share
  -- buffers so disk never diverges and fn.reconcile_buf cannot see them.
  -- Each session records the changedtick it last observed per file buffer
  -- (vim.b[session].straps_seen_ticks, keyed by file bufnr as a string —
  -- vim.b tables are msgpack round-tripped); each buffered write stamps the
  -- file buffer with the writing session (vim.b[file].straps_last_writer).
  -- A tick change NOT matching a straps write stamp is treated as user
  -- editing — edit tools deliberately stack on unsaved user changes.
  define({
    name = "fn.check_writer",
    kind = "fn",
    doc = "Detect a concurrent straps session's write to a file buffer."
      .. " Called as (ctx_bufnr, buf) -> ok, err: true when this session has"
      .. " no recorded view of the buffer, the buffer is unchanged since"
      .. " observed, or the latest change is not another session's stamped"
      .. " write; nil + error message when another session's write is the"
      .. " latest change (the message names that session and its task).",
    source = [==[
return function(ctx_bufnr, buf)
  -- Fail open on a missing/invalid session buffer (tests drive tools with
  -- ctx = { bufnr = 0 }; the real loop always passes the session bufnr).
  if type(ctx_bufnr) ~= "number" or ctx_bufnr <= 0
    or not vim.api.nvim_buf_is_valid(ctx_bufnr) then
    return true
  end
  if not vim.api.nvim_buf_is_loaded(buf) then return true end
  require("straps.run_records").observe(buf, ctx_bufnr)
  local seen = vim.b[ctx_bufnr].straps_seen_ticks
  local seen_tick = type(seen) == "table" and seen[tostring(buf)] or nil
  if seen_tick == nil then return true end -- never observed: no check
  local tick = vim.b[buf].changedtick
  if tick == seen_tick then return true end
  local stamp = vim.b[buf].straps_last_writer
  if type(stamp) ~= "table" or stamp.tick ~= tick then
    return true -- latest change is not a stamped straps write: user editing
  end
  if stamp.session == ctx_bufnr then return true end
  local who = "session " .. tostring(stamp.session)
  if type(stamp.task) == "string" and stamp.task ~= "" then
    who = who .. ', task: "' .. stamp.task .. '"'
  end
  return nil, "modified by another agent (" .. who .. ") since this session"
    .. " last read it — re-read the file and reapply your change if it still applies"
end
]==],
  })

  -- ------------------------------------------------------------- fn.mark_seen

  -- Bookkeeping counterpart to fn.check_writer, shared by every tool that
  -- reads or writes through a file buffer (tool sources are separate chunks,
  -- so shared code lives in the registry). Records the buffer's current
  -- changedtick in the session's seen-tick map; with wrote=true also stamps
  -- the file buffer with this session as the last writer.
  define({
    name = "fn.mark_seen",
    kind = "fn",
    doc = "Record that a session observed (or wrote) a file buffer's current"
      .. " state. Called as (ctx_bufnr, buf, wrote). Updates the session's"
      .. " straps_seen_ticks map; when wrote is true, also sets the file"
      .. " buffer's straps_last_writer stamp {session, tick, task}. Tolerates"
      .. " an invalid/absent session buffer (no-op).",
    source = [==[
return function(ctx_bufnr, buf, wrote)
  if not vim.api.nvim_buf_is_loaded(buf) then return end
  -- Fail open on a missing/invalid session buffer (tests drive tools with
  -- ctx = { bufnr = 0 }): nothing recorded, nothing stamped — an unstamped
  -- change reads as user editing to other sessions.
  if type(ctx_bufnr) ~= "number" or ctx_bufnr <= 0
    or not vim.api.nvim_buf_is_valid(ctx_bufnr) then
    return
  end
  local tick = vim.b[buf].changedtick
  if wrote then
    require("straps.workflow_observe").written(ctx_bufnr, buf)
    local task = vim.b[ctx_bufnr].straps_task
    vim.b[buf].straps_last_writer = {
      session = ctx_bufnr,
      tick = tick,
      task = type(task) == "string" and task or nil,
    }
  end
  -- vim.b tables are msgpack round-tripped: string keys, reassign to mutate.
  local seen = vim.b[ctx_bufnr].straps_seen_ticks
  if type(seen) ~= "table" then seen = {} end
  seen[tostring(buf)] = tick
  vim.b[ctx_bufnr].straps_seen_ticks = seen
end
]==],
  })

  -- --------------------------------------------------------- fn.save_file_buf

  define({
    name = "fn.save_file_buf",
    kind = "fn",
    doc = "Change a loaded file buffer and write it to disk; write_file, edit_file and patch_file use it."
      .. " Called as (buf, tool, path, apply) -> note?. apply() runs inside the buffer and makes the change, which"
      .. " becomes one undo block. When the buffer's 'fileencoding' is neither empty nor utf-8, each line that the"
      .. " call changed must convert to that encoding and back without a difference; when the buffer had unsaved"
      .. " changes, every line is checked. When apply raises, a character does not convert, or the write fails, the"
      .. " fn returns the buffer to its text before the call (unsaved user text included), restores 'modified',"
      .. " 'endofline' and 'fixendofline', and raises one line that starts with '<tool>: '. When the write reached"
      .. " the disk and an autocommand failed after it, the change stays and the fn returns a note for the result.",
    source = [==[
return function(buf, tool, path, apply)
  local save = require("straps.buffer_save")
  local before = save.snapshot(buf, true)
  local function refuse(message)
    save.restore(buf, before)
    error(tool .. ": " .. message, 0)
  end
  local applied, apply_err = pcall(vim.api.nvim_buf_call, buf, apply)
  if not applied then
    refuse("could not change the buffer of " .. path .. ": " .. save.error_line(apply_err) .. "; nothing changed")
  end
  local char, encoding = save.unconvertible_change(buf, before)
  if char then refuse(save.unconvertible_message(path, char, encoding)) end
  local written, err = save.write(buf)
  if not written then
    if err:find("^E13:") then
      refuse(path .. " was created on disk by another agent or external process since this buffer was opened"
        .. " — re-read the file and reapply your change if it still applies")
    end
    refuse("could not save " .. path .. ": " .. err .. "; nothing changed")
  end
  return err and save.autocommand_note(err) or nil
end
]==],
  })
end

function M.register_hooks()
  local registry = require("straps.registry")
  local define = registry.define_default

  if not registry.guards_frozen() then define({
    name = "hook.guard.attachments",
    kind = "hook",
    doc = "Refuse file tools that target private image snapshots.",
    source = [==[
return function(op, name, input)
  if op == "before" and require("straps.protected_paths").attachment_target(name, input) then
    return false, "private attachment store"
  end
end
]==],
  }) end

  -- --------------------------------------------------------- hook.after_write

  define({
    name = "hook.after_write",
    kind = "hook",
    doc = "Called as (path, ctx) after write_file, edit_file or patch_file completes, after format"
      .. " changes a file, and for each buffer in the LSP WorkspaceEdit that fix_diagnostic, code_action,"
      .. " rename_symbol or move_file(s)/delete_file(s) apply (not bulk_replace, undo_edit, or edits a"
      .. " server makes through workspace/executeCommand). If it"
      .. " returns a string, that string is appended to the tool result the"
      .. " agent sees. The default requests ERROR/WARN diagnostics from attached"
      .. " language servers that support pull diagnostics. Push diagnostics do"
      .. " not delay the write result."
      .. " Inside a batch the loop sets ctx.defer_diagnostics(path): the default"
      .. " then records the file and returns nil, and the loop runs"
      .. " fn.write_diagnostics once for every file the batch segment wrote,"
      .. " appending each file's report to the last successful write of it."
      .. " Turn it off with config.after_write_diagnostics = false, or redefine"
      .. " this hook (it is the canonical 'always do X after Y' seam — e.g. run"
      .. " an external linter instead and return its output). Additional"
      .. " subscribers can be added as hook.after_write.<suffix> entries"
      .. " without replacing this default — this entry plus every"
      .. " hook.after_write.<suffix> entry runs and their string results are"
      .. " all appended, in registration order; they receive the same ctx.",
    source = [==[
return function(path, ctx)
  local ok, out = pcall(function()
    local cfg = {}
    local sok, straps = pcall(require, "straps")
    if sok and type(straps) == "table" and rawget(straps, "config") then
      cfg = straps.config
    end
    if cfg.after_write_diagnostics == false then return nil end
    local buf = require("straps.state").find_buf(path)
    if not buf or not vim.api.nvim_buf_is_loaded(buf) then return nil end
    local get_clients = vim.lsp.get_clients or vim.lsp.get_active_clients
    if #(get_clients({ bufnr = buf }) or {}) == 0 then return nil end
    if ctx and type(ctx.defer_diagnostics) == "function" and ctx.defer_diagnostics(path) then
      return nil
    end
    local texts = require("straps.registry").call("fn.write_diagnostics",
      { { bufnr = buf, path = path, tick = vim.api.nvim_buf_get_changedtick(buf), uri = vim.uri_from_bufnr(buf) } }, ctx)
    return texts and texts[buf] or nil
  end)
  if not ok then return nil end
  return out
end
]==],
  })

  -- ------------------------------------------------------ fn.write_diagnostics

  define({
    name = "fn.write_diagnostics",
    kind = "fn",
    doc = "Called as (records, ctx) -> { [bufnr] = text }. Records hold bufnr, path, tick and uri at save time."
      .. " Requests pull diagnostics in one ctx.await with a shared after_write_diagnostics_ms deadline (default 800)."
      .. " A stop or deadline cancels unfinished requests. Returns ERROR/WARN from full replies for unchanged buffers."
      .. " Skips push-only clients and calls without ctx.await.",
    source = [==[
local method = "textDocument/diagnostic"

local function identifiers(client, bufnr)
  local opts = {}
  if client._registration_provider and client._get_registrations then
    local provider = client:_registration_provider(method)
    for _, reg in ipairs(client:_get_registrations(provider, bufnr) or {}) do
      opts[#opts + 1] = reg.registerOptions or true
    end
  elseif client._get_registration_options then
    opts[1] = client:_get_registration_options(method, bufnr)
  end
  if #opts == 0 then opts[1] = (client.server_capabilities or {}).diagnosticProvider or true end
  local seen, ids = {}, {}
  for _, cap in ipairs(opts) do
    local id = type(cap) == "table" and type(cap.identifier) == "string" and cap.identifier or false
    if not seen[id] then
      ids[#ids + 1] = id
      seen[id] = true
    end
  end
  return ids
end

local function saved(r)
  return vim.api.nvim_buf_is_loaded(r.bufnr) and not vim.bo[r.bufnr].modified
    and vim.api.nvim_buf_get_changedtick(r.bufnr) == r.tick and vim.uri_from_bufnr(r.bufnr) == r.uri
end

local function collect(requests, timeout, ctx)
  ctx.await(function(resolve)
    local remaining, closed, timer = #requests, false, nil
    local function cancel(req, id)
      if id then pcall(req.client.cancel_request, req.client, id) end
    end
    local function close()
      if closed then return end
      closed = true
      if timer and not timer:is_closing() then timer:stop(); timer:close() end
      for _, req in ipairs(requests) do
        if not req.done then cancel(req, req.id) end
      end
      resolve()
    end
    if ctx.on_cancel then ctx.on_cancel(close) end
    if closed then return end
    timer = vim.defer_fn(close, timeout)
    for _, req in ipairs(requests) do
      if closed then break end
      local function finish(err, report)
        if closed or req.done then return end
        req.done = true
        if not err and type(report) == "table" and report.kind == "full" and type(report.items) == "table" then
          req.items = report.items
        end
        remaining = remaining - 1
        if remaining == 0 then close() end
      end
      local r = req.record
      if saved(r) then
        local params = { textDocument = { uri = r.uri }, identifier = req.identifier or nil }
        local ok, sent, id = pcall(req.client.request, req.client, method, params, finish, r.bufnr)
        if ok and sent then
          if closed and not req.done then cancel(req, id) else req.id = id end
        else
          finish(true)
        end
      else
        finish(true)
      end
    end
  end)
end

local function warnings(req)
  local out, buf = {}, req.record.bufnr
  for _, item in ipairs(req.items or {}) do
    local pos = type(item) == "table" and type(item.range) == "table" and item.range.start
    if type(pos) == "table" and type(item.message) == "string" and type(pos.line) == "number"
      and pos.line >= 0 and pos.line < vim.api.nvim_buf_line_count(buf) and pos.line % 1 == 0
      and type(pos.character) == "number" and pos.character >= 0 and pos.character % 1 == 0 then
      local severity = item.severity or 1
      if severity == 1 or severity == 2 then
        local line = vim.api.nvim_buf_get_lines(buf, pos.line, pos.line + 1, false)[1]
        local col = vim.str_byteindex(line, req.client.offset_encoding or "utf-16", pos.character, false)
        out[#out + 1] = { line = pos.line + 1, col = col + 1, severity = severity,
          source = type(item.source) == "string" and item.source or "", message = item.message }
      end
    end
  end
  return out
end

return function(records, ctx)
  if not ctx or type(ctx.await) ~= "function" then return {} end
  local timeout = tonumber(require("straps").config.after_write_diagnostics_ms) or 800
  if timeout <= 0 or timeout ~= timeout or timeout == math.huge then return {} end
  local requests, seen = {}, {}
  for _, r in ipairs(records or {}) do
    if not seen[r.bufnr] and saved(r) then
      seen[r.bufnr] = true
      for _, client in ipairs(vim.lsp.get_clients({ bufnr = r.bufnr })) do
        if client.supports_method and client:supports_method(method, r.bufnr) then
          for _, id in ipairs(identifiers(client, r.bufnr)) do
            requests[#requests + 1] = { client = client, record = r, identifier = id }
          end
        end
      end
    end
  end
  if #requests == 0 then return {} end
  collect(requests, math.floor(timeout), ctx)

  local out, by_buf = {}, {}
  for _, req in ipairs(requests) do
    local r = req.record
    if req.items and saved(r) then
      local entry = by_buf[r.bufnr] or { record = r, diagnostics = {} }
      by_buf[r.bufnr] = entry
      vim.list_extend(entry.diagnostics, warnings(req))
    end
  end
  for buf, entry in pairs(by_buf) do
    local diags = entry.diagnostics
    if #diags > 0 then
      table.sort(diags, function(a, b)
        if a.line ~= b.line then return a.line < b.line end
        return a.col < b.col
      end)
      local path = vim.fn.fnamemodify(entry.record.path or vim.api.nvim_buf_get_name(buf), ":.")
      local lines = { ("diagnostics after write (%d):"):format(#diags) }
      for _, d in ipairs(diags) do
        local source = d.source ~= "" and (" [" .. d.source .. "]") or ""
        lines[#lines + 1] = string.format("%s:%d:%d: %s %s%s", path, d.line, d.col,
          d.severity == 1 and "ERROR" or "WARN", d.message, source)
      end
      out[buf] = table.concat(lines, "\n")
    end
  end
  return out
end
]==],
  })
end

return M
