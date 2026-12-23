local M = {}
local api = vim.api

function M.error_line(err)
  local text = tostring(err)
  local line = text:match("Vim%b():([^\n]+)") or text:match("Vim:([^\n]+)") or text:match("[^\n]+") or ""
  return vim.trim(line)
end

local function encoding_of(buf)
  local encoding = vim.bo[buf].fileencoding
  if encoding ~= "" and encoding ~= "utf-8" then return encoding end
end

local function converts(text, encoding)
  local encoded = vim.iconv(text, "utf-8", encoding)
  return encoded == nil or encoded == text or vim.iconv(encoded, encoding, "utf-8") == text
end

function M.unconvertible_text(buf, text)
  local encoding = encoding_of(buf)
  if not encoding or converts(text, encoding) then return nil end
  local starts = vim.str_utf_pos(text)
  for i, first in ipairs(starts) do
    local char = text:sub(first, (starts[i + 1] or #text + 1) - 1)
    if not converts(char, encoding) then return char, encoding end
  end
end

function M.unconvertible_change(buf, before)
  if not encoding_of(buf) then return nil end
  local unchanged = {}
  if not before.modified then
    for _, line in ipairs(before.lines) do unchanged[line] = true end
  end
  for _, line in ipairs(api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if not unchanged[line] then
      local char, encoding = M.unconvertible_text(buf, line)
      if char then return char, encoding end
    end
  end
end

function M.unconvertible_message(path, char, encoding)
  return ("%s is encoded in %s, which cannot represent \"%s\"; nothing changed"):format(path, encoding, vim.fn.strtrans(char))
end

local function current_state(buf)
  return api.nvim_buf_call(buf, function() return vim.fn.undotree().seq_cur end)
end

local function redo_target(buf)
  local function find(entries)
    for _, entry in ipairs(entries or {}) do
      if entry.curhead then return entry.seq end
      local seq = find(entry.alt)
      if seq then return seq end
    end
  end
  return find(vim.fn.undotree(buf).entries)
end

local function undo_disabled(buf)
  local levels = vim.bo[buf].undolevels
  if levels == -123456 then levels = vim.go.undolevels end
  return levels < 1
end

function M.snapshot(buf, keep_lines)
  api.nvim_buf_call(buf, function() vim.cmd("let &l:undolevels = &l:undolevels") end)
  return {
    state = current_state(buf),
    redo = redo_target(buf),
    lines = (keep_lines or encoding_of(buf) or undo_disabled(buf)) and api.nvim_buf_get_lines(buf, 0, -1, false) or nil,
    modified = vim.bo[buf].modified,
    endofline = vim.bo[buf].endofline,
    fixendofline = vim.bo[buf].fixendofline,
    no_fixeol = vim.b[buf].straps_tool_nofixeol,
    tick = api.nvim_buf_get_changedtick(buf),
  }
end

function M.changed(buf, before)
  return api.nvim_buf_is_loaded(buf) and api.nvim_buf_get_changedtick(buf) ~= before.tick
end

local function undo_change(before)
  if before.redo then
    pcall(vim.cmd, "silent undo " .. before.redo)
  else
    local last
    local seq = vim.fn.undotree().seq_cur
    while seq > before.state and seq ~= last do
      pcall(vim.cmd, "silent undo! " .. before.state)
      last, seq = seq, vim.fn.undotree().seq_cur
    end
  end
  pcall(vim.cmd, "silent undo " .. before.state)
end

function M.restore(buf, before)
  if not api.nvim_buf_is_loaded(buf) then return false end
  api.nvim_buf_call(buf, function()
    local view = vim.fn.winsaveview()
    if M.changed(buf, before) then undo_change(before) end
    if before.lines and not vim.deep_equal(before.lines, api.nvim_buf_get_lines(buf, 0, -1, false)) then
      pcall(api.nvim_buf_set_lines, buf, 0, -1, false, before.lines)
    end
    vim.fn.winrestview(view)
  end)
  vim.bo[buf].endofline = before.endofline
  vim.bo[buf].fixendofline = before.fixendofline
  vim.b[buf].straps_tool_nofixeol = before.no_fixeol
  vim.bo[buf].modified = before.modified
  return before.lines ~= nil or current_state(buf) == before.state
end

function M.write(buf)
  if not vim.bo[buf].modified then vim.bo[buf].modified = true end
  local ok, err = pcall(api.nvim_buf_call, buf, function() vim.cmd("silent write") end)
  if ok then return true end
  if api.nvim_buf_is_loaded(buf) and not vim.bo[buf].modified then return true, M.error_line(err) end
  return false, M.error_line(err)
end

function M.autocommand_note(err)
  return "[the file was saved, but an autocommand failed after the write: " .. err .. "]"
end

return M
