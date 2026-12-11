local M = {}
local api = vim.api
local state = require("straps.state")

function M.user_lines(text, original)
  local lines = vim.split(text, "\n", { plain = true })
  local marker = original and "%%[straps:user_original]%%" or "%%[straps:user_submitted]%%"
  local out = { marker .. " " .. #lines .. " " .. vim.fn.sha256(text) }
  for _, line in ipairs(lines) do out[#out + 1] = state.escape_line(line) end
  return out
end

local function first_submission(blocks, replacing)
  for i, block in ipairs(blocks) do
    if i == replacing then break end
    if block.kind ~= "system" and (block.kind ~= "user" or block.attrs or block.content:find("%S")) then return false end
  end
  return true
end

function M.get(bufnr)
  local result = { distinct = false }
  for _, b in ipairs(state.list_blocks(bufnr)) do
    local tag = b.attrs and b.attrs.submitted_human
    if b.kind == "user" and (tag == "original" or tag == "latest") then
      local n = b.attrs.lines
      if not n or n < 1 or n > b.last_lnum - b.marker_lnum then return { distinct = false } end
      local lines = api.nvim_buf_get_lines(bufnr, b.marker_lnum, b.marker_lnum + n, false)
      for i, line in ipairs(lines) do lines[i] = state.unescape_line(line) end
      local text = table.concat(lines, "\n")
      if b.attrs.digest ~= vim.fn.sha256(text) then return { distinct = false } end
      if tag == "original" then
        if result.latest then return { distinct = false } end
        result.original = text
      end
      result.distinct = result.latest ~= nil
      result.latest = text
    end
  end
  return result
end

local function write(bufnr, text, replace, suffix)
  local blocks = state.block_texts(bufnr)
  local last = state.list_blocks(bufnr)[#blocks]
  local start = replace and last.marker_lnum - 1 or state.transcript_end(bufnr)
  local lines = M.user_lines(text, first_submission(blocks, replace and #blocks))
  if suffix then
    for _, line in ipairs(vim.split(suffix, "\n", { plain = true })) do lines[#lines + 1] = state.escape_line(line) end
  end
  if not replace then table.insert(lines, 1, "") end
  api.nvim_buf_set_lines(bufnr, start, replace and last.last_lnum or start, false, lines)
  state.persist(bufnr)
end

function M.append(bufnr, text)
  local blocks = state.list_blocks(bufnr)
  local last = blocks[#blocks]
  write(bufnr, text, last and last.kind == "user" and not last.attrs and state.last_user_text(bufnr) == "")
end

function M.mark(bufnr, submitted)
  local blocks = state.list_blocks(bufnr)
  local last = blocks[#blocks]
  if not last or last.kind ~= "user" then return end
  if last.attrs and last.attrs.seed then
    local n = last.attrs.lines
    local lines = api.nvim_buf_get_lines(bufnr, last.marker_lnum, last.last_lnum, false)
    if not n or n < 1 or n > #lines then return end
    for i, line in ipairs(lines) do lines[i] = state.unescape_line(line) end
    if vim.fn.sha256(n .. ":" .. table.concat(lines, "\n")) ~= last.attrs.digest then return end
    local instruction = table.concat(lines, "\n", 1, n)
    if submitted and submitted ~= instruction then return end
    local original = first_submission(blocks, #blocks)
    local marker = M.user_lines(instruction, original)[1]
    api.nvim_buf_set_lines(bufnr, last.marker_lnum - 1, last.marker_lnum, false, { marker })
    state.persist(bufnr)
    return
  end
  if last.attrs then return end
  local text = state.last_user_text(bufnr)
  if not text or not text:find("%S") or (not submitted and state.notice_of(text)) then return end
  local suffix
  if submitted and submitted ~= text and vim.trim(submitted) ~= vim.trim(text) then
    if not vim.startswith(text, submitted .. "\n") then return end
    suffix = text:sub(#submitted + 2)
  end
  write(bufnr, submitted or text, true, suffix)
end

function M.start(bufnr, submitted)
  M.mark(bufnr, submitted)
  return require("straps.loop").start(bufnr)
end

return M
