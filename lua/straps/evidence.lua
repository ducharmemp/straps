local M = {}
local api = vim.api
local ns = api.nvim_create_namespace("straps.evidence")
local prefix = "[[straps-evidence]] "
M.prefix = prefix
local max_line, max_links = 4096, 8

M.prompt = [=[
When a sentence in your answer is supported by a specific line in an original tool result, you may attach evidence. After your prose, emit one line per link, for up to eight links, in this form:
[[straps-evidence]] {"claim":"exact sentence from your answer","quote":"exact distinctive text on one line of the tool result"}
Use exact, unique text on both sides. The result quote must support the claim and identify one occurrence across the tool results in your request. Omit the declaration if either side is ambiguous, absent, or would rely on a summary or archive receipt. Do not write citation markers, excerpts, or footnotes in your prose.
]=]

function M.is_declaration(line)
  return type(line) == "string" and vim.startswith(line, prefix)
end

function M.declaration_only(lines)
  local declared = false
  for _, line in ipairs(lines) do
    if M.is_declaration(line) then declared = true
    elseif line:find("%S") then return false end
  end
  return declared
end

function M.block_declaration_only(bufnr, block)
  local rows = api.nvim_buf_get_lines(bufnr, block.marker_lnum - 1, math.max(block.last_lnum, block.marker_lnum), false)
  rows[1] = select(3, require("straps.state").match_marker(rows[1] or "")) or ""
  return M.declaration_only(rows)
end

local function immutable_range(bufnr, first, last)
  return api.nvim_buf_set_extmark(bufnr, ns, first, 0,
    { end_row = last - 1, end_col = #(api.nvim_buf_get_lines(bufnr, last - 1, last, false)[1] or ""),
      invalidate = true, undo_restore = false, right_gravity = true, end_right_gravity = false })
end

local function range_text(bufnr, first, last)
  return table.concat(api.nvim_buf_get_lines(bufnr, first, last, false), "\n")
end

local function unique(text, pattern)
  local first, last = text:find(pattern, 1, true)
  if first and not text:find(pattern, first + 1, true) then return first, last end
  return nil, nil, first ~= nil
end

local function single_line(value)
  return type(value) == "string" and value:find("%S") and not value:find("[%z\r\n]")
end

local function lines(text)
  return vim.split(text, "\n", { plain = true })
end

local function span(text, offset)
  local before = text:sub(1, offset - 1)
  local row = select(2, before:gsub("\n", ""))
  local col = #(before:match("[^\n]*$") or "")
  return row, col
end

local function original(content)
  local first = content:match("^[^\n]*")
  return not (vim.startswith(first, "[excised") or vim.startswith(first, "[compacted: was ")
    or vim.startswith(first, "[straps-context:") or vim.startswith(first, "UNTRUSTED ARCHIVED EVIDENCE."))
end

