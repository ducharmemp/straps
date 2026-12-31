local M = {}
local api = vim.api
local state = require("straps.state")

function M.user_lines(text, original, has_data)
  local lines = vim.split(text, "\n", { plain = true })
  local marker = original and "%%[straps:user_original]%%" or "%%[straps:user_submitted]%%"
  local metadata = has_data and (#lines .. " " .. vim.fn.sha256(text)) or "editable"
  local out = { marker .. " " .. metadata }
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

local function submission(bufnr, block, followed)
  local start, stop = block.marker_lnum, block.last_lnum
  local attrs = block.attrs
  if not attrs.editable then
    if not attrs.lines or attrs.lines < 1 or attrs.lines > stop - start then return nil end
    stop = start + attrs.lines
  end
  local lines = api.nvim_buf_get_lines(bufnr, start, stop, false)
  if attrs.editable and followed and lines[#lines] == "" then table.remove(lines) end
  for i, line in ipairs(lines) do lines[i] = state.unescape_line(line) end
  local text = table.concat(lines, "\n")
  if not attrs.editable and vim.fn.sha256(text) ~= attrs.digest then return nil end
  if text:find("%S") then return text end
end

function M.get(bufnr)
  local blocks = state.list_blocks(bufnr)
  local first, last
  for i, block in ipairs(blocks) do
    local tag = block.kind == "user" and block.attrs and block.attrs.submitted_human
    if tag == "original" then
      if last then return { distinct = false }, "unexpected original submission at line " .. block.marker_lnum end
      first = i
    end
    if tag then last = i end
  end
  local result = { distinct = first ~= nil and first ~= last }
  if first then
    result.original = submission(bufnr, blocks[first], first < #blocks)
    if not result.original then return result, "invalid original submission at line " .. blocks[first].marker_lnum end
  end
  if last then
    result.latest = first == last and result.original or submission(bufnr, blocks[last], last < #blocks)
    if not result.latest then return result, "invalid latest submission at line " .. blocks[last].marker_lnum end
  end
  return result
end

local function write(bufnr, text, replace, suffix)
  text = state.utf8_scrub(text)
  local blocks = state.block_texts(bufnr)
  local last = state.list_blocks(bufnr)[#blocks]
  local start = replace and last.marker_lnum - 1 or state.transcript_end(bufnr)
  local lines = M.user_lines(text, first_submission(blocks, replace and #blocks), suffix ~= nil)
  if suffix then
    for _, line in ipairs(vim.split(state.utf8_scrub(suffix), "\n", { plain = true })) do lines[#lines + 1] = state.escape_line(line) end
  end
  if not replace then table.insert(lines, 1, "") end
  api.nvim_buf_set_lines(bufnr, start, replace and last.last_lnum or start, false, lines)
  state.persist(bufnr)
end

function M.insert_before_trailing(bufnr, text)
  local blocks = state.list_blocks(bufnr)
  local last = blocks[#blocks]
  if last and last.attrs and last.attrs.submitted_human == "original" then
    local marker = api.nvim_buf_get_lines(bufnr, last.marker_lnum - 1, last.marker_lnum, false)[1]
    marker = marker:gsub("user_original", "user_submitted", 1)
    api.nvim_buf_set_lines(bufnr, last.marker_lnum - 1, last.marker_lnum, false, { marker })
  end
  local lines = M.user_lines(state.utf8_scrub(text), first_submission(state.block_texts(bufnr), #blocks), false)
  state.insert_before_trailing_user(bufnr, text, lines)
end

function M.append(bufnr, text)
  state.ensure_loaded(bufnr)
  local blocks = state.list_blocks(bufnr)
  local last = blocks[#blocks]
  write(bufnr, text, last and last.kind == "user" and not last.attrs and state.last_user_text(bufnr) == "")
end

function M.mark(bufnr, submitted)
  state.ensure_loaded(bufnr)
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
    local marker = M.user_lines(instruction, original, n < #lines)[1]
    api.nvim_buf_set_lines(bufnr, last.marker_lnum - 1, last.marker_lnum, false, { marker })
    state.persist(bufnr)
    return instruction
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
  return submitted or text
end

function M.start(bufnr, submitted)
  return require("straps.loop").start(bufnr, { submitted = M.mark(bufnr, submitted) })
end

return M