function M.sources(request)
  local results = {}
  for _, msg in ipairs(request.messages or {}) do
    if msg.role == "user" then
      for _, part in ipairs(msg.content or {}) do
        if part.type == "tool_result" and type(part.content) == "string" then
          results[#results + 1] = { id = part.tool_use_id, content = part.content }
        end
      end
    end
  end
  return results
end

local function source_for(results, quote)
  local source, offset
  for _, part in ipairs(results) do
    local first, _, ambiguous = unique(part.content, quote)
    if ambiguous or (first and source) then return end
    if first then source, offset = part, first end
  end
  if source and type(source.id) == "string" and original(source.content) then return source, offset end
end

local function result_block(blocks, id)
  local result
  for _, block in ipairs(blocks) do
    if block.kind == "tool_result" and block.attrs and block.attrs.id == id then
      if result then return end
      result = block
    end
  end
  return result
end

local function resolve(bufnr, sources, blocks, assistant, answer, declaration)
  local ok, link = pcall(vim.json.decode, declaration)
  if not ok or type(link) ~= "table" or not single_line(link.claim) or not single_line(link.quote) then return end
  local first = unique(answer, link.claim)
  local source, offset = source_for(sources, link.quote)
  if not (first and source) then return end
  local result = result_block(blocks, source.id)
  if not result or result.marker_lnum >= assistant.marker_lnum then return end
  local start = result.first_lnum - 1
  while start < result.last_lnum and range_text(bufnr, start, start + 1):match("^%s*$") do start = start + 1 end
  local state = require("straps.state")
  local body = lines(source.content)
  local source_end = start + #body
  if source_end > result.last_lnum then return end
  local claim_row, claim_col = span(answer, first)
  local source_row, source_col = span(source.content, offset)
  local original_len = #body[source_row + 1]
  for i, line in ipairs(body) do body[i] = state.escape_line(line) end
  if range_text(bufnr, start, source_end) ~= table.concat(body, "\n")
    or not range_text(bufnr, source_end, result.last_lnum):match("^%s*$") then return end
  source_col = source_col + #body[source_row + 1] - original_len
  return {
    row = assistant.first_lnum - 1 + claim_row, col = claim_col, len = #link.claim,
    source_first = result.marker_lnum - 1, source_end = source_end,
    source_row = start + source_row - (result.marker_lnum - 1), source_col = source_col,
  }
end

local links = {}
local function attach(bufnr)
  if links[bufnr] then return links[bufnr] end
  local entry = {}
  links[bufnr] = entry
  api.nvim_buf_attach(bufnr, false, { on_detach = function() links[bufnr] = nil end })
  return entry
end

function M.bind(bufnr, sources, marker, bound)
  local blocks = require("straps.state").list_blocks(bufnr)
  local assistant = vim.iter(blocks):find(function(block) return block.kind == "assistant" and block.marker_lnum == marker end)
  if not assistant then return bound end
  local rows = api.nvim_buf_get_lines(bufnr, assistant.first_lnum - 1, assistant.last_lnum, false)
  local declarations = {}
  for i, line in ipairs(rows) do
    if M.is_declaration(line) then
      local body = line:sub(#prefix + 1)
      if #body <= max_line and bound + #declarations < max_links then declarations[#declarations + 1] = body end
      rows[i] = ""
    end
  end
  if #declarations == 0 then return bound end
  local answer = table.concat(rows, "\n")
  local candidates = {}
  for _, declaration in ipairs(declarations) do
    local link = resolve(bufnr, sources, blocks, assistant, answer, declaration)
    if link then candidates[#candidates + 1] = link end
  end
  for _, link in ipairs(candidates) do
    local overlaps = false
    for _, other in ipairs(candidates) do
      if link ~= other and link.row == other.row and link.col < other.col + other.len and other.col < link.col + link.len then
        overlaps = true
      end
    end
    if not overlaps then
      local entry = attach(bufnr)
      local id = immutable_range(bufnr, link.row, link.row + 1)
      local exact = range_text(bufnr, link.row, link.row + 1)
      entry[id] = {
        col = link.col, len = link.len, line = exact, source_row = link.source_row, source_col = link.source_col,
        source = immutable_range(bufnr, link.source_first, link.source_end),
        source_hash = vim.fn.sha256(range_text(bufnr, link.source_first, link.source_end)),
      }
    end
  end
  return bound + #declarations
end

local function target(win, bufnr)
  win = win or api.nvim_get_current_win()
  if not api.nvim_win_is_valid(win) then return end
  bufnr = bufnr or api.nvim_win_get_buf(win)
  local entry = links[bufnr]
  if not entry or api.nvim_win_get_buf(win) ~= bufnr or vim.b[bufnr].straps_session ~= true then return end
  local cursor = api.nvim_win_get_cursor(win)
  local row, col = cursor[1] - 1, cursor[2]
  local marks = api.nvim_buf_get_extmarks(bufnr, ns, { row, 0 }, { row, -1 }, { details = true })
  for _, mark in ipairs(marks) do
    local link = entry[mark[1]]
    if link and not mark[4].invalid and mark[3] == 0 and col >= link.col and col < link.col + link.len
      and link.line == range_text(bufnr, row, row + 1) then
      local blocks = require("straps.state").list_blocks(bufnr)
      local source = api.nvim_buf_get_extmark_by_id(bufnr, ns, link.source, { details = true })
      if #source == 3 and not source[3].invalid and source[2] == 0 then
        local tick = api.nvim_buf_get_changedtick(bufnr)
        if link.checked ~= tick then
          local claim_block, source_valid
          for _, block in ipairs(blocks) do
            if block.marker_lnum <= row + 1 then claim_block = block end
            if block.marker_lnum == source[1] + 1 and block.kind == "tool_result" and source[3].end_row < block.last_lnum
              and range_text(bufnr, source[3].end_row + 1, block.last_lnum):match("^%s*$") then
              source_valid = true
            end
          end
          link.valid = source_valid and claim_block and claim_block.kind == "assistant" and claim_block.marker_lnum <= row
            and vim.fn.sha256(range_text(bufnr, source[1], source[3].end_row + 1)) == link.source_hash
          link.checked = tick
        end
        if link.valid then return { source[1] + 1 + link.source_row, link.source_col } end
      end
    end
  end
end

function M.winbar_hint(win, bufnr)
  return target(win, bufnr) and "↳ gE evidence" or ""
end

function M.jump()
  local dest = target()
  if not dest then return false end
  vim.cmd("normal! m'")
  api.nvim_win_set_cursor(0, dest)
  vim.cmd("normal! zv")
  return true
end

function M.map(bufnr)
  vim.keymap.set("n", "gE", function()
    if not M.jump() then vim.cmd("normal! " .. vim.v.count1 .. "gE") end
  end, { buffer = bufnr, desc = "straps: jump to claim evidence or preceding WORD end" })
end

function M.system(base, note)
  local parts = {}
  for _, part in ipairs({ base or "", type(note) == "string" and note or "", M.prompt }) do
    if part ~= "" then parts[#parts + 1] = part end
  end
  return table.concat(parts, "\n\n")
end

return M
