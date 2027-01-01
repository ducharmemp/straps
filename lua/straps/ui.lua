-- straps/ui.lua — session windows, registry edit buffers, listing, eval,
-- session-buffer folding. Registry entries become editable Lua buffers
-- (straps://registry/<name>); :w re-executes them, which re-runs define.

local M = {}

local AUGROUP = "StrapsUI"
local REG_AUGROUP = "StrapsRegistryBuf" -- never cleared: holds per-buffer autocmds

local function notify_err(msg)
  vim.notify(msg:match("^straps: ") and msg or ("straps: " .. msg), vim.log.levels.ERROR)
end

-- Transcript rendering ("quiet blocks"): a display-only layer over the raw
-- marker buffer. All hues come from the active colorscheme via `hi default
-- link` so it themes with catppuccin now and any scheme later. Nothing here
-- ever mutates buffer text or `modified` — it is extmarks, conceal and folds.

-- default=true so a user's own `hi link StrapsTool X` wins; re-applied on
-- ColorScheme because many schemes clear highlights on load.
local HL_LINKS = {
  StrapsRoleUser = "Function",     -- the `you` role tag + leading rule segment
  StrapsRoleAgent = "Keyword",     -- the `Cinch` (agent) role tag + leading rule segment
  StrapsRoleSystem = "Comment",    -- the `system` tag (dim)
  StrapsRoleNotice = "Identifier", -- the `harness` / `agent N` tag on a notice in a user block
  StrapsTool = "Special",
  StrapsToolOk = "DiagnosticOk",
  StrapsToolError = "DiagnosticError",
  StrapsRule = "Comment",          -- the turn rules
  StrapsCardBorder = "Comment",    -- the expanded-tool box art
  StrapsWinbar = "WinBar",         -- session-window winbar (model/effort/status)
  StrapsWinbarNC = "WinBarNC",     -- the same winbar in a non-current window
  StrapsPermit = "DiagnosticWarn",
  StrapsProgress = "Comment",
  StrapsFileRef = "Underlined",    -- path:line[:col] under treesitter (apply_file_ref_match)
  -- Treesitter captures (queries/straps/highlights.scm). The targets must
  -- stay in lockstep with the `hi def link straps*Marker` block in
  -- syntax/straps.vim — the legacy engine keeps its own copy so a bare
  -- `:e file.straps` without the parser stays colored with no Lua involved.
  ["@straps.marker.system"] = "Title",
  ["@straps.marker.user"] = "Question",
  ["@straps.marker.assistant"] = "Function",
  ["@straps.marker.tool_use"] = "PreProc",
  ["@straps.marker.tool_result"] = "Comment",
  ["@straps.esc"] = "Special",
}

--- (Re)establish the straps highlight groups as default links. The first call
--- creates the ColorScheme autocmd that re-runs it, so scheme switches re-link
--- the groups on every path that reached it (setup(), the ftplugin); default
--- = true keeps a user's explicit `hi link` override in force.
function M.apply_highlights()
  for name, target in pairs(HL_LINKS) do
    vim.api.nvim_set_hl(0, name, { default = true, link = target })
  end
  if #vim.api.nvim_get_autocmds({ group = vim.api.nvim_create_augroup("StrapsHighlights", { clear = false }) }) == 0 then
    vim.api.nvim_create_autocmd("ColorScheme", {
      group = "StrapsHighlights",
      callback = function()
        M.apply_highlights()
      end,
    })
  end
end

local render_ns = vim.api.nvim_create_namespace("straps_render")
local decorations = require("straps.decorations")
M.add_decorator = decorations.add_decorator
local RULE_WIDTH = 52 -- fixed-ish width of the turn rules / card art
local effective_provider -- defined near picker helpers; session_status uses it earlier
-- The one winbar option value straps installs (the ui.winbar dispatcher). A
-- constant so both install sites and the opt-out clear in present_session
-- compare against the same string.
local WINBAR_EXPR = "%{%v:lua.require'straps.ui'.winbar()%}"
local winbars = {}
local winbar_lifecycle = false

local function restore_winbar(win)
  local saved = winbars[win]
  if vim.api.nvim_get_option_value("winbar", { win = win, scope = "local" }) == WINBAR_EXPR then
    vim.wo[win].winbar = saved and saved.value or ""
  end
end

local function apply_winbar()
  local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
  local cfg = require("straps").config
  local dock = cfg.session_dock and require("straps.dock").is_window(win, buf)
  local want = vim.b[buf].straps_session == true and (dock or cfg.session_winbar ~= false)
    or vim.api.nvim_buf_get_name(buf) == "straps://agents" and cfg.agents_winbar ~= false
  local value = vim.api.nvim_get_option_value("winbar", { win = win, scope = "local" })
  if not want then
    restore_winbar(win)
    return
  end
  local saved = winbars[win]
  if saved and saved.replaced then
    vim.api.nvim_set_option_value("winbar", saved.value, { win = win, scope = "local" })
    value = saved.value
    if value ~= "" then return end
  end
  if saved and value ~= saved.value and value ~= WINBAR_EXPR then
    if value ~= "" then return end
    saved.value = value
  end
  if not saved then
    saved = { value = value == WINBAR_EXPR and "" or value }
    winbars[win] = saved
  end
  vim.api.nvim_set_option_value("winbar", WINBAR_EXPR, { win = win, scope = "local" })
end

local function register_winbar_lifecycle()
  if winbar_lifecycle then return end
  winbar_lifecycle = true
  local group = vim.api.nvim_create_augroup("StrapsWinbar", { clear = true })
  vim.api.nvim_create_autocmd({ "BufLeave", "WinLeave" }, {
    group = group,
    callback = function()
      local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
      if require("straps").config.session_dock and require("straps.dock").is_window(win, buf) then return end
      local saved = winbars[win]
      local value = vim.api.nvim_get_option_value("winbar", { win = win, scope = "local" })
      local ordinary = vim.b[buf].straps_session ~= true and vim.api.nvim_buf_get_name(buf) ~= "straps://agents"
      if saved and value ~= WINBAR_EXPR and (ordinary or saved.replaced) and value ~= saved.value then
        saved.value = value
        saved.replaced = true
      end
      restore_winbar(win)
    end,
  })
  vim.api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, { group = group, callback = apply_winbar })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    callback = function(ev) winbars[tonumber(ev.match)] = nil end,
  })
end

-- byte length of the leading %%[straps:KIND]%% marker token on a line, or nil.
local function marker_len(line)
  local tok = line:match("^%%%%%[straps:[a-z_]+%]%%%%")
  return tok and #tok or nil
end

-- A horizontal rule run of n cells (>= 1); ch defaults to the light ─.
local function bar(n, ch)
  return string.rep(ch or "─", math.max(1, n))
end

local ROLE = {
  user = { label = "you", hl = "StrapsRoleUser", bar = "─" },
  assistant = { label = "Cinch", hl = "StrapsRoleAgent", bar = "━" },
  system = { label = "system", hl = "StrapsRoleSystem", bar = "─" },
}

-- Unlike block_headline, this reads the raw untruncated line: the classifier
-- is anchored at column 1 and a 60-cell cut can drop the `(buffer N): ` tail
-- that tells an agent message from a harness notice.
local function role_for(bufnr, blk)
  local base = ROLE[blk.kind]
  if blk.kind ~= "user" or (blk.attrs and blk.attrs.submitted_human) then
    return base
  end
  local mline = vim.api.nvim_buf_get_lines(bufnr, blk.marker_lnum - 1, blk.marker_lnum, false)[1] or ""
  local first = mline:match("^%%%%%[straps:[a-z_]+%]%%%% ?(.*)$") or ""
  if first:match("^%s*$") and blk.first_lnum <= blk.last_lnum then
    for _, l in ipairs(vim.api.nvim_buf_get_lines(bufnr, blk.first_lnum - 1, blk.last_lnum, false)) do
      if not l:match("^%s*$") then
        first = l
        break
      end
    end
  end
  local notice = require("straps.state").notice_of(first)
  if not notice then
    return base
  end
  return {
    label = notice.from == "agent" and ("agent " .. notice.bufnr) or "harness",
    hl = "StrapsRoleNotice",
    bar = "┄",
  }
end

-- Chunk list for a role marker line's rule, fixed ~RULE_WIDTH wide, drawn
-- inline or as an overlay, with an optional suffix such as the turn stats. The
-- leading segment and role word carry the role's StrapsRole* group and the
-- rule char differs per role (light ─ for you/system, heavy ━ for Cinch) so
-- user and agent turns read apart at a glance; the trailing run stays dim
-- StrapsRule.
local function role_chunks(role, suffix)
  local chunks = { { bar(4, role.bar) .. " ", role.hl }, { role.label, role.hl } }
  local trailing = RULE_WIDTH - 5 - #role.label - 1
  if suffix then
    chunks[#chunks + 1] = { suffix, "StrapsRule" }
    trailing = trailing - vim.fn.strdisplaywidth(suffix)
  end
  chunks[#chunks + 1] = { " " .. bar(trailing, role.bar), "StrapsRule" }
  return chunks
end

-- The block kinds that are conversation turns: the units the outline lists
-- and the `]]`/`[[` motions land on.
local TURN_KIND = { user = true, assistant = true }

local function block_headline(bufnr, blk, max)
  max = max or 60
  local mline = vim.api.nvim_buf_get_lines(bufnr, blk.marker_lnum - 1, blk.marker_lnum, false)[1] or ""
  local inline = blk.attrs and blk.attrs.submitted_human and "" or mline:match("^%%%%%[straps:[a-z_]+%]%%%% ?(.*)$") or ""
  local text = blk.kind == "assistant" and require("straps.evidence").is_declaration(inline) and "" or vim.trim(inline)
  if text == "" and blk.first_lnum <= blk.last_lnum then
    for _, l in ipairs(vim.api.nvim_buf_get_lines(bufnr, blk.first_lnum - 1, blk.last_lnum, false)) do
      local t = vim.trim(l)
      if t ~= "" and not t:match("^%%%%%[") and not (blk.kind == "assistant" and require("straps.evidence").is_declaration(l)) then
        text = t
        break
      end
    end
  end
  if vim.fn.strdisplaywidth(text) > max then
    text = vim.fn.strcharpart(text, 0, max - 1) .. "…"
  end
  return text
end

-- Extent of a conversation turn: the last line before the next turn marker
-- (or EOF). A turn owns the tool_use/tool_result blocks that follow it, so
-- the outline can count them. Returns last_lnum, tool_calls.
local function turn_extent(blocks, idx)
  local last, tools = blocks[idx].last_lnum, 0
  for i = idx + 1, #blocks do
    local b = blocks[i]
    if TURN_KIND[b.kind] then
      break
    end
    if b.kind == "tool_use" then
      tools = tools + 1
    end
    last = b.last_lnum
  end
  return last, tools
end

-- Decode a tool_use block's content (pretty-printed JSON of the tool input)
-- into a Lua table. pcall-safe: returns {} on empty content or decode failure.
local function decode_tool_input(bufnr, blk)
  if not blk or blk.first_lnum > blk.last_lnum then
    return {}
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, blk.first_lnum - 1, blk.last_lnum, false)
  local ok, decoded = pcall(vim.json.decode, table.concat(lines, "\n"))
  if ok and type(decoded) == "table" then
    return decoded
  end
  return {}
end

-- Ask fn.tool_display for a command-style one-liner for a tool call, then split
-- it on the FIRST space into a colored verb (StrapsTool) and dim args
-- (StrapsRule, leading space kept). pcall/try_call so a broken redefinition can
-- never break rendering — it falls back to the bare tool name. Single-token
-- displays are all-verb (empty args). Returns verb, args.
local TOOL_DISPLAY_SRC

local function tool_display_parts(name, input)
  local ok, disp = pcall(require("straps.registry").try_call, "fn.tool_display", name, input)
  local display = M.display_text((ok and type(disp) == "string" and disp) or name)
  local sp = display:find(" ", 1, true)
  if sp then
    return display:sub(1, sp - 1), display:sub(sp)
  end
  return display, ""
end


local function fold_label(value)
  if type(value) ~= "string" or not value:find("%S") then return end
  return M.display_text(value)
end

local function fold_target(name, input)
  for _, key in ipairs({ "path", "filename", "file", "url" }) do
    local target = fold_label(input[key])
    if target then return target end
  end
  if name == "bash" or name == "run_in_terminal" or name == "run_quickfix" then
    local command = type(input.command) == "string" and input.command or ""
    local first = fold_label(command:match("^[^\r\n]*"))
    return first and (first .. (command:find("[\r\n]") and " …" or ""))
  end
  if name == "glob" or name == "grep" then return fold_label(input.pattern) end
  return fold_label(input.name)
end

function M.display_text(value)
  if value == nil then return "" end
  local text = type(value) == "string" and value or tostring(value)
  return vim.fn.strtrans((text:gsub("%z", "^@")))
end

function M.truncate_middle(text, width)
  if vim.fn.strdisplaywidth(text) <= width then return text end
  if width < 2 then return "" end
  local chars = vim.fn.split(text, "\\zs")
  local room = width - 1
  local head_room = math.floor(room / 3)
  local head, used = {}, 0
  for _, char in ipairs(chars) do
    local cells = vim.fn.strdisplaywidth(char)
    if used + cells > head_room then break end
    head[#head + 1], used = char, used + cells
  end
  local tail, tail_used = {}, 0
  for i = #chars, 1, -1 do
    local cells = vim.fn.strdisplaywidth(chars[i])
    if used + tail_used + cells > room then break end
    table.insert(tail, 1, chars[i])
    tail_used = tail_used + cells
  end
  return table.concat(head) .. "…" .. table.concat(tail)
end

local function empty_assistant(bufnr, b)
  if b.kind ~= "assistant" then return false end
  local lines = vim.api.nvim_buf_get_lines(bufnr, b.marker_lnum - 1, math.max(b.marker_lnum, b.last_lnum), false)
  lines[1] = (lines[1] or ""):gsub("^%%%%%[straps:[a-z_]+%]%%%%", "")
  for _, line in ipairs(lines) do
    if line:find("%S") then return false end
  end
  return true
end

local function fold_result_attrs(bufnr, blocks, idx, id)
  if type(id) ~= "string" or id == "" then return end
  local nth = 1
  for i = idx - 1, 1, -1 do
    local b = blocks[i]
    if b.kind == "tool_use" then
      if b.attrs and b.attrs.id == id then nth = nth + 1 end
    elseif b.kind ~= "assistant" or empty_assistant(bufnr, b) then
      break
    end
  end
  local calls_over = false
  for i = idx + 1, #blocks do
    local b = blocks[i]
    if b.kind == "tool_result" then
      calls_over = true
      if b.attrs and b.attrs.id == id then
        nth = nth - 1
        if nth == 0 then return b.attrs end
      end
    elseif b.kind == "assistant" then
      calls_over = calls_over or empty_assistant(bufnr, b)
    elseif b.kind ~= "tool_use" or calls_over then
      return
    end
  end
end

local function live_call_blocks(bufnr, blocks)
  local calls = require("straps.loop").calls(bufnr)
  if not calls then return end
  local by_index, first, i = {}, nil, #blocks
  for n = #calls, 1, -1 do
    while blocks[i] and blocks[i].kind ~= "tool_use" do i = i - 1 end
    local attrs = blocks[i] and blocks[i].attrs or {}
    if not blocks[i] or attrs.name ~= calls[n].name or attrs.id ~= calls[n].id then return end
    by_index[i], first, i = calls[n], i, i - 1
  end
  return by_index, blocks[first].marker_lnum
end

local LIVE_AFTER_SECONDS = 2
local LIVE_WIDTH = #"999s"

local call_repaints = {}

local function live_outcome(bufnr, call)
  if call.exit then return { "exit " .. call.exit, "StrapsToolError" } end
  if call.state == "failed" then return { "failed", "StrapsToolError" } end
  if require("straps.loop").call_ended(call) then return { call.state, "StrapsRule" } end
  local repaint = call_repaints[bufnr]
  local seconds = repaint and math.floor((repaint.at - call.since) / 1e9) or 0
  if seconds < LIVE_AFTER_SECONDS then return end
  if call.state == "permission" then return { "permission", "StrapsPermit" } end
  if call.state == "running" then return { seconds .. "s", "StrapsTool" } end
end

local function tool_fold_summary(bufnr, name, target, result, width, call)
  local chunks, gap = { { "▸ ", "StrapsRule" }, { name, "StrapsRule" } }, "  "
  if result then
    if type(result.is_error) == "boolean" then
      chunks[#chunks + 1] = { " · ", "StrapsRule" }
      local exit = result.exit
      if type(exit) == "number" and exit ~= 0 and math.abs(exit) < math.huge and exit % 1 == 0 then
        chunks[#chunks + 1] = { ("exit %d"):format(exit), "StrapsToolError" }
      elseif result.is_error then
        chunks[#chunks + 1] = { "failed", "StrapsToolError" }
      else
        chunks[#chunks + 1] = { "ok", "StrapsRule" }
      end
    end
    local count = result.count
    if type(count) == "number" and count >= 0 and count < math.huge and count % 1 == 0 then
      chunks[#chunks + 1] = { " · count: " .. count, "StrapsRule" }
    end
  elseif call then
    local outcome = live_outcome(bufnr, call)
    if outcome then
      vim.list_extend(chunks, { { " · ", "StrapsRule" }, outcome })
      if call.state == "running" then gap = gap .. (" "):rep(LIVE_WIDTH - #outcome[1]) end
    end
  end
  if target then
    if width then
      local used = 0
      for _, chunk in ipairs(chunks) do used = used + vim.fn.strdisplaywidth(chunk[1]) end
      target = M.truncate_middle(target, width - used - #gap)
    end
    if target ~= "" then chunks[#chunks + 1] = { gap .. target, "Normal" } end
  end
  return chunks
end

local function is_handoff(bufnr, marker_lnum)
  local lines = vim.api.nvim_buf_get_lines(bufnr, marker_lnum - 1, marker_lnum + 1, false)
  return lines[1] == "%%[straps:assistant]%%" and lines[2] == require("straps.state").HANDOFF_HEADING
end

local function line_count_chunks(blk, label, hl)
  local nlines = math.max(0, (blk.last_lnum or blk.first_lnum) - blk.first_lnum + 1)
  return { { "▸ ", "StrapsRule" }, { label, hl }, { (" · %d lines"):format(nlines), "StrapsRule" } }
end

local function fold_chunks(bufnr, blocks, idx, blk, width)
  if blk and blk.kind == "user" then
    local role = role_for(bufnr, blk)
    if role.hl == "StrapsRoleNotice" then
      local headline = block_headline(bufnr, blk, math.huge)
      headline = headline:gsub("^%[straps%] from agent .- %(buffer %d+%): ", ""):gsub("^%[straps%] ", "")
      if vim.fn.strdisplaywidth(headline) > 60 then headline = vim.fn.strcharpart(headline, 0, 59) .. "…" end
      return {
        { "▸ ", "StrapsRule" },
        { role.label, role.hl },
        { "   " .. headline, "StrapsRule" },
      }
    end
  end
  if blk and blk.kind == "system" then return line_count_chunks(blk, "system prompt", "StrapsRoleSystem") end
  if blk and is_handoff(bufnr, blk.marker_lnum) then return line_count_chunks(blk, "handoff", "StrapsRoleAgent") end
  if blk and blk.kind == "tool_use" then
    local attrs = blk.attrs or {}
    local name = fold_label(attrs.name) or "tool"
    local input = decode_tool_input(bufnr, blk)
    local entry = require("straps.registry").get("fn.tool_display")
    local target
    if entry and entry.source ~= TOOL_DISPLAY_SRC then
      local verb, args = tool_display_parts(name, input)
      name = fold_label(verb) or name
      target = fold_label(vim.trim(args))
    else
      target = fold_target(name, input)
    end
    local live = live_call_blocks(bufnr, blocks)
    return tool_fold_summary(bufnr, name, target, fold_result_attrs(bufnr, blocks, idx, attrs.id), width, live and live[idx])
  end
  if blk and blk.kind == "tool_result" then
    local attrs = blk.attrs or {}
    return tool_fold_summary(bufnr, "result", fold_label(attrs.id), attrs, width)
  end
  return { { "▸ ", "StrapsRule" }, { "⚙ tool", "StrapsTool" } }
end

function M._fold_summary(bufnr, start_lnum, width)
  local blocks = require("straps.state").list_blocks(bufnr)
  for i, blk in ipairs(blocks) do
    if blk.marker_lnum == start_lnum then
      return decorations.fold(bufnr, blk, width, fold_chunks(bufnr, blocks, i, blk, width))
    end
  end
  return fold_chunks(bufnr, blocks, nil, nil, width)
end

--- foldtext function for session buffers (Neovim >= 0.10 renders the returned
--- chunk list with color). Reads v:foldstart in the current buffer.
function M.foldtext()
  local buf = vim.api.nvim_get_current_buf()
  local win = vim.fn.win_getid()
  local info = vim.fn.getwininfo(win)[1]
  local width = vim.fn.winwidth(0) - (info and info.textoff or 0)
  return M._fold_summary(buf, vim.v.foldstart, width)
end

local function set_render_mark(bufnr, row, col, opts)
  opts.undo_restore = false
  vim.api.nvim_buf_set_extmark(bufnr, render_ns, row, col, opts)
end

-- Conceal the leading marker token on a marker line (display-only).
local function conceal_marker(bufnr, row, line, whole)
  local mlen = whole and #line or marker_len(line)
  if mlen then
    set_render_mark(bufnr, row, 0, {
      end_col = mlen,
      conceal = "",
    })
  end
end

local turn_stats = {}
local turn_stats_cleanup = false
local first_changed = {}
local drawn_state = {}

local function valid_turn_key(id)
  return type(id) == "string" and id ~= "" and not vim.startswith(id, "straps-replay-")
end

function M.turn_stats_key(tool_blocks)
  for _, b in ipairs(tool_blocks) do
    if valid_turn_key(b.id) then return b.id end
  end
end

function M.record_turn_stats(bufnr, key, ms, out)
  if not turn_stats_cleanup then
    turn_stats_cleanup = true
    vim.api.nvim_create_autocmd("BufWipeout", {
      group = vim.api.nvim_create_augroup("StrapsTurnStats", { clear = true }),
      callback = function(args) turn_stats[args.buf] = nil end,
    })
  end
  turn_stats[bufnr] = turn_stats[bufnr] or {}
  turn_stats[bufnr][key] = { ms = ms, out = out }
  local drawn = drawn_state[bufnr]
  if drawn then drawn.new_stats[key] = true end
end

local function turn_key(blocks, idx)
  for i = idx + 1, #blocks do
    local b = blocks[i]
    if TURN_KIND[b.kind] then return end
    if b.kind == "tool_use" and b.attrs and valid_turn_key(b.attrs.id) then return b.attrs.id end
  end
end

local function turn_key_counts(blocks)
  local counts = {}
  for i, b in ipairs(blocks) do
    if b.kind == "assistant" then
      local key = turn_key(blocks, i)
      if key then counts[key] = (counts[key] or 0) + 1 end
    end
  end
  return counts
end

local function format_tokens(n)
  if n >= 1000 then return ("%.1fk"):format(n / 1000) end
  return tostring(math.floor(n))
end

local function turn_stats_suffix(bufnr, blocks, idx, key_counts)
  local _, calls = turn_extent(blocks, idx)
  if calls == 0 then return nil end
  local parts = { calls == 1 and "1 call" or (calls .. " calls") }
  local key = turn_key(blocks, idx)
  local stats = key and key_counts[key] == 1 and turn_stats[bufnr] and turn_stats[bufnr][key]
  if stats then
    parts[#parts + 1] = ("%ds"):format(math.floor(stats.ms / 1000 + 0.5))
    if stats.out then parts[#parts + 1] = format_tokens(stats.out) .. " out" end
  end
  return " · " .. table.concat(parts, " · ")
end

local function render_block(bufnr, blocks, idx, key_counts)
  local blk = blocks[idx]
  local row = blk.marker_lnum - 1
  local line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1]
  if not line then
    return
  end
  local role = role_for(bufnr, blk)
  if role then
    conceal_marker(bufnr, row, line, blk.attrs and blk.attrs.submitted_human)
    decorations.header(bufnr, render_ns, row, blk, role, {
      virt_text = role_chunks(role, blk.kind == "assistant" and turn_stats_suffix(bufnr, blocks, idx, key_counts) or nil),
      virt_text_pos = blk.kind == "assistant" and not is_handoff(bufnr, blk.marker_lnum) and "overlay" or "inline",
      hl_mode = "combine",
    })
  elseif blk.kind == "tool_use" then
    -- Conceal the marker; draw the card header rule above it. (v1: card rules
    -- are always drawn — they read fine folded or open, since a closed fold
    -- hides the interior and shows only the colored foldtext.)
    conceal_marker(bufnr, row, line)
    local name = (blk.attrs and blk.attrs.name) or "tool"
    local verb, args = tool_display_parts(name, decode_tool_input(bufnr, blk))
    local header = {
      { "╭─ ", "StrapsCardBorder" },
      { verb, "StrapsTool" },
    }
    if args ~= "" then
      header[#header + 1] = { args, "StrapsRule" }
    end
    local used = vim.fn.strdisplaywidth(verb .. args)
    header[#header + 1] = { " " .. bar(RULE_WIDTH - 4 - used), "StrapsCardBorder" }
    set_render_mark(bufnr, row, 0, {
      virt_lines_above = true,
      virt_lines = { header },
    })
  elseif blk.kind == "tool_result" then
    -- Conceal the marker; a `result` divider above and a closing rule after.
    conceal_marker(bufnr, row, line)
    set_render_mark(bufnr, row, 0, {
      virt_lines_above = true,
      virt_lines = { {
        { "├─ result ", "StrapsCardBorder" },
        { bar(RULE_WIDTH - 10), "StrapsCardBorder" },
      } },
    })
    local first, last = blk.first_lnum - 1, blk.last_lnum - 1
    local lines = vim.api.nvim_buf_get_lines(bufnr, first, last + 1, false)
    local lo, hi = 1, #lines
    while lo <= hi and lines[lo]:match("^%s*$") do lo = lo + 1 end
    while hi >= lo and lines[hi]:match("^%s*$") do hi = hi - 1 end
    for i = lo, hi do
      local edge = lo == hi and "│" or (i == lo and "╭" or (i == hi and "╰" or "│"))
      set_render_mark(bufnr, first + i - 1, 0, {
        virt_text = { { edge .. " ", "StrapsCardBorder" } },
        virt_text_pos = "inline",
      })
    end
    local close_row = math.max(row, last)
    set_render_mark(bufnr, close_row, 0, {
      virt_lines_above = false,
      virt_lines = { { { "╰" .. bar(RULE_WIDTH - 1), "StrapsCardBorder" } } },
    })
  end
end

local progress_draw

local function text_widths(bufnr)
  local widths = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(win) == bufnr then
      local info = vim.fn.getwininfo(win)[1]
      widths[win] = info.width - info.textoff
    end
  end
  return widths
end

local function text_widths_by_tab(bufnr, drawn)
  local tab = vim.api.nvim_get_current_tabpage()
  local widths = { [tab] = text_widths(bufnr) }
  for other, entry in pairs(drawn and drawn.widths or {}) do
    if other ~= tab and vim.api.nvim_tabpage_is_valid(other) then widths[other] = entry end
  end
  return widths
end

local function redraw_start(blocks, changed_row, drawn, now)
  if not drawn or not changed_row then return 1 end
  local tab = vim.api.nvim_get_current_tabpage()
  if drawn.tool_display ~= now.tool_display or not vim.deep_equal(drawn.widths[tab], now.widths[tab]) then return 1 end
  for key, count in pairs(now.key_counts) do
    local before = drawn.key_counts[key]
    if before and before ~= count then return 1 end
  end
  local above, new_stats = false, vim.deepcopy(drawn.new_stats)
  for i = #blocks, 1, -1 do
    local blk = blocks[i]
    if blk.kind == "assistant" then
      above = above or blk.marker_lnum <= changed_row
      if next(new_stats) then new_stats[turn_key(blocks, i) or ""] = nil end
      if above and not next(new_stats) then return i end
    end
  end
  return 1
end

function M._render(bufnr, changed_only)
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
    return
  end
  decorations.invalidate(bufnr)
  local drawn, changed_row = drawn_state[bufnr], first_changed[bufnr]
  drawn_state[bufnr], first_changed[bufnr] = nil, nil
  local ok, straps = pcall(require, "straps")
  if ok and type(straps) == "table" and straps.config and straps.config.render == false then
    vim.api.nvim_buf_clear_namespace(bufnr, render_ns, 0, -1)
    return progress_draw(bufnr)
  end
  local state = require("straps.state")
  local blocks = state.list_blocks(bufnr)
  local key_counts = turn_key_counts(blocks)
  local now = { key_counts = key_counts, new_stats = {}, widths = text_widths_by_tab(bufnr, drawn),
    tool_display = require("straps.registry").bind("fn.tool_display") }
  local start = changed_only and redraw_start(blocks, changed_row, drawn, now) or 1
  local start_row = start > 1 and blocks[start].marker_lnum - 1 or 0
  vim.api.nvim_buf_clear_namespace(bufnr, render_ns, start_row, -1)
  local draft = state.draft_row(bufnr)
  local last = blocks[#blocks]
  local placeholder
  if draft and last and last.kind == "user" then
    local row = last.marker_lnum - 1
    local lines = vim.api.nvim_buf_get_lines(bufnr, row, draft, false)
    lines[1] = lines[1]:sub(marker_len(lines[1]) + 1)
    if not table.concat(lines):find("%S") then
      placeholder = last
      set_render_mark(bufnr, row, 0, {
        end_row = draft - 1,
        end_col = #lines == 1 and 1 or 0,
        conceal_lines = "",
      })
    end
  end
  for i = start, #blocks do
    if blocks[i] ~= placeholder then render_block(bufnr, blocks, i, key_counts) end
  end
  local last_row = state.transcript_end(bufnr)
  if last_row > start_row then
    local index = start
    for _, match in ipairs(vim.fn.matchbufline(bufnr, "\\C\\V\\^" .. require("straps.evidence").prefix, start_row + 1, last_row)) do
      while blocks[index] and blocks[index].last_lnum < match.lnum do index = index + 1 end
      local blk = blocks[index]
      if blk and blk.kind == "assistant" and blk.first_lnum <= match.lnum then
        set_render_mark(bufnr, match.lnum - 1, 0, { conceal_lines = "", invalidate = true })
      end
    end
  end
  if draft then
    conceal_marker(bufnr, draft, vim.api.nvim_buf_get_lines(bufnr, draft, draft + 1, false)[1])
    decorations.header(bufnr, render_ns, draft, nil, ROLE.user, {
      virt_text = role_chunks(ROLE.user, " · draft"),
      virt_text_pos = "overlay",
      hl_mode = "combine",
    })
  end
  now.partial = start > 1
  drawn_state[bufnr] = now
  progress_draw(bufnr)
end

-- Debounced render trigger: a per-buffer trailing uv timer coalesces a
-- streaming burst of nvim_buf_set_lines.
local render_timers = {}
local render_due = {}
local render_attached = {}
local RENDER_DEBOUNCE_MS = 30
local RENDER_MAX_WAIT_MS = 250

local function cancel_render_timer(bufnr)
  local t = render_timers[bufnr]
  render_timers[bufnr] = nil
  render_due[bufnr] = nil
  if t and not t:is_closing() then
    pcall(function() t:stop(); t:close() end)
  end
end

local render_now

local function schedule_render(bufnr)
  local t = render_timers[bufnr]
  if not t then
    t = vim.uv.new_timer()
    if not t then
      -- Handle exhaustion: fall back to a one-shot scheduled render.
      vim.schedule(function()
        if render_attached[bufnr] and vim.api.nvim_buf_is_valid(bufnr) then
          render_now(bufnr, require("straps.loop").running(bufnr))
        end
      end)
      return
    end
    render_timers[bufnr] = t
  end
  local now = vim.uv.hrtime() / 1e6
  render_due[bufnr] = render_due[bufnr] or now + RENDER_MAX_WAIT_MS
  if now + RENDER_DEBOUNCE_MS > render_due[bufnr] and t:is_active() then return end
  -- (Re)arm the trailing timer; a fresh delta within the window pushes it out.
  t:stop()
  t:start(RENDER_DEBOUNCE_MS, 0, function()
    vim.schedule(function()
      cancel_render_timer(bufnr)
      if render_attached[bufnr] and vim.api.nvim_buf_is_valid(bufnr) then
        render_now(bufnr, require("straps.loop").running(bufnr))
      end
    end)
  end)
end

local function finish_partial_render(bufnr)
  if drawn_state[bufnr] and drawn_state[bufnr].partial and render_attached[bufnr] then schedule_render(bufnr) end
end

local attach_ids = 0

function M._attach_render(bufnr)
  if render_attached[bufnr] then
    return
  end
  attach_ids = attach_ids + 1
  local id = attach_ids
  render_attached[bufnr] = id
  vim.api.nvim_buf_attach(bufnr, false, {
    on_lines = function(_, b, _, first)
      if render_attached[b] ~= id or not vim.api.nvim_buf_is_valid(b) then
        if render_attached[b] == id then render_attached[b] = nil end
        return true
      end
      local ok, straps = pcall(require, "straps")
      if ok and type(straps) == "table" and straps.config and straps.config.render == false then
        cancel_render_timer(b)
        render_attached[b] = nil
        return true
      end
      first_changed[b] = math.min(first, first_changed[b] or first)
      schedule_render(b)
    end,
    on_detach = function(_, b)
      if render_attached[b] == id then
        cancel_render_timer(b)
        render_attached[b], drawn_state[b], first_changed[b] = nil, nil, nil
      end
    end,
  })
end

function M.detach_render(bufnr)
  bufnr = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  decorations.invalidate(bufnr)
  cancel_render_timer(bufnr)
  render_attached[bufnr], drawn_state[bufnr], first_changed[bufnr] = nil, nil, nil
  if vim.api.nvim_buf_is_valid(bufnr) then vim.api.nvim_buf_clear_namespace(bufnr, render_ns, 0, -1) end
  progress_draw(bufnr)
end

local render_failed = false
local rendered_this_turn = {}

function render_now(bufnr, changed_only)
  decorations.invalidate(bufnr)
  if not rendered_this_turn[bufnr] then
    rendered_this_turn[bufnr] = true
    vim.schedule(function() rendered_this_turn[bufnr] = nil end)
  end
  local registry = require("straps.registry")
  local ok, err
  if registry.get("fn.render") then
    ok, err = pcall(registry.call, "fn.render", bufnr, changed_only)
  elseif not registry.get("fn.provider") then
    ok, err = pcall(M._render, bufnr, changed_only)
  else
    ok = true
  end
  if not ok and not render_failed then
    render_failed = true
    vim.notify("straps: fn.render failed: " .. tostring(err), vim.log.levels.WARN)
  end
end

function M.apply_render(bufnr)
  local ok, straps = pcall(require, "straps")
  if ok and type(straps) == "table" and straps.config and straps.config.render == false then return end
  if not vim.api.nvim_buf_is_valid(bufnr) then return end
  render_now(bufnr)
  M._attach_render(bufnr)
end

--- Redraw every surface a straps status component can live on. :redrawstatus
--- covers statuslines and winbars but NOT the tabline (:help :redrawstatus), so
--- a hand-rolled tabline component would otherwise render frozen state. `all`
--- redraws every window's statusline rather than just the current one.
function M.redraw_status(all)
  pcall(vim.cmd, all and "redrawstatus!" or "redrawstatus")
  pcall(vim.cmd, "redrawtabline")
end

--- Set the per-buffer status flag ("running" | "idle") and redraw the
--- statusline. The loop calls this (or sets vim.b straps_status directly)
--- around a run; statuslines read vim.b.straps_status.
function M.set_status(bufnr, status)
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.b[bufnr].straps_status = status
    M.redraw_status()
  end
end

--- Resolve the session buffer a command should act on: a session buffer is
--- its own target; from any other buffer, the session shown in the only
--- session window of the current tab; else nil.
function M.resolve_session(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if vim.b[bufnr].straps_session then
    return bufnr
  end
  local found
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local b = vim.api.nvim_win_get_buf(win)
    if vim.b[b].straps_session and b ~= found then
      if found then
        return nil
      end
      found = b
    end
  end
  return found
end

M.NOT_A_SESSION = "straps: not in a straps session (open one with :Straps, or keep exactly one session window visible)"

function M.require_session(bufnr)
  local target = M.resolve_session(bufnr)
  if not target then
    vim.notify(M.NOT_A_SESSION, vim.log.levels.WARN)
  end
  return target
end

-- Parse a path:line[:col] reference under the cursor. Returns path, line,
-- col (col may be nil) or nil when the cursor is not on one.
local function file_ref_at_cursor()
  local text = vim.api.nvim_get_current_line()
  local cur = vim.api.nvim_win_get_cursor(0)[2] + 1
  local init = 1
  while true do
    local s, e, path, lnum, col = text:find("([%w_%.%/~%-]+):(%d+):?(%d*)", init)
    if not s then
      return nil
    end
    if cur >= s and cur <= e then
      return path, tonumber(lnum), tonumber(col)
    end
    init = e + 1
  end
end

--- Open the path:line[:col] reference under the cursor in a non-session
--- window: reuse one already showing the file, else the first non-session
--- window, else a new split (same policy as tool.show_user). Returns true
--- when a reference was opened, false when the cursor is not on a readable
--- one — the gf mapping falls back to native gf then.
function M.open_file_ref()
  local path, lnum, col = file_ref_at_cursor()
  if not path then
    return false
  end
  local full = vim.fn.fnamemodify(path, ":p")
  if vim.fn.filereadable(full) == 0 then
    return false
  end
  local buf = vim.fn.bufadd(full)
  if not pcall(vim.fn.bufload, buf) then
    return false
  end
  local target
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(win) == buf then
      target = win
      break
    end
  end
  if not target then
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local b = vim.api.nvim_win_get_buf(win)
      if not vim.b[b].straps_session
          and vim.api.nvim_win_get_config(win).relative == "" then
        target = win
        break
      end
    end
  end
  if not target then
    vim.cmd("botright vsplit")
    target = vim.api.nvim_get_current_win()
  end
  vim.api.nvim_win_set_buf(target, buf)
  vim.api.nvim_set_current_win(target)
  lnum = math.max(1, math.min(lnum or 1, vim.api.nvim_buf_line_count(buf)))
  pcall(vim.api.nvim_win_set_cursor, target, { lnum, math.max(0, (col or 1) - 1) })
  vim.cmd("normal! zz")
  return true
end

-- Per-session findings lists (quickfix isolation) ---------------------------
-- Findings-list service moved to straps.findings; delegations kept because
-- ui.set_locations has internal callers (transcript outline) and external
-- callers/tests.

--- The window showing session buffer `bufnr`, or nil. Non-floating, and
--- deterministic (lowest win id) so a grep and the later bulk_replace on the
--- same session resolve to the SAME window's location list.
function M.session_win(bufnr)
  return require("straps.findings").session_win(bufnr)
end

--- Set this session's findings list. `what` = { title, items }. Uses the
--- session window's location list when on-screen (isolated per session), else
--- the session's private store. `open` opens the matching list window when there
--- are entries. Returns "loclist", "quickfix" or findings.STORE_KIND, which
--- findings.nav_hint turns into the matching navigation hint.
function M.set_locations(bufnr, what, open)
  return require("straps.findings").set_locations(bufnr, what, open)
end

--- Read this session's findings list. Returns items(list), kind, win-or-nil.
function M.get_locations(bufnr)
  return require("straps.findings").get_locations(bufnr)
end

--- Run an ex substitution across this session's findings list: `:ldo` in its
--- window (private) when on-screen, else `:cdo` globally. `body` is the part
--- after the do-command, e.g. "s#a#b#ge | update". Returns ok, err, kind.
function M.locations_do(bufnr, body)
  return require("straps.findings").locations_do(bufnr, body)
end

-- Buffer-local gf that understands the path:line references straps agents
-- are prompted to emit (and that grep results carry). Native gf remains the
-- fallback for plain paths without a :line suffix.
function M.map_file_refs(bufnr)
  vim.keymap.set("n", "gf", function()
    if not M.open_file_ref() then
      local ok, err = pcall(vim.cmd, "normal! gf")
      if not ok then
        vim.notify("straps: gf: " .. tostring(err):gsub("^Vim%(normal%):", ""), vim.log.levels.WARN)
      end
    end
  end, { buffer = bufnr, desc = "straps: open file[:line[:col]] under cursor" })
end

local function open_in_window(bufnr, split_cmd, session)
  for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
    if vim.api.nvim_win_get_tabpage(win) == vim.api.nvim_get_current_tabpage() then
      vim.api.nvim_set_current_win(win)
      return true
    end
  end
  if session and require("straps.dock").open(bufnr, split_cmd) then return false end
  if split_cmd == "none" then
    vim.cmd("buffer " .. bufnr)
  else
    vim.cmd(split_cmd and split_cmd ~= "" and split_cmd or "split")
    vim.api.nvim_win_set_buf(0, bufnr)
  end
  return false
end

-- Global corpus (stdpath("config")/straps/init.lua, if any): the user's
-- cwd-independent library of skills/tools/hooks/fns, loaded FIRST so a
-- project .straps.lua can override an entry (later define wins). Project
-- registry (trusted .straps.lua, if any) loads next, so project-defined
-- tools exist for the session's first request and land after the builtins
-- in seq order (append-only, cache-safe). pcall: opening a session must
-- never fail because either file is broken.
function M.load_registries()
  pcall(require("straps").load_global_registry)
  pcall(require("straps").load_project_registry)
end

-- Registry loading is the caller's job.
local function present_session(bufnr, split_cmd, opts)
  require("straps.state").open_draft(bufnr, opts)
  open_in_window(bufnr, split_cmd, true)
  -- Don't stomp a live status: a running subagent brought on-screen by the
  -- agents picker is still "running".
  if vim.b[bufnr].straps_status == nil then
    vim.b[bufnr].straps_status = "idle"
  end
  M.apply_fold_opts(bufnr)
  M.apply_file_ref_match(bufnr)
  register_winbar_lifecycle()
  apply_winbar()
  if not rendered_this_turn[bufnr] then M.apply_render(bufnr) end
  M.map_session_keys(bufnr)
  if not require("straps.since_you_left").preserve_view(bufnr) then
    vim.api.nvim_win_set_cursor(0, { vim.api.nvim_buf_line_count(bufnr), 0 })
  end
  return bufnr
end

--- Bring a session transcript on-screen with the full session wiring, after
--- loading the global corpus and the project registry. Public so callers
--- holding a live session bufnr (e.g. the running-agents picker) can use it.
--- @param bufnr integer session transcript buffer
--- @param split_cmd string? the :split command to open the window with;
---   defaults to "split" (horizontal). Pass "vertical split" for a vsplit,
---   or any modifier chain ("botright vsplit", "leftabove split", ...). The
---   user commands derive this from <mods>, so `:vertical Straps` just works.
---   The sentinel "none" reuses the current window (oil-style) via :buffer
---   instead of splitting, recording a jumplist entry so <C-o>/<C-i> navigate
---   back to the replaced buffer and forward again. A window in the current
---   tab already showing bufnr is focused instead of opening another.
--- @param opts table? `{ keep_unmodified = true }` leaves an unmodified buffer
---   unmodified after the draft line is added (resume_session passes it).
function M.show_session(bufnr, split_cmd, opts)
  M.load_registries()
  return present_session(bufnr, split_cmd, opts)
end

function M.grantable_categories()
  local categories, seen = {}, { read = true, define = true }
  for _, category in ipairs(require("straps.registry").try_call("fn.capability") or {}) do
    if not seen[category] then
      categories[#categories + 1] = category
      seen[category] = true
    end
  end
  if not seen.agent_tool then categories[#categories + 1] = "agent_tool" end
  return categories
end

-- nil when every token is a grantable category, else the error message.
local function validate_categories(tokens)
  local grantable = M.grantable_categories()
  local is_grantable = {}
  for _, c in ipairs(grantable) do is_grantable[c] = true end
  for _, tok in ipairs(tokens) do
    if not is_grantable[tok] then
      return "unknown auto category " .. vim.inspect(tok)
        .. " (valid: " .. table.concat(grantable, ", ") .. ")"
    end
  end
  return nil
end

--- Open a fresh session.
--- @param split_cmd string? split command to open the window with (see
---   M.show_session); nil/"" → horizontal "split".
--- @param opts table? launch options (the `:Straps [cats] [-- text]` form):
---   grants = { "edit", ... } permission categories granted to the new
---   session (validated before anything is created); instruction = text to
---   seed the trailing user block with; send = true starts the run when the
---   seeded block is non-empty; explicit_split = true when the caller passed a
---   window modifier, which disables the startup window reuse below; data_buf =
---   the buffer that instruction quotes, so stdin is not appended when
---   instruction already quotes the stdin buffer.
---   During startup (v:vim_did_enter == 0, i.e. `nvim +Straps`) the text of
---   the stdin buffer (`nvim -`, recorded by plugin/straps.lua) is appended to
---   the seed and that buffer is wiped, and the session takes over the
---   startup window instead of splitting when that window shows the stdin
---   buffer or the empty [No Name] buffer.
function M.open_session(split_cmd, opts)
  opts = opts or {}
  local grants = opts.grants or {}
  if #grants > 0 then
    local err = validate_categories(grants)
    if err then
      return notify_err("straps: " .. err .. "; put the request after `--` (:Straps -- fix the bug)")
    end
  end
  local state = require("straps.state")
  local registry = require("straps.registry")
  local starting = vim.v.vim_did_enter == 0

  local stdin_buf = vim.g.straps_stdin_buf
  if not (starting and type(stdin_buf) == "number" and vim.api.nvim_buf_is_loaded(stdin_buf)) then
    stdin_buf = nil
  end
  local seed = opts.instruction or ""
  local has_piped = false
  if stdin_buf then
    local piped = table.concat(vim.api.nvim_buf_get_lines(stdin_buf, 0, -1, false), "\n")
    if piped:match("%S") and opts.data_buf ~= stdin_buf then
      has_piped = true
      seed = seed ~= "" and (seed .. "\n\n" .. piped) or piped
    end
    vim.g.straps_stdin_buf = nil
  end

  M.load_registries()
  local bufnr = state.new_session()
  for _, c in ipairs(grants) do
    registry.grant(bufnr, "cap:" .. c)
  end
  if seed ~= "" then
    state.seed_user(bufnr, seed, has_piped and (opts.instruction or "") or nil)
  end

  local cur = vim.api.nvim_get_current_buf()
  local reuse = starting and not opts.explicit_split and (
    cur == stdin_buf
    or (vim.api.nvim_buf_get_name(cur) == "" and not vim.bo[cur].modified
      and vim.api.nvim_buf_line_count(cur) == 1
      and vim.api.nvim_buf_get_lines(cur, 0, 1, false)[1] == "")
  )
  if stdin_buf then
    vim.bo[stdin_buf].bufhidden = "hide"
  end
  present_session(bufnr, reuse and "none" or split_cmd)
  if stdin_buf then
    pcall(vim.api.nvim_buf_delete, stdin_buf, { force = true })
  end

  if opts.send then
    if (state.last_user_text(bufnr) or "") ~= "" then
      require("straps.provenance").start(bufnr, opts.instruction)
    else
      vim.notify("straps: nothing to send — give :Straps! an instruction after `--` or pipe stdin",
        vim.log.levels.WARN)
    end
  end
  return bufnr
end

function M.heal_session(bufnr, advice)
  local healed = require("straps.state").heal_interrupted(bufnr)
  if healed > 0 then
    vim.notify(("straps: this session was interrupted mid-run; marked %d unfinished tool call(s) as interrupted%s")
      :format(healed, advice or ""))
  end
end

--- Resume a durable session: same as open_session, but the transcript comes
--- from an existing *.straps file via open_session_file. path nil → the most
--- recent saved session (state.list_sessions()[1]); no saved sessions →
--- notify and fall through to a fresh session.
--- @param split_cmd string? split command to open the window with (see
---   M.show_session); nil/"" → horizontal "split".
function M.resume_session(path, split_cmd, opts)
  local state = require("straps.state")
  if not path then
    local sessions = state.list_sessions({ limit = 1 })
    if not sessions[1] then
      vim.notify("straps: no saved sessions; opened a new session", vim.log.levels.WARN)
      return M.open_session(split_cmd)
    end
    path = sessions[1].path
  end
  local bufnr = state.open_session_file(path)
  if not (opts and opts.imported) then M.heal_session(bufnr, " (:StrapsContinue to pick up)") end
  return M.show_session(bufnr, split_cmd, { keep_unmodified = true })
end

--- Open a picker over state.list_sessions() ({ path, name, mtime }, newest
--- first) and resume_session() whichever one is picked. No saved sessions →
--- notify and fall through to a fresh session (mirrors resume_session()'s
--- own no-path fallback).
-- A compact relative age for a session mtime: "just now", "5m ago", "2h ago",
-- "3d ago", else an absolute date once it's a week or more old.
local function relative_time(mtime)
  local delta = os.time() - (mtime or 0)
  if delta < 0 then delta = 0 end
  if delta < 60 then
    return "just now"
  elseif delta < 3600 then
    return ("%dm ago"):format(math.floor(delta / 60))
  elseif delta < 86400 then
    return ("%dh ago"):format(math.floor(delta / 3600))
  elseif delta < 7 * 86400 then
    return ("%dd ago"):format(math.floor(delta / 86400))
  end
  return os.date("%Y-%m-%d", mtime)
end
M._relative_time = relative_time -- exposed for tests

-- The picker row for a saved session: its summary (durable title or first
-- prompt) when present, else the timestamped filename, followed by a
-- right-of-centre relative age. Kept in one place so pick_session and any
-- fuzzy-backend override format rows identically.
local function session_format_item(s)
  local label = (s.summary and s.summary ~= "") and s.summary or s.name
  return ("%s  ·  %s"):format(label, relative_time(s.mtime))
end
M._session_format_item = session_format_item

-- Rich session picker with a transcript preview pane, via snacks.nvim when it
-- exposes a full picker (Snacks.picker). Returns true when it drove the pick,
-- false to fall back to the plain vim.ui.select list. Each row fuzzy-matches on
-- the summary; the preview pane renders the transcript file itself. Exposed as
-- M._pick_session_rich so tests (and users without a preview-capable picker)
-- can override it to force the plain list path.
function M._pick_session_rich(sessions, on_choice)
  local ok_snacks, snacks = pcall(require, "snacks")
  if not (ok_snacks and type(snacks) == "table" and snacks.picker
    and type(snacks.picker.pick) == "function") then
    return false
  end
  local pok = pcall(function()
    local finder_items = {}
    for i, s in ipairs(sessions) do
      finder_items[#finder_items + 1] = {
        idx = i,
        text = session_format_item(s), -- what fuzzy-matches
        file = s.path, -- previewed + shows syntax as filetype=straps
        session = s,
      }
    end
    snacks.picker.pick({
      source = "straps sessions",
      title = "straps: resume session",
      items = finder_items,
      format = "text",
      preview = "file",
      confirm = function(picker, item)
        picker:close()
        if item and item.session then
          vim.schedule(function() on_choice(item.session) end)
        end
      end,
    })
  end)
  return pok
end

function M.pick_session(split_cmd)
  local state = require("straps.state")
  local sessions = state.list_sessions()
  if #sessions == 0 then
    vim.notify("straps: no saved sessions; opened a new session", vim.log.levels.WARN)
    return M.open_session(split_cmd)
  end
  local function resume(choice)
    if choice then
      M.resume_session(choice.path, split_cmd)
    end
  end
  -- Prefer a fuzzy picker with a live transcript preview; fall back to the
  -- plain vim.ui.select list (M.pick) when no rich backend is available.
  if M._pick_session_rich(sessions, resume) then
    return
  end
  M.pick(sessions, {
    prompt = "straps: resume session",
    format_item = session_format_item,
  }, resume)
end

--- Give a saved session a durable title (state.set_session_title), so the
--- resume picker, the permission rows and the dock winbar show it. `bufnr` is a
--- file-backed session buffer; `title` nil prompts for one (pre-filled with the
--- current title), "" clears it. No-op with a notice on an ephemeral session.
function M.rename_session(bufnr, title)
  local state = require("straps.state")
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local path = vim.api.nvim_buf_get_name(bufnr)
  if not path:match("%.straps$") or vim.fn.filereadable(path) == 0 then
    vim.notify("straps: not a saved session — nothing to rename", vim.log.levels.WARN)
    return
  end
  local function apply(t)
    if t == nil then
      return -- cancelled
    end
    local ok, err = state.set_session_title(path, t)
    if ok then
      M.forget_session_title(bufnr)
      require("straps.permission_review").changed()
      pcall(vim.cmd, "redrawstatus!")
      vim.notify(t == "" and "straps: session title cleared"
        or ("straps: session titled " .. t), vim.log.levels.INFO)
    else
      vim.notify("straps: could not write session title: " .. tostring(err), vim.log.levels.WARN)
    end
  end
  if title ~= nil then
    return apply(title)
  end
  vim.ui.input({
    prompt = "session title: ",
    default = state.session_title(path) or "",
  }, apply)
end

--- Full-text search across every saved transcript: grep session_dir/*.straps
--- for `pattern` and load the hits into the quickfix list (title
--- "straps: sessions /pattern/"), so :cnext/:cprev step through them and <CR>
--- opens the transcript at the matching line. Uses ripgrep when present, else
--- a vim.regex scan of each file. Marker lines, escape lines and the system block
--- are skipped. ripgrep runs in the background; the
--- quickfix list changes only when there are hits, and an rg failure or an
--- invalid pattern is reported at ERROR. on_done(n), when given, receives the
--- number of matches once the search settles.
function M.grep_sessions(pattern, on_done)
  local state = require("straps.state")
  local function done(n)
    if on_done then on_done(n) end
  end
  local dir = state.session_dir()
  if not dir then
    vim.notify("straps: no session dir to search", vim.log.levels.WARN)
    return done(0)
  end
  local files = vim.fn.glob(dir .. "/*.straps", false, true)
  if #files == 0 then
    vim.notify("straps: no saved sessions to search", vim.log.levels.WARN)
    return done(0)
  end

  local items = {}
  local conversation_lines = {}
  local function read_lines(path)
    local ok, lines = pcall(vim.fn.readfile, path)
    if ok then return lines end
    notify_err("straps: :StrapsSearch: cannot read " .. path)
    return {}
  end
  local function in_conversation(path, lnum)
    if not conversation_lines[path] then
      local inside, kind = {}, nil
      for i, line in ipairs(read_lines(path)) do
        kind = state.match_marker(line) or kind
        inside[i] = kind ~= "system"
      end
      conversation_lines[path] = inside
    end
    return conversation_lines[path][lnum]
  end
  local function add_hit(path, lnum, text)
    -- Skip transcript scaffolding: marker lines and escaped lines.
    if text:match("^%%%%%[straps:") or text:match("^%%%%%[%[esc%]%]") then
      return
    end
    local abs = vim.fn.fnamemodify(path, ":p")
    if not in_conversation(abs, lnum) then return end
    items[#items + 1] = {
      filename = abs,
      lnum = lnum,
      text = vim.trim(text),
    }
  end

  local function finish()
    if #items == 0 then
      vim.notify("straps: no session matches for /" .. pattern .. "/", vim.log.levels.WARN)
      return done(0)
    end
    vim.fn.setqflist({}, " ", {
      title = "straps: sessions /" .. pattern .. "/",
      items = items,
    })
    vim.cmd("botright copen")
    done(#items)
  end

  local rg = vim.fn.exepath("rg")
  if rg ~= "" then
    vim.system({ rg, "--vimgrep", "--no-heading", "--color=never", "--", pattern, unpack(files) },
      { text = true }, vim.schedule_wrap(function(res)
        if res.code > 1 then
          notify_err("straps: :StrapsSearch: rg exited " .. res.code .. ": " .. vim.trim(res.stderr or ""))
          if res.code ~= 2 or (res.stdout or "") == "" then
            return done(0)
          end
        end
        for _, line in ipairs(vim.split(res.stdout or "", "\n", { trimempty = true })) do
          local f, l, _, t = line:match("^(.-):(%d+):(%d+):(.*)$")
          if f then
            add_hit(f, tonumber(l), t)
          end
        end
        finish()
      end))
    return
  end
  local ok_re, re = pcall(vim.regex, pattern)
  if not ok_re then
    notify_err("straps: :StrapsSearch: invalid pattern /" .. pattern .. "/: " .. tostring(re))
    return done(0)
  end
  for _, path in ipairs(files) do
    for lnum, text in ipairs(read_lines(path)) do
      if re:match_str(text) then
        add_hit(path, lnum, text)
      end
    end
  end
  finish()
end

--- A short label for a session buffer: its filename tail, or a synthetic name
--- for ephemeral (nofile) sessions. Public because fn.peer_agents labels the
--- same buffers for the agent that running_agents labels for the user — one
--- naming scheme, not two.
function M.session_label(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return "buffer " .. bufnr
  end
  return vim.fn.fnamemodify(name, ":t")
end
local session_label = M.session_label
local title_cache = {}
vim.api.nvim_create_autocmd("BufWipeout", {
  group = vim.api.nvim_create_augroup("StrapsSessionTitleCache", { clear = true }),
  callback = function(ev) title_cache[ev.buf] = nil end,
})

local function human_title(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) or vim.bo[bufnr].buftype ~= "" then return nil end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then return nil end
  local mp = require("straps.state").session_meta_path(name)
  local stat = vim.uv.fs_stat(mp)
  local key = stat and table.concat({ mp, stat.size, stat.mtime.sec, stat.mtime.nsec, stat.ino }, ":") or mp
  local cached = title_cache[bufnr]
  local age = stat and os.time() - stat.mtime.sec or 2
  local settled = age >= 2 or age < -2
  if cached and cached.key == key and cached.settled then return cached.title end
  local title, by, generated = require("straps.state").session_title_meta(name)
  if type(title) ~= "string" or title == "" or (by == "straps_renamer" and generated == title) then title = nil end
  title_cache[bufnr] = { key = key, title = title, settled = settled }
  return title
end

function M.forget_session_title(bufnr)
  title_cache[bufnr] = nil
end

function M.session_identity(bufnr)
  local label = M.display_text(M.session_label(bufnr))
  local ok, title = pcall(human_title, bufnr)
  if not ok or not title then return label, nil end
  return label, M.truncate_middle(M.display_text(title), 40)
end

function M.session_title(bufnr)
  local label, title = M.session_identity(bufnr)
  return title and (title .. " (" .. label .. ")") or label
end


--- Snapshot of every currently-running agent, as
--- { bufnr, label, parent (bufnr|nil), parent_label (string|nil), depth,
---   task (string|nil) }, top-level agents first then by depth. "Agent" here
--- means a session buffer with an active run; a subagent is one whose
--- straps_parent points at another session buffer.
function M.running_agents()
  local bufs = require("straps.loop").running_sessions()
  local agents = {}
  for _, bufnr in ipairs(bufs) do
    local parent = vim.b[bufnr].straps_parent
    if type(parent) ~= "number" or not vim.api.nvim_buf_is_valid(parent) then
      parent = nil
    end
    agents[#agents + 1] = {
      bufnr = bufnr,
      label = session_label(bufnr),
      parent = parent,
      parent_label = parent and session_label(parent) or nil,
      depth = tonumber(vim.b[bufnr].straps_spawn_depth) or 0,
      task = vim.b[bufnr].straps_task,
    }
  end
  table.sort(agents, function(a, b)
    if a.depth ~= b.depth then
      return a.depth < b.depth
    end
    return a.bufnr < b.bufnr
  end)
  return agents
end

--- Picker over running agents; picking one brings its transcript on-screen
--- (M.show_session), so a running subagent is navigable to watch its output
--- live. Each row shows the session, its parent (for subagents), and the
--- one-line task the parent gave it.
function M.pick_agents(split_cmd)
  local agents = M.running_agents()
  if #agents == 0 then
    vim.notify("straps: no agents are running", vim.log.levels.WARN)
    return
  end
  M.pick(agents, {
    prompt = "straps: running agents",
    format_item = function(a)
      local parts = { a.label }
      if a.parent_label then
        parts[#parts + 1] = "◂ " .. a.parent_label
      end
      if a.task and a.task ~= "" then
        parts[#parts + 1] = a.task
      end
      local indent = string.rep("  ", a.depth)
      return indent .. table.concat(parts, "  ·  ")
    end,
  }, function(choice)
    if choice and vim.api.nvim_buf_is_valid(choice.bufnr) then
      M.show_session(choice.bufnr, split_cmd)
    end
  end)
end

--- Statusline component: a compact count of running agents, "" when none.
--- Format: "🤖 N" for N top-level runs, "🤖 N+M" when M subagents are also
--- active (M = agents with a parent), followed by " ◆N" when N of them wait
--- on the human. Drop it into a statusline with
--- %{v:lua.require'straps.ui'.agents_status()}.
function M.agents_status()
  local agents = M.running_agents()
  if #agents == 0 then
    return ""
  end
  local subs = 0
  for _, a in ipairs(agents) do
    if a.parent then
      subs = subs + 1
    end
  end
  local top = #agents - subs
  local attention = require("straps.attention")
  local waiting = 0
  for _, a in ipairs(agents) do
    if attention.waiting(a.bufnr) then waiting = waiting + 1 end
  end
  local text = subs > 0 and ("🤖 %d+%d"):format(top, subs) or ("🤖 %d"):format(top)
  if waiting > 0 then text = text .. (" ◆%d"):format(waiting) end
  return text
end

function M.all_sessions()
  local loop = require("straps.loop")
  local state = require("straps.state")

  local running = M.running_agents()

  -- Names of every loaded valid buffer, to exclude their paths from `saved`.
  -- (Do NOT use vim.fn.bufnr(path): it does substring/pattern matching and
  -- can false-positive or throw on special chars.)
  local loaded_names = {}
  local loaded = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) then
      local name = vim.api.nvim_buf_get_name(b)
      if name ~= "" then
        loaded_names[vim.fn.fnamemodify(name, ":p")] = true
      end
      if vim.b[b].straps_session == true and not loop.running(b) then
        local file_backed = vim.bo[b].buftype == "" and name ~= ""
        loaded[#loaded + 1] = {
          bufnr = b,
          label = session_label(b),
          title = file_backed and state.session_title(name) or nil,
          mtime = file_backed and vim.fn.getftime(name) or nil, -- -1 if unreadable
          info = M.session_info(b), -- may be nil when setup never ran
        }
      end
    end
  end

  local saved = {}
  for _, s in ipairs(state.list_sessions({ exclude = loaded_names })) do
    saved[#saved + 1] = s
  end

  return { running = running, loaded = loaded, saved = saved }
end

function M._agents_render(bufnr) return require("straps.agents").render(bufnr) end
function M.agents_refresh() return require("straps.agents").refresh() end
function M._agents_line(bufnr, line) return require("straps.agents").line(bufnr, line) end
function M._agents_key(bufnr, key) return require("straps.agents").key(bufnr, key) end
function M.open_agents(split_cmd) return require("straps.agents").open(split_cmd) end
function M.human_tokens(n)
  n = tonumber(n) or 0
  if n >= 1000 then
    local text = string.format("%.1fk", n / 1000)
    text = text:gsub("%.0k$", "k")
    return text
  end
  return tostring(n)
end

local function format_status(info)
  local out = " " .. info.model_label
  if info.effort and info.effort ~= "off" then out = out .. " · " .. info.effort end
  if info.overridden then out = out .. "*" end
  return out
end

local function format_usage(info)
  local u = info.usage
  if not u then return "" end
  local seg
  if info.context and info.context > 0 then
    seg = string.format("%s/%s (%d%%)",
      M.human_tokens(info.context_used), M.human_tokens(info.context), info.context_pct)
  else
    seg = M.human_tokens(info.context_used) .. " ctx"
  end
  if info.cache_pct then
    seg = seg .. string.format(" · cache %d%%", info.cache_pct)
  end
  return seg
end

--- Statusline component for a SESSION buffer: the provider-specific model and
--- effort that will be used for its next run. "" for non-session buffers (so it
--- disappears everywhere else). Format: " model" or " model · effort" (effort
--- omitted when "off"); a trailing "*" marks a session whose effective
--- provider/model/effort DIVERGES from the global config default. `bufnr`
--- defaults to the current buffer — pass it explicitly from a component that
--- runs outside the target window's context (lualine, heirline, a tabline).
--- Drop it into a statusline with
--- %{v:lua.require'straps.ui'.session_status()}.
function M.session_status(bufnr)
  local info = M.session_info(bufnr)
  if not info then
    return ""
  end
  return format_status(info)
end

--- A compact usage segment for a session buffer: context fill and cache hit
--- rate from the last response's token usage (vim.b.straps_usage, set by the
--- loop). "" when there is no usage yet or off a session buffer. `bufnr`
--- defaults to the current buffer. Kept self-contained so a manual statusline
--- can use it too.
function M.usage_status(bufnr)
  local info = M.session_info(bufnr)
  if not info then
    return ""
  end
  return format_usage(info)
end

function M.ratchet_status(bufnr)
  return require("straps.ratchet").status(bufnr or vim.api.nvim_get_current_buf())
end

--- Winbar for a session window: the active model/effort (session_status) plus
--- a right-aligned run status (running/idle). Auto-installed on session windows
--- unless config.session_winbar = false; also usable manually via
--- %{%v:lua.require'straps.ui'.session_winbar()%}. "" for non-session buffers.
--- `bufnr` defaults to the current buffer.
function M.session_winbar(bufnr)
  local info = M.session_info(bufnr)
  if not info then
    return ""
  end
  local left = ("straps" .. format_status(info)):gsub("%%", "%%%%")
  local usage = format_usage(info):gsub("%%", "%%%%")
  local mid = (usage ~= "") and (usage .. "  ") or ""
  local right = (info.save_error and "not saved  " or "") .. ((info.status == "running") and "● running" or "○ idle")
  local winid = vim.g.statusline_winid
  local group = (winid and winid ~= vim.api.nvim_get_current_win()) and "StrapsWinbarNC" or "StrapsWinbar"
  return "%#" .. group .. "#" .. left .. "%=" .. mid .. right .. " "
end

function M._agents_winbar()
  return require("straps.agents").winbar()
end

function M.winbar()
  local win = tonumber(vim.g.statusline_winid)
  if not win or not vim.api.nvim_win_is_valid(win) then win = vim.api.nvim_get_current_win() end
  local bufnr = vim.api.nvim_win_get_buf(win)
  local ok_s, s = pcall(require, "straps")
  local cfg = (ok_s and type(s) == "table" and type(s.config) == "table") and s.config or {}
  if vim.api.nvim_buf_get_name(bufnr) == "straps://agents" then
    if cfg.agents_winbar == false then
      return ""
    end
    -- pcall both layers: try_call nil-guards a MISSING entry but an error
    -- inside the fn propagates, and a throwing winbar expression makes Neovim
    -- reset the option (same hazard session_info guards against).
    local ok, wb = pcall(require("straps.registry").try_call, "fn.agents_winbar")
    return (ok and type(wb) == "string") and wb or ""
  end
  if vim.b[bufnr].straps_session == true then
    local dock = cfg.session_dock and require("straps.dock").is_window(win, bufnr)
    if not dock and cfg.session_winbar == false then return "" end
    local bar = M.session_winbar(bufnr)
    local ok, evidence = pcall(require, "straps.evidence")
    local hint = ok and evidence.winbar_hint(win, bufnr) or ""
    hint = hint:gsub("%%", "%%%%")
    if hint ~= "" then bar = bar .. " " .. hint .. " " end
    local dock_pending = dock and require("straps.dock").has_permission(bufnr)
    local waiting = require("straps.attention").wait_label(bufnr, dock_pending)
    if dock then
      local file, title = M.session_identity(bufnr)
      local waiting_cells = vim.fn.strdisplaywidth((waiting:gsub("%%#[^#]*#", ""):gsub("%%%*", "")))
      local room = vim.api.nvim_win_get_width(win) - vim.fn.strdisplaywidth(file) - 6 - math.min(waiting_cells, 12)
      local label = title and room >= 2 and (M.truncate_middle(title, room) .. " (" .. file .. ")") or file
      label = label:gsub("%%", "%%%%")
      if cfg.session_winbar == false then return " " .. label .. "  " .. waiting .. "%<" .. (hint ~= "" and hint or "") end
      return " " .. label .. "  " .. waiting .. "%<" .. bar
    end
    if waiting ~= "" then return " " .. waiting .. "%<" .. bar end
    return bar
  end
  return ""
end

-- BufWriteCmd for straps://registry/<name>: execute the buffer as Lua.
-- render() output is a registry.define{...} call, so :w redefines the entry.
local function write_entry_buffer(bufnr, name)
  local registry = require("straps.registry")
  local text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
  local chunk, load_err = load(text, "straps://registry/" .. name)
  if not chunk then
    notify_err("straps: " .. tostring(load_err))
    return
  end
  local ok, err = pcall(chunk)
  if not ok then
    notify_err("straps: " .. tostring(err))
    return
  end
  local entry = registry.get(name)
  local version = entry and entry.version or "?"
  vim.notify(("straps: redefined %s v%s"):format(name, version), vim.log.levels.INFO)
  vim.bo[bufnr].modified = false
end

--- Open (or reuse) the editable buffer for a registry entry. A window already
--- showing it gets focus; otherwise split_cmd (default "split") opens one, and
--- "none" swaps it into the current window.
function M.open_entry(name, split_cmd)
  local registry = require("straps.registry")
  if not registry.get(name) then
    notify_err("straps: no registry entry named " .. tostring(name))
    return
  end
  local bufname = "straps://registry/" .. name
  local bufnr = -1
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b) == bufname then
      bufnr = b
      break
    end
  end
  local created = bufnr == -1
  if created then
    bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_buf_set_name(bufnr, bufname)
  end
  -- Refresh from the registry unless the buffer holds unsaved edits.
  if created or not vim.bo[bufnr].modified then
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, vim.split(registry.render(name), "\n"))
    vim.bo[bufnr].modified = false
  end
  vim.bo[bufnr].buftype = "acwrite"
  vim.bo[bufnr].bufhidden = "hide"
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].filetype = "lua"
  if created then
    local group = vim.api.nvim_create_augroup(REG_AUGROUP, { clear = false })
    vim.api.nvim_create_autocmd("BufWriteCmd", {
      group = group,
      buffer = bufnr,
      callback = function()
        write_entry_buffer(bufnr, name)
      end,
    })
  end
  open_in_window(bufnr, split_cmd)
  return bufnr
end

--- Scratch listing of all registry entries; <CR> opens the entry under cursor
--- in the listing's window. split_cmd as for M.show_session.
function M.registry_list(split_cmd)
  local registry = require("straps.registry")
  local lines = {}
  for _, name in ipairs(registry.names()) do
    local entry = registry.get(name)
    local doc = (entry.doc or ""):match("[^\n]*") or ""
    lines[#lines + 1] = string.format("%-36s %-5s v%-3d %s", name, entry.kind, entry.version, doc)
  end
  if #lines == 0 then
    lines = { "-- registry is empty; did you call require('straps').setup()?" }
  end
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].bufhidden = "wipe"
  vim.keymap.set("n", "<CR>", function()
    local name = vim.api.nvim_get_current_line():match("^(%S+)")
    if name and require("straps.registry").get(name) then
      M.open_entry(name, "none")
    end
  end, { buffer = bufnr, desc = "straps: edit entry" })
  vim.cmd(split_cmd and split_cmd ~= "" and split_cmd or "split")
  vim.api.nvim_win_set_buf(0, bufnr)
  return bufnr
end

--- Execute the current buffer as a Lua chunk; notify results or error.
function M.eval_buffer()
  local bufnr = vim.api.nvim_get_current_buf()
  local text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
  local bufname = vim.api.nvim_buf_get_name(bufnr)
  if bufname == "" then
    bufname = "buffer " .. bufnr
  end
  local chunk, load_err = load(text, "straps:eval:" .. bufname)
  if not chunk then
    notify_err("straps: " .. tostring(load_err))
    return
  end
  local results = { pcall(chunk) }
  local ok = table.remove(results, 1)
  if not ok then
    notify_err("straps: eval error: " .. tostring(results[1]))
  elseif #results == 0 then
    vim.notify("straps: eval ok", vim.log.levels.INFO)
  else
    local parts = {}
    for i, r in ipairs(results) do
      parts[i] = vim.inspect(r)
    end
    vim.notify("straps: " .. table.concat(parts, ", "), vim.log.levels.INFO)
  end
end

local progress_ns = vim.api.nvim_create_namespace("straps_progress")
local progress_runs = {} -- bufnr -> { start = hrtime, label, timer }

local function progress_clear(bufnr)
  local st = progress_runs[bufnr]
  if not st then
    return
  end
  progress_runs[bufnr] = nil
  st.timer:stop()
  st.timer:close()
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_clear_namespace(bufnr, progress_ns, 0, -1)
  end
end

-- The elapsed clock ticks on a local timer regardless of the stream, so on
-- its own it cannot tell "alive" from "frozen". This segment reads the
-- last-byte time recorded by ctx.activity (the same signal the watchdog uses):
-- a silent-but-alive stream (pings, omitted thinking) shows "receiving", and a
-- genuine stall shows the silence grow — a real sign of life, not just a clock.
-- Only shown while waiting on the provider (streaming); a local tool produces
-- no stream bytes, so silence there is expected and not surfaced.
local function liveness_segment(streaming, silent_ms)
  if not streaming then
    return ""
  end
  if silent_ms < 2000 then
    return " · receiving"
  end
  return (" · silent %ds"):format(math.floor(silent_ms / 1000))
end
M._liveness_segment = liveness_segment -- exposed for tests

--- Record stream activity (called via ctx.activity from the provider's stdout
--- callback). Pure table write; no-op when no default-display run is active.
function M.note_activity(bufnr)
  local st = progress_runs[bufnr]
  if st then
    st.last_activity = vim.uv.hrtime()
  end
end

local function parallel_label(bufnr)
  local calls, ended = require("straps.loop").calls(bufnr)
  if not calls then return "parallel batch" end
  for _, call in ipairs(calls) do
    if call.state == "permission" then return "permission: " .. tostring(call.name) end
  end
  return ("%d/%d calls finished"):format(ended, #calls)
end

local call_timers, calls_scheduled = {}, {}

vim.api.nvim_create_autocmd("BufWipeout", {
  group = vim.api.nvim_create_augroup("StrapsCallRepaints", { clear = true }),
  callback = function(ev) call_repaints[ev.buf] = nil end,
})

--- How often the live tool rows of a session were repainted. Their times change
--- only with a repaint, and without a changedtick, so a cache of drawn rows
--- needs this in its key.
function M.call_repaints(bufnr)
  return call_repaints[bufnr] and call_repaints[bufnr].count or 0
end

local function repaint_calls(bufnr)
  if not vim.api.nvim_buf_is_loaded(bufnr) then return end
  call_repaints[bufnr] = { count = M.call_repaints(bufnr) + 1, at = vim.uv.hrtime() }
  local _, first = live_call_blocks(bufnr, require("straps.state").list_blocks(bufnr))
  local range = { (first or 1) - 1, vim.api.nvim_buf_line_count(bufnr) }
  pcall(vim.api.nvim__redraw, { buf = bufnr, range = range, valid = true, flush = false })
end

local function stop_call_timer(bufnr)
  local timer = call_timers[bufnr]
  call_timers[bufnr] = nil
  if timer then
    timer:stop()
    timer:close()
  end
end

local function calls_need_clock(bufnr)
  return vim.iter(require("straps.loop").calls(bufnr) or {}):any(function(call)
    return call.state == "running" or call.state == "permission"
  end)
end

local function update_call_timer(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) or not calls_need_clock(bufnr) then return stop_call_timer(bufnr) end
  if call_timers[bufnr] then return end
  local timer = vim.uv.new_timer()
  if not timer then return end
  call_timers[bufnr] = timer
  timer:start(500, 500, vim.schedule_wrap(function()
    if call_timers[bufnr] ~= timer then return end
    update_call_timer(bufnr)
    repaint_calls(bufnr)
  end))
end

--- Called by the loop when a tool call of the running batch changes state, and
--- when the batch is over.
function M.calls_changed(bufnr)
  if calls_scheduled[bufnr] then return end
  calls_scheduled[bufnr] = true
  vim.schedule(function()
    calls_scheduled[bufnr] = nil
    update_call_timer(bufnr)
    repaint_calls(bufnr)
    progress_draw(bufnr)
  end)
end

function M.progress_info(bufnr)
  local st = progress_runs[bufnr]
  if not st then return end
  local now = vim.uv.hrtime()
  return {
    phase = st.parallel and parallel_label(bufnr) or st.phase, turn = st.turn, max = st.max,
    seconds = math.floor((now - st.start) / 1e9),
    phase_seconds = math.floor((now - st.phase_start) / 1e9),
    silent = st.streaming and math.floor((now - (st.last_activity or st.start)) / 1e9) or nil,
  }
end

local function fold_closed(win, lnum)
  if win == vim.api.nvim_get_current_win() then return vim.fn.foldclosed(lnum) ~= -1 end
  return vim.api.nvim_win_call(win, function() return vim.fn.foldclosed(lnum) end) ~= -1
end

function progress_draw(bufnr)
  local st = progress_runs[bufnr]
  if not st then
    return
  end
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return progress_clear(bufnr)
  end
  local now = vim.uv.hrtime()
  local label = ("%s · %ds"):format(st.parallel and "⚙ " .. parallel_label(bufnr) or st.label, math.floor((now - st.phase_start) / 1e9))
  local live = liveness_segment(st.streaming, (now - (st.last_activity or st.start)) / 1e6)
  local text = label .. live .. " · <CR> steer · :StrapsStop stop"
  local visible = not st.inline or st.inline()
  if not vim.api.nvim_buf_is_valid(bufnr) or progress_runs[bufnr] ~= st then return end
  vim.api.nvim_buf_clear_namespace(bufnr, progress_ns, 0, -1)
  if not visible then return end
  local tail = require("straps.state").transcript_end(bufnr)
  if tail == 0 then return end
  local function concealed(row)
    return require("straps.evidence").is_declaration(vim.api.nvim_buf_get_lines(bufnr, row - 1, row, false)[1])
      and vim.iter(vim.api.nvim_buf_get_extmarks(bufnr, render_ns, { row - 1, 0 }, { row - 1, 0 }, { details = true }))
        :any(function(mark) return mark[4].conceal_lines ~= nil and not mark[4].invalid end)
  end
  while tail > 1 and concealed(tail) do tail = tail - 1 end
  local widths = text_widths(bufnr)
  for win in pairs(widths) do
    if fold_closed(win, tail) then
      vim.api.nvim_buf_set_extmark(bufnr, progress_ns, require("straps.state").transcript_end(bufnr), 0,
        { virt_lines = { { { text, "StrapsProgress" } } }, virt_lines_above = true })
      return
    end
  end
  local on_header = marker_len(vim.api.nvim_buf_get_lines(bufnr, tail - 1, tail, false)[1]) ~= nil
  local chunks = { { text, "StrapsProgress" } }
  if on_header then
    for _, width in pairs(widths) do
      if width < RULE_WIDTH + 1 + vim.fn.strdisplaywidth(label) then
        vim.api.nvim_buf_set_extmark(bufnr, progress_ns, tail - 1, 0, { virt_lines = { chunks } })
        return
      end
    end
  end
  vim.api.nvim_buf_set_extmark(bufnr, progress_ns, tail - 1, 0, {
    virt_text = chunks,
    virt_text_pos = not on_header and "eol" or nil,
    virt_text_win_col = on_header and RULE_WIDTH + 1 or nil,
  })
end

--- Default progress display for hook.on_progress events.
function M.progress(bufnr, ev, opts)
  if type(ev) ~= "table" or not bufnr then
    return
  end
  if ev.type == "done" then
    finish_partial_render(bufnr)
    return progress_clear(bufnr)
  end
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return progress_clear(bufnr)
  end
  local st = progress_runs[bufnr]
  if not st then
    st = { start = vim.uv.hrtime(), label = "⏳ thinking", phase = "thinking", timer = vim.uv.new_timer() }
    st.phase_start = st.start
    progress_runs[bufnr] = st
    st.timer:start(500, 500, vim.schedule_wrap(function()
      if progress_runs[bufnr] == st then
        progress_draw(bufnr) -- clears itself if the buffer went invalid
      end
    end))
  end
  st.inline = opts and opts.inline or nil
  local parallel = ev.type == "tool" and ev.parallel == true
  if ev.type ~= "steer_queued" and ev.type ~= "start" then
    if not (parallel and st.parallel) then st.phase_start = vim.uv.hrtime() end
    st.parallel = parallel
  end
  if ev.type == "tool" or ev.type == "gate" then
    local name = parallel and "parallel batch" or tostring(ev.name)
    if ev.type == "gate" then name = "permission: " .. name end
    st.phase, st.turn, st.max = name, nil, nil
    st.label = "⚙ " .. name
    st.streaming = false -- a local tool produces no stream bytes
  elseif ev.type == "thinking" then
    -- turn N/M makes turn burn visible during long runs (M = config.max_turns)
    st.phase, st.turn, st.max = "thinking", ev.turn, ev.max
    if ev.turn and ev.max then
      st.label = ("⏳ thinking · turn %d/%d"):format(ev.turn, ev.max)
    else
      st.label = "⏳ thinking"
    end
    -- Now waiting on the provider: start the silence clock at request send so
    -- "silent Ns" is honest before the first byte, and reset it on activity.
    st.streaming = true
    st.last_activity = vim.uv.hrtime()
  elseif ev.type == "tool_done" then
    st.phase = "thinking"
    st.label = "⏳ thinking"
    st.streaming = false -- the next turn's "thinking" event re-arms it
  elseif ev.type == "rollover" then
    st.phase, st.turn, st.max = "rolling over", nil, nil
    st.label = "⏳ rolling over"
    st.streaming = true
    st.last_activity = vim.uv.hrtime()
  end -- start keeps the initial label; steer_queued keeps the current one
  progress_draw(bufnr)
end

-- Generic item picker: snacks.nvim's picker (via vim.ui.select-compatible
-- Snacks.picker.select) when present, else plain vim.ui.select. Keeps the
-- model/effort pickers below tiny and swappable — redefine M.pick (or just
-- reassign vim.ui.select yourself) to change the backend everywhere at once.
-- items: list of arbitrary values; opts: { prompt?, format_item? };
-- on_choice(item) is called with the chosen item, or nil if cancelled.
function M.pick(items, opts, on_choice)
  opts = opts or {}
  local ok_snacks, snacks = pcall(require, "snacks")
  local select_fn = (ok_snacks and type(snacks) == "table" and snacks.picker
    and snacks.picker.select) or vim.ui.select
  select_fn(items, {
    prompt = opts.prompt,
    format_item = opts.format_item,
  }, function(item)
    on_choice(item)
  end)
end

--- Merge live-discovered models over the active provider's static model list.
--- The static list wins on hand-curated labels (the user picked that wording); live
--- discovery is authoritative for which models EXIST and their thinking tag
--- (fetched from the API's own capabilities). Order: configured entries first,
--- in their configured order, then any live-only models appended. A live entry
--- with no static counterpart brings its API display_name as the label.
--- server_context = true lets a live `context` replace a stored one (llama.cpp,
--- whose window is the server's current -c rather than a fixed model fact).
--- A live supported_reasoning_levels always replaces a stored one, including
--- one set in setup{}: the Codex catalog is the record of what levels a model
--- accepts.
local function merge_models(static_list, live_list, server_context)
  static_list = type(static_list) == "table" and static_list or {}
  local by_id, order = {}, {}
  local function norm(m)
    return type(m) == "table" and m or { id = m }
  end
  local function copy_model(m)
    local out = {}
    for k, v in pairs(m) do out[k] = v end
    return out
  end
  for _, m in ipairs(static_list) do
    m = norm(m)
    if type(m.id) == "string" and not by_id[m.id] then
      by_id[m.id] = copy_model(m)
      order[#order + 1] = m.id
    elseif type(m.id) == "string" and require("straps.image_capabilities").denied(m) then
      local entry = by_id[m.id]
      entry.capabilities = vim.tbl_extend("force", entry.capabilities or {}, { image_input = false })
    end
  end
  for _, m in ipairs(live_list or {}) do
    if type(m) == "table" and type(m.id) == "string" then
      local existing = by_id[m.id]
      if existing then
        existing.label = existing.label or m.label
        if existing.thinking == nil then existing.thinking = m.thinking end
        local replaceable = existing.context == nil or server_context or existing.context == existing.default_context
        if replaceable and m.context ~= nil then
          existing.context, existing.default_context = m.context, m.context
        end
        if existing.max_output == nil then existing.max_output = m.max_output end
        if existing.reasoning == nil then existing.reasoning = m.reasoning end
        if m.supported_reasoning_levels ~= nil then existing.supported_reasoning_levels = m.supported_reasoning_levels end
      else
        by_id[m.id] = copy_model(m)
        by_id[m.id].default_context = m.context
        order[#order + 1] = m.id
      end
    end
  end
  local out = {}
  for _, id in ipairs(order) do
    out[#out + 1] = by_id[id]
  end
  return out
end
M._merge_models = merge_models -- exposed for tests

-- Effective provider for a target (provider.resolve_provider): the name, which
-- may be unknown, or nil plus the error when the provider pref file cannot be
-- read.
effective_provider = function(straps, bufnr)
  local name, _, err = require("straps.provider").resolve_provider(bufnr, straps.config)
  return name, err
end

local function session_target_buf()
  return M.resolve_session()
end

--- Effective model for a target: provider.resolve_model, the rule fn.provider sends
--- by; nil for an unknown provider. `provider` is the target's provider when
--- the caller already resolved it.
local function effective_model(straps, bufnr, provider)
  provider = provider or effective_provider(straps, bufnr)
  return require("straps.provider").resolve_model(provider, bufnr, straps.config)
end

--- Effective effort for a target (per-buffer override else global config).
local function effective_effort(straps, bufnr)
  if bufnr then
    local e = vim.b[bufnr].straps_effort
    if e and e ~= "" then return e end
  end
  return straps.config.effort
end

--- Everything a status component could want about a session buffer, with the
--- per-buffer-override -> global-config fallback chain ALREADY RESOLVED, so a
--- caller never has to reimplement it from the raw vim.b vars.
---
--- Returns nil when `bufnr` (default: the current buffer) is not a valid
--- session buffer, so a component can early-out with "". Fields:
---   bufnr        the buffer this describes
---   provider     a registered provider, or the unknown name a
---                source holds (fn.provider raises on it)
---   model        effective model id; "?" when unset or the provider is unknown
---   model_label  its config label if listed, else the raw id, or
---                "unknown provider <name>", or the pref read error (never nil)
---   error        the provider or model pref read error, or nil
---   effort       effective effort name ("off" when unset)
---   overridden   true when provider/model/effort DIVERGE from global config
---   status       "running" | "idle"
---   parent       parent session bufnr for a subagent, else nil
---   usage        last turn's token usage table, or nil when none yet
---   context_used billed input tokens = the current context fill (0 with no usage)
---   context      resolved context window, or nil when unknown (always nil
---                for an unknown provider)
---   context_pct  rounded percent of `context` used, nil when context is unknown
---   cache_pct    rounded cache hit rate, nil when caching did nothing
---
--- Percentages are pre-rounded integers so every consumer renders the same
--- number a "%d" format would otherwise truncate differently.
function M.session_info(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  -- An external consumer (a lualine component caching a bufnr, a tabline over
  -- a closed tab) can easily hand us a dead buffer; vim.b on one THROWS, and a
  -- statusline expression that errors gets the option reset. Guard once here
  -- instead of pcall-wrapping every read below.
  if not vim.api.nvim_buf_is_valid(bufnr) or vim.b[bufnr].straps_session ~= true then
    return nil
  end
  local ok, straps = pcall(require, "straps")
  if not ok or type(straps) ~= "table" or type(straps.config) ~= "table" then
    return nil
  end
  local cfg = straps.config

  local provider, pref_err = effective_provider(straps, bufnr)
  -- effective_model can return nil (an unset model key, e.g. llamacpp_model,
  -- an unknown provider, or an unreadable model pref); the raw-id label
  -- fallback and the "?" placeholders keep every string field non-nil. A pref
  -- read error replaces the label and is also returned as `error`.
  local model_value, model_err = effective_model(straps, bufnr, provider)
  local model = model_value or "?"
  local effort = effective_effort(straps, bufnr) or "off"
  local entry = require("straps.provider").model_entry(provider, model, cfg)
  local label = (entry and type(entry.label) == "string" and entry.label ~= "") and entry.label or model
  local known = require("straps.provider").is_provider(provider)
  local err = pref_err or model_err
  if err then
    label = err
  elseif not known then
    label = "unknown provider " .. tostring(provider)
  end
  provider = provider or "?"

  -- Divergence, not mere presence of an override: a per-buffer value equal to
  -- the global default is not a divergence and gets no marker.
  local global = { config = cfg }
  local global_provider = effective_provider(global, nil)
  local overridden = provider ~= global_provider
    or model ~= (effective_model(global, nil, global_provider) or "?")
    or effort ~= (effective_effort(global, nil) or "off")

  local info = {
    bufnr = bufnr,
    provider = provider,
    model = model,
    model_label = label,
    error = err,
    effort = effort,
    overridden = overridden,
    status = vim.b[bufnr].straps_status or "idle",
    save_error = vim.b[bufnr].straps_save_error,
    parent = nil,
    usage = nil,
    context_used = 0,
    context = known and (tonumber(entry and entry.context)
      or (require("straps.provider").provider_slot(provider).server_context ~= true and tonumber(cfg.context_window)))
      or nil,
    context_pct = nil,
    cache_pct = nil,
  }

  local parent = vim.b[bufnr].straps_parent
  if type(parent) == "number" and vim.api.nvim_buf_is_valid(parent) then
    info.parent = parent
  end

  -- Usage only counts once a response has reported a billed input side; the
  -- context axis is input_billed (fresh input + both cache tiers), not `input`.
  local u = vim.b[bufnr].straps_usage
  if type(u) == "table" and (tonumber(u.input_billed) or 0) > 0 then
    info.usage = u
    info.context_used = tonumber(u.input_billed)
    if info.context and info.context > 0 then
      info.context_pct = math.floor((info.context_used / info.context) * 100 + 0.5)
    end
    local cached = tonumber(u.cache_read) or 0
    if cached > 0 then
      info.cache_pct = math.floor((cached / info.context_used) * 100 + 0.5)
    end
  end

  return info
end
-- Config keys a global pick set only because its pref write failed. The next
-- global pick of that key retries the write instead of treating the key as set
-- by setup{} or at runtime.
local unpersisted_picks = {}
local open_model_picker

function M.pick_model(opts)
  opts = opts or {}
  local ok, straps = pcall(require, "straps")
  if not ok or type(straps) ~= "table" then
    return notify_err("straps: config not available (call require('straps').setup() first)")
  end
  local target = nil
  if not opts.provider then target = session_target_buf() end
  local provider = opts.provider or effective_provider(straps, target)
  if not require("straps.provider").is_provider(provider) then
    return notify_err("straps: unknown provider " .. tostring(provider)
      .. "; run :StrapsProvider to pick one of: "
      .. table.concat(require("straps.provider").provider_names(), ", "))
  end
  local slot = require("straps.provider").provider_slot(provider)
  local settled = false
  local function open(live, err)
    if settled or (target and not vim.api.nvim_buf_is_valid(target)) then
      return
    end
    settled = true
    open_model_picker(straps, target, provider, slot, live, err, opts.on_picked)
  end
  if slot.cli then return open() end
  local res = vim.F.pack_len(pcall(require("straps.registry").try_call, "fn.list_models", provider, open))
  if not res[1] then
    return open(nil, res[2])
  end
  if res.n > 1 then
    return open(res[2], res[3])
  end
  if not settled then
    vim.notify("straps: fetching " .. provider .. " models…", vim.log.levels.INFO)
  end
end

open_model_picker = function(straps, target, provider, slot, live, err, on_picked)
  local models_key = slot.models_key
  local static_list = type(straps.config[models_key]) == "table" and straps.config[models_key] or {}
  if type(live) ~= "table" then
    if err then
      vim.notify("straps: live model discovery failed (" .. tostring(err)
        .. "); showing config." .. models_key, vim.log.levels.WARN)
    end
    live = nil
  end
  local models = merge_models(static_list, live, slot.server_context)
  if #models == 0 then
    if slot.cli then return notify_err("straps: config." .. models_key .. " is empty") end
    return notify_err("straps: no models available (config." .. models_key .. " empty and discovery failed)")
  end

  -- Store the merged provider-specific list in config so the provider backends can
  -- look up thinking/reasoning tags and max_output, session_info and
  -- tool.models can read context windows, and repeat pickers are instant
  -- offline.
  straps.config[models_key] = models

  local current_model = effective_model(straps, target, provider)
  M.pick(models, {
    prompt = "straps: select " .. provider .. " model" .. (target and " (this session)" or " (global)"),
    format_item = function(m)
      local id = type(m) == "table" and m.id or m
      local label = type(m) == "table" and m.label or nil
      local current = id == current_model
      return (current and "* " or "  ") .. (label or id)
    end,
  }, function(choice)
    if not choice then
      return
    end
    local id = type(choice) == "table" and choice.id or choice
    if target and vim.api.nvim_buf_is_valid(target) then
      require("straps.state").set_session_pin(target, provider, id, type(choice) == "table" and choice or nil)
      vim.notify("straps: " .. provider .. " model = " .. tostring(id) .. " (this session)", vim.log.levels.INFO)
    else
      -- A config key that is set (setup{} or runtime) wins over the persisted
      -- pick, so the pick goes into config for this Neovim only. Otherwise it
      -- is written to fn.model_pref alone, which every Neovim reads on its
      -- next request; config is set only when that write fails.
      local configured = straps.config[slot.model_key]
      if type(configured) == "string" and configured ~= "" and not unpersisted_picks[slot.model_key] then
        straps.config[slot.model_key] = id
        vim.notify("straps: " .. provider .. " model = " .. tostring(id) .. " (this Neovim only: config."
          .. slot.model_key .. " is set by setup{} or at runtime)", vim.log.levels.INFO)
      else
        local saved, err = require("straps.registry").try_call("fn.model_pref", provider, id,
          type(choice) == "table" and choice or nil)
        if saved then
          if unpersisted_picks[slot.model_key] then
            straps.config[slot.model_key] = nil
            unpersisted_picks[slot.model_key] = nil
          end
          vim.notify("straps: " .. provider .. " model = " .. tostring(id)
            .. " (persisted; sessions that have made a request keep their own)", vim.log.levels.INFO)
        else
          straps.config[slot.model_key] = id
          unpersisted_picks[slot.model_key] = true
          vim.notify("straps: " .. provider .. " model = " .. tostring(id) .. " (this Neovim only; not persisted: "
            .. tostring(err) .. ")", vim.log.levels.WARN)
        end
      end
    end
    M.redraw_status(true)
    if on_picked then on_picked(id) end
  end)
end

function M.pick_effort()
  local ok, straps = pcall(require, "straps")
  if not ok or type(straps) ~= "table" then
    return notify_err("straps: config not available (call require('straps').setup() first)")
  end
  local efforts = straps.config.efforts
  if type(efforts) ~= "table" or #efforts == 0 then
    return notify_err("straps: config.efforts is empty")
  end
  local target = session_target_buf()
  local current_effort = effective_effort(straps, target)
  M.pick(efforts, {
    prompt = target and "straps: select effort (this session)" or "straps: select effort (global)",
    format_item = function(e)
      local current = e.name == current_effort
      local bits = {}
      if e.level then
        bits[#bits + 1] = "level=" .. e.level
      end
      if type(e.budget_tokens) == "number" and e.budget_tokens > 0 then
        bits[#bits + 1] = "budget_tokens=" .. e.budget_tokens
      end
      local suffix = #bits > 0 and (" (" .. table.concat(bits, ", ") .. ")") or ""
      return (current and "* " or "  ") .. tostring(e.name) .. suffix
    end,
  }, function(choice)
    if not choice then
      return
    end
    if target and vim.api.nvim_buf_is_valid(target) then
      vim.b[target].straps_effort = choice.name
      vim.notify("straps: effort = " .. tostring(choice.name) .. " (this session)", vim.log.levels.INFO)
    else
      straps.config.effort = choice.name
      vim.notify("straps: effort = " .. tostring(choice.name), vim.log.levels.INFO)
    end
    M.redraw_status(true)
  end)
end

function M.set_provider(name, opts)
  local straps = require("straps")
  local providers = require("straps.provider")
  if not providers.is_provider(name) then return notify_err("straps: " .. providers.unknown_provider_error(name)) end
  -- Same rule as a global model pick: a config.provider that is set
  -- (setup{} or runtime) wins, so the pick goes into config for this
  -- Neovim only; otherwise only the pref file is written, which every
  -- Neovim reads, and config is set only when that write fails.
  local configured = straps.config.provider
  if type(configured) == "string" and configured ~= "" and not unpersisted_picks.provider then
    straps.config.provider = name
    vim.notify("straps: provider = " .. name
      .. " (this Neovim only: config.provider is set by setup{} or at runtime)", vim.log.levels.INFO)
    return M.redraw_status(true)
  end
  local _, err = require("straps.registry").try_call("fn.provider_pref", name)
  if err then
    straps.config.provider = name
    unpersisted_picks.provider = true
    vim.notify("straps: provider = " .. name
      .. " (this Neovim only — could not persist: " .. tostring(err) .. ")",
      vim.log.levels.WARN)
  else
    if unpersisted_picks.provider then
      straps.config.provider = nil
      unpersisted_picks.provider = nil
    end
    if not (opts and opts.quiet) then
      vim.notify("straps: provider = " .. name .. " (persisted; sessions that have made a request keep their own);"
        .. " run :StrapsModel to pick the global " .. name .. " model", vim.log.levels.INFO)
    end
  end
  M.redraw_status(true)
end

function M.pick_provider()
  local ok, straps = pcall(require, "straps")
  if not ok or type(straps) ~= "table" then
    return notify_err("straps: config not available (call require('straps').setup() first)")
  end
  local names = require("straps.provider").provider_names()
  local target = session_target_buf()
  local current = effective_provider(straps, target)
  M.pick(names, {
    prompt = target and "straps: select provider (this session)" or "straps: select provider (global, persisted)",
    format_item = function(p)
      return (p == current and "* " or "  ") .. p
    end,
  }, function(choice)
    if not choice then
      return
    end
    if target and vim.api.nvim_buf_is_valid(target) then
      local providers = require("straps.provider")
      local model = providers.resolve_model(choice, target, straps.config)
      require("straps.state").set_session_pin(target, choice, model, providers.model_entry(choice, model, straps.config))
      vim.notify("straps: provider = " .. choice .. " (this session); run :StrapsModel to pick this session's "
        .. choice .. " model", vim.log.levels.INFO)
      M.redraw_status(true)
    else
      M.set_provider(choice)
    end
  end)
end

-- Removes the last command-line history entry when it contains "StrapsLog".
-- A typed :StrapsLogin / :StrapsLogout line is that entry and can carry a
-- key or an authorization code. A call from a mapping or from Lua adds no
-- entry, so it can remove an earlier line that contains "StrapsLog". The `:`
-- register keeps the typed line until the next command line; Lua cannot
-- clear it.
local function scrub_history()
  local last = vim.fn.histget(":", -1)
  if last:find("StrapsLog", 1, true) then pcall(vim.fn.histdel, ":", -1) end
end

-- The provider :StrapsLogin / :StrapsLogout act on: `name`, else the current
-- buffer's provider (provider.resolve_provider). nil after reporting an
-- unknown name or an unreadable provider pref. An unknown name is not echoed:
-- it may be a key typed in the wrong place.
local function auth_provider(name, cmd)
  local providers = require("straps.provider")
  if name == nil or name == "" then
    local resolved, _, pref_err = providers.resolve_provider(vim.api.nvim_get_current_buf(), require("straps").config)
    if pref_err then
      notify_err("straps: " .. cmd .. ": " .. pref_err)
      return nil
    end
    name = resolved
  end
  if not providers.is_provider(name) then
    notify_err("straps: " .. cmd .. ": unknown provider (expected one of: "
      .. table.concat(providers.key_provider_names(), ", ") .. ")")
    return nil
  end
  if providers.provider_slot(name).cli then
    notify_err("straps: " .. cmd .. ": manage claudecode credentials in Claude Code")
    return nil
  end
  return name
end

-- Reports and returns false when an entry login or logout needs is missing:
-- `layer` (the config.layers flag that registers every entry in names) is
-- off, or setup() has not run.
local function require_entries(names, layer)
  local registry = require("straps.registry")
  local layers = (require("straps").config or {}).layers or {}
  for _, name in ipairs(names) do
    if not registry.get(name) then
      if layer and layers[layer] == false then
        notify_err("straps: the " .. layer .. " layer is disabled (setup{ layers = { " .. layer .. " = false } })")
      else
        notify_err("straps: " .. name .. " is not registered (setup() has not run)")
      end
      return false
    end
  end
  return true
end

local function strip_prefix(msg)
  return "straps: " .. (tostring(msg):gsub("^straps: ", ""))
end

local function openai_logins_logout(done)
  local registry = require("straps.registry")
  local oauth = require("straps.oauth")
  oauth.close_listener("pending_login")
  oauth.close_listener("pending_codex_login")
  local steps = { { "fn.openai_oauth_logout", "ChatGPT" } }
  if registry.get("fn.openai_codex_logout") then steps[#steps + 1] = { "fn.openai_codex_logout", "Codex" } end
  local errs, said, deleted = {}, {}, false
  local i = 0
  local function step()
    i = i + 1
    local s = steps[i]
    if not s then return done(errs, said, deleted) end
    local called = false
    local ok, err = pcall(registry.call, s[1], function(lerr, what)
      if called then return end
      called = true
      if lerr then
        errs[#errs + 1] = "signing out of the " .. s[2] .. " login failed (" .. (tostring(lerr):gsub("^straps: ", "")) .. ")"
      elseif what == "deleted" then
        deleted = true
        said[#said + 1] = s[2] == "ChatGPT" and "signed out of ChatGPT" or "signed out of the Codex login"
      elseif what == "cancelled" then
        said[#said + 1] = "pending " .. s[2] .. " login cancelled"
      end
      step()
    end)
    if not ok and not called then
      called = true
      errs[#errs + 1] = "signing out of the " .. s[2] .. " login failed (" .. (tostring(err):gsub("^straps: ", "")) .. ")"
      step()
    end
  end
  step()
end

--- :StrapsLogin [provider [key]] — store a credential for a provider
--- (default: the current buffer's). anthropic and llamacpp store an API key,
--- with or without `key`. openai signs in with ChatGPT (:StrapsLogin openai),
--- signs in the way the Codex CLI does (:StrapsLogin openai codex), and either
--- login completes when the browser's redirect reaches the loopback listener on
--- port 1455, or with :StrapsLogin openai <redirect-url>, routed by the URL's
--- origin; with `key` it stores an API key. A key is read with inputsecret and
--- never taken as an argument. OpenAI keeps one stored credential: each of the
--- API key, the ChatGPT login and the Codex login replaces the other two.
function M.login(fargs, opts)
  local on_stored = opts and opts.on_stored
  local providers = require("straps.provider")
  local key_form = #fargs == 2 and fargs[2] == "key" and providers.is_provider(fargs[1])
  local codex_form = #fargs == 2 and fargs[1] == "openai" and fargs[2] == "codex"
  if (#fargs >= 2 and not key_form and not codex_form) or (fargs[1] and not providers.is_provider(fargs[1])) then
    scrub_history()
  end
  local name = auth_provider(fargs[1], ":StrapsLogin")
  if not name then return end
  local registry = require("straps.registry")
  local oauth = require("straps.oauth")
  if name == "openai" and fargs[2] ~= "key" then
    local url = not codex_form and fargs[2] or nil
    if #fargs > 2 or (url and not url:match("^https?://")) then
      return notify_err("straps: usage: :StrapsLogin openai [codex | redirect-url | key]")
    end
    local codex = codex_form or (url ~= nil and oauth.callback_origin(url) == oauth.CODEX_REDIRECT_ORIGIN)
    local login_fn = codex and "fn.openai_codex_login" or "fn.openai_oauth_login"
    if not require_entries({ login_fn }, "openai") then return end
    local ok, res, opened, listen_err = pcall(registry.call, login_fn, url and { callback_url = url } or {})
    if not ok then
      return notify_err(strip_prefix(res))
    end
    local pending = not url and oauth[codex and "pending_codex_login" or "pending_login"]
    if pending then pending.on_stored = on_stored end
    if not url and not listen_err and not oauth.listening(codex and "pending_codex_login" or "pending_login") then
      listen_err = login_fn .. " started no listener"
    end
    if url then
      vim.notify(oauth.exchanging_notice(codex and "Codex" or "ChatGPT"), vim.log.levels.INFO)
    else
      local paste = "copy that page's full URL from the address bar and run :StrapsLogin openai <url>"
      local how
      if listen_err then
        how = ". Straps could not listen on port " .. oauth.REDIRECT_PORT .. " (" .. listen_err .. "), so after sign-in"
          .. " the browser either fails to load " .. (codex and oauth.CODEX_REDIRECT_ORIGIN or oauth.REDIRECT_ORIGIN)
          .. " or shows another program's page; " .. paste
          .. ". If a Codex CLI login is running, it holds port " .. oauth.REDIRECT_PORT .. " and takes the code first;"
          .. " stop it and sign in again"
      else
        how = ". Straps listens on port " .. oauth.REDIRECT_PORT .. " for the redirect and finishes the login;"
          .. " if the page after sign-in fails to load or belongs to another program, " .. paste
      end
      vim.notify("straps: " .. (opened and "sign in at the page that opened (URL below)" or "open this URL and sign in")
        .. how .. "\n" .. tostring(res), vim.log.levels.INFO)
    end
    return
  end
  if #fargs > 1 and not key_form then
    return notify_err("straps: usage: :StrapsLogin " .. name .. (name == "openai" and " [codex | redirect-url | key]" or " [key]")
      .. " (the key is asked for; do not pass it)")
  end
  if not require_entries({ "fn.api_key_store" }) then return end
  if name == "openai" and not require_entries({ "fn.openai_oauth_logout", "fn.openai_codex_logout" }, "openai") then return end
  -- A provider console cannot show a key again, so say when this key
  -- replaces a stored one.
  local ok_old, old = pcall(registry.call, "fn.api_key_store", name)
  local replaces = (not ok_old or old) and " (replaces the stored key)" or ""
  local key = vim.trim(require("straps.attention").prompt(nil, "auth", vim.fn.inputsecret,
    "straps: " .. name .. " API key" .. replaces .. ": ") or "")
  if key == "" then return vim.notify("straps: login cancelled", vim.log.levels.INFO) end
  -- Store (and so validate) the key before touching the ChatGPT login, so a
  -- rejected key leaves every existing credential in place.
  local ok_key, saved, path = pcall(registry.call, "fn.api_key_store", name, key)
  if not ok_key then return notify_err(strip_prefix(saved)) end
  local done = "straps: saved the " .. name .. " API key" .. (path and (" to " .. path) or "")
  local set = {}
  for _, var in ipairs(providers.provider_slot(name).key_env) do
    if vim.trim(vim.env[var] or "") ~= "" then set[#set + 1] = "$" .. var end
  end
  if #set > 0 then
    done = done .. "; the default " .. providers.provider_slot(name).key_fn .. " reads it before " .. table.concat(set, " and ")
  end
  local function stored()
    providers.run_on_stored(on_stored)
    providers.credentials_changed(name, "stored", "key")
  end
  if name ~= "openai" then
    vim.notify(done, vim.log.levels.INFO)
    return stored()
  end
  -- A stored ChatGPT or Codex login wins over the key, so sign out of both
  -- (under each login's lock, cancelling a pending login whose completion
  -- would delete the key).
  openai_logins_logout(function(errs, said)
    if #errs > 0 then
      stored()
      return notify_err(done .. (#said > 0 and ("; " .. table.concat(said, "; ")) or "")
        .. ", but signing out failed (" .. table.concat(errs, "; ")
        .. "); that login still takes precedence. Run :StrapsLogout openai, then :StrapsLogin openai key.")
    end
    vim.notify(done .. (#said > 0 and ("; " .. table.concat(said, "; ")) or ""), vim.log.levels.INFO)
    stored()
  end)
end

--- :StrapsLogout [provider] — delete the provider's stored key (and, for
--- openai, the ChatGPT and Codex logins and any pending login), then name any
--- variable the default key fn would still read. Without a provider argument
--- it asks first, since a provider console cannot show an API key again.
function M.logout(fargs)
  local providers = require("straps.provider")
  if #fargs > 1 or (fargs[1] and not providers.is_provider(fargs[1])) then scrub_history() end
  if #fargs > 1 then return notify_err("straps: usage: :StrapsLogout [provider]") end
  local name = auth_provider(fargs[1], ":StrapsLogout")
  if not name then return end
  if not require_entries({ "fn.api_key_store" }) then return end
  if not fargs[1] and require("straps.attention").prompt(nil, "permission", vim.fn.confirm,
    "straps: delete the stored " .. name .. " credentials?", "&Yes\n&No", 2) ~= 1 then
    return vim.notify("straps: logout cancelled", vim.log.levels.INFO)
  end
  local registry = require("straps.registry")
  local slot = providers.provider_slot(name)
  local said, failed, deleted = {}, false, false
  local ok_key, removed, path = pcall(registry.call, "fn.api_key_store", name, false)
  if not ok_key then
    failed = true
    notify_err(strip_prefix(removed))
  elseif removed == true then
    deleted = true
    said[#said + 1] = "deleted " .. (path or ("the stored " .. name .. " API key"))
  end
  local function finish()
    if #said == 0 and not failed then said[1] = "no stored " .. name .. " credential" end
    local set = {}
    for _, var in ipairs(slot.key_env) do
      if vim.trim(vim.env[var] or "") ~= "" then set[#set + 1] = "$" .. var end
    end
    if #set == 1 then
      said[#said + 1] = set[1] .. " is still set (the default " .. slot.key_fn .. " reads it)"
    elseif #set > 1 then
      said[#said + 1] = table.concat(set, " and ") .. " are still set (the default " .. slot.key_fn
        .. " reads the first one set, in that order)"
    end
    if #said > 0 then vim.notify("straps: " .. table.concat(said, "; "), vim.log.levels.INFO) end
    if deleted then providers.credentials_changed(name, "deleted") end
  end
  if name ~= "openai" then return finish() end
  if not registry.get("fn.openai_oauth_logout") then
    -- The openai layer is off, so the login entries are not registered; say
    -- what stays on disk instead of claiming nothing is stored.
    local oauth = require("straps.oauth")
    local dir = oauth.config_dir()
    for _, f in ipairs({ { oauth.LOGIN_FILE, "ChatGPT" }, { oauth.CODEX_LOGIN_FILE, "Codex" } }) do
      local login = dir and (dir .. "/" .. f[1])
      if login and vim.uv.fs_stat(login) then
        said[#said + 1] = "the " .. f[2] .. " login at " .. login .. " was not removed (the openai layer is off)"
      end
    end
    return finish()
  end
  openai_logins_logout(function(errs, done_said, login_deleted)
    deleted = deleted or login_deleted
    for _, e in ipairs(errs) do
      failed = true
      notify_err("straps: " .. e)
    end
    for i = #done_said, 1, -1 do table.insert(said, 1, done_said[i]) end
    finish()
  end)
end

function M.auto(arg)
  local buf = M.require_session(vim.api.nvim_get_current_buf())
  if not buf then
    return
  end
  local registry = require("straps.registry")

  local function grants_list()
    local cats = {}
    for k in pairs(registry.granted(buf)) do
      local c = type(k) == "string" and k:match("^cap:(.*)$") or nil
      if c then cats[#cats + 1] = c end
    end
    table.sort(cats)
    return #cats > 0 and table.concat(cats, ", ") or nil
  end

  local function report()
    vim.notify("straps: auto grants: " .. (grants_list() or "none"), vim.log.levels.INFO)
  end

  arg = arg or ""
  if arg == "" then
    local ok_picker, pick = pcall(function()
      local snacks = require("snacks")
      if type(snacks) == "table" and type(snacks.picker) == "table" then return snacks.picker.pick end
    end)
    if not ok_picker or type(pick) ~= "function" then
      return report()
    end
    local items, preselected, allowed = {}, {}, {}
    local granted = registry.granted(buf)
    for _, category in ipairs(M.grantable_categories()) do
      local item = { text = category }
      items[#items + 1] = item
      allowed[category] = true
      if granted["cap:" .. category] then preselected[#preselected + 1] = item end
    end
    local finished, confirming = false, false
    local function fail(picker, err)
      if finished then return end
      finished = true
      if picker and type(picker.close) == "function" then pcall(picker.close, picker) end
      notify_err("straps: auto picker: " .. tostring(err))
      report()
    end
    local function check_picker(picker)
      assert(type(picker.selected) == "function" and type(picker.close) == "function"
        and picker.list and type(picker.list.set_selected) == "function", "multi-select unavailable")
    end
    local ok, err = pcall(pick, {
      source = "straps auto",
      title = "straps: auto grants (Tab toggles, Enter applies, Esc cancels)",
      items = items,
      format = "text",
      layout = { preset = "select" },
      on_show = function(picker)
        if finished then return end
        local shown, show_err = pcall(function()
          check_picker(picker)
          picker.list:set_selected(preselected)
        end)
        if not shown then fail(picker, show_err) end
      end,
      on_close = function()
        if not confirming then finished = true end
      end,
      confirm = function(picker)
        if finished or confirming then return end
        confirming = true
        local confirmed, confirm_err = pcall(function()
          check_picker(picker)
          assert(vim.api.nvim_buf_is_valid(buf) and vim.b[buf].straps_session, "session no longer exists")
          local selected = picker:selected()
          local tokens = {}
          for _, item in ipairs(selected) do
            assert(allowed[item.text], "unknown auto category " .. tostring(item.text))
            tokens[#tokens + 1] = item.text
          end
          picker:close()
          for _, category in ipairs(tokens) do registry.grant(buf, "cap:" .. category) end
          registry.clear_grants(buf, "cap:")
          for _, category in ipairs(tokens) do registry.grant(buf, "cap:" .. category) end
          finished = true
          report()
        end)
        if not confirmed then fail(picker, confirm_err) end
      end,
    })
    if not ok then fail(nil, err) end
    return
  end

  if arg == "off" then
    local cleared = grants_list()
    registry.clear_grants(buf, "cap:")
    return vim.notify("straps: auto grants cleared: " .. (cleared or "none"), vim.log.levels.INFO)
  end

  local tokens = {}
  for tok in arg:gmatch("[^%s,]+") do
    if tok == "all" then
      vim.list_extend(tokens, M.grantable_categories())
    else
      tokens[#tokens + 1] = tok
    end
  end
  local verr = validate_categories(tokens)
  if verr then
    return notify_err("straps: " .. verr)
  end
  local ok, err = pcall(function()
    for _, tok in ipairs(tokens) do registry.grant(buf, "cap:" .. tok) end
  end)
  if not ok then return notify_err("straps: " .. tostring(err)) end
  vim.notify("straps: auto grants: " .. (grants_list() or "none"), vim.log.levels.INFO)
end

function M.foldexpr(lnum)
  if vim.fn.win_gettype() == "autocmd" then return 0 end
  local bufnr = vim.api.nvim_get_current_buf()
  local tail = require("straps.state").transcript_end(bufnr)
  if lnum > tail then return 0 end
  local kind = vim.fn.getline(lnum):match("^%%%%%[straps:([%w_]+)%]%%%%")
  if kind == "tool_use" or kind == "system" then
    return ">1"
  elseif kind == "tool_result" then
    return "1"
  elseif kind == "user" then
    local last = lnum
    for line = lnum + 1, tail do
      local text = vim.fn.getline(line)
      if text:match("^%%%%%[straps:[%w_]+%]%%%%") then break end
      last = line
      if not text:match("^%s*$") then break end
    end
    local blk = { kind = kind, marker_lnum = lnum, first_lnum = lnum + 1, last_lnum = last }
    return role_for(bufnr, blk).hl == "StrapsRoleNotice" and ">1" or 0
  elseif kind then
    return is_handoff(bufnr, lnum) and ">1" or 0
  end
  return "="
end

local function step_to(marks, dir, count)
  local cur = vim.api.nvim_win_get_cursor(0)[1]
  local target
  for _ = 1, math.max(1, count or 1) do
    local from = target or cur
    local found
    if dir > 0 then
      for _, m in ipairs(marks) do
        if m > from then
          found = m
          break
        end
      end
    else
      for i = #marks, 1, -1 do
        if marks[i] < from then
          found = marks[i]
          break
        end
      end
    end
    if not found then
      break
    end
    target = found
  end
  if not target then
    return false
  end
  vim.cmd("normal! m'") -- jumplist entry, so ctrl-o returns
  vim.api.nvim_win_set_cursor(0, { target, 0 })
  pcall(vim.cmd, "normal! zv")
  return true
end

--- Jump to the count'th next (dir=1) or previous (dir=-1) conversation turn
--- marker — the `]]` / `[[` motions on a session buffer. Lands on the marker
--- line (rendered as the role rule), opening just enough folds to see it, and
--- pushes the jumplist so ctrl-o comes back. Returns true when it moved.
function M.goto_turn(dir, count)
  local marks = {}
  for _, b in ipairs(require("straps.state").list_blocks(vim.api.nvim_get_current_buf())) do
    if TURN_KIND[b.kind] then
      marks[#marks + 1] = b.marker_lnum
    end
  end
  return step_to(marks, dir, count)
end

function M.goto_turn_end(dir, count)
  local bufnr = vim.api.nvim_get_current_buf()
  local marks = {}
  for _, b in ipairs(require("straps.state").list_blocks(bufnr)) do
    if TURN_KIND[b.kind] then
      local last = b.marker_lnum
      local lines = vim.api.nvim_buf_get_lines(bufnr, b.first_lnum - 1, math.max(b.last_lnum, b.first_lnum - 1), false)
      for i = #lines, 1, -1 do
        if vim.trim(lines[i]) ~= "" and not (b.kind == "assistant" and require("straps.evidence").is_declaration(lines[i])) then
          last = b.first_lnum + i - 1
          break
        end
      end
      marks[#marks + 1] = last
    end
  end
  return step_to(marks, dir, count)
end

--- Outline the transcript: load every conversation turn into this session's
--- findings list as `<role>  <headline>`, so a long session is navigable by
--- what was said (:lnext/:cnext, or <CR> in the list window to jump). Bound to
--- `gO` on a session buffer — the stock outline key in :help/man buffers.
--- Returns the number of turns listed.
function M.outline(bufnr)
  bufnr = (bufnr and bufnr ~= 0) and bufnr or vim.api.nvim_get_current_buf()
  local name = vim.api.nvim_buf_get_name(bufnr)
  local blocks = require("straps.state").list_blocks(bufnr)
  local items = {}
  local width = 6
  for i, b in ipairs(blocks) do
    if TURN_KIND[b.kind] then
      local _, tools = turn_extent(blocks, i)
      local head = block_headline(bufnr, b, 90)
      local suffix = tools > 0 and ("  · %d tool%s"):format(tools, tools == 1 and "" or "s") or ""
      local label = role_for(bufnr, b).label
      width = math.max(width, #label)
      items[#items + 1] = {
        bufnr = (name == "") and bufnr or nil,
        filename = (name ~= "") and name or nil,
        lnum = b.marker_lnum,
        col = 1,
        label = label,
        text = head .. suffix,
      }
    end
  end
  for _, it in ipairs(items) do
    it.text = ("%-" .. width .. "s %s"):format(it.label, it.text)
    it.label = nil
  end
  if #items == 0 then
    vim.notify("straps: no turns to outline", vim.log.levels.WARN)
    return 0
  end
  M.set_locations(bufnr, { title = "straps: outline", items = items }, true)
  return #items
end

M.SESSION_KEYS = { "<CR>", "<S-CR>", "gf", "]]", "[[", "][", "[]", "gO", "g?", "gy" }

local function sorted_rows(rows)
  table.sort(rows, function(a, b) return a[1] < b[1] end)
  return rows
end

local COMMAND_GROUPS = { "Session", "Permissions", "Navigation", "Context", "Configuration", "Registry", "Extensions" }
M.COMMAND_GROUP = {
  Straps = "Session", StrapsAsk = "Session", StrapsAttachImage = "Session", StrapsSend = "Session", StrapsSendNow = "Session",
  StrapsAddImage = "Session", StrapsImages = "Session", StrapsRemoveImage = "Session", StrapsClearImages = "Session",
  StrapsPurgeImages = "Session",
  StrapsSteer = "Session", StrapsStop = "Session", StrapsContinue = "Session", StrapsResume = "Session",
  StrapsExport = "Session", StrapsImport = "Session",
  StrapsRename = "Session", StrapsRestoreTranscripts = "Session", StrapsMigrateTranscripts = "Session", StrapsCompact = "Session",
  StrapsAgents = "Session", StrapsEgg = "Session",
  StrapsPermission = "Permissions", StrapsInspect = "Permissions", StrapsAuto = "Permissions",
  StrapsJumpUnread = "Navigation", StrapsOutline = "Navigation", StrapsSearch = "Navigation",
  StrapsContextPreview = "Context", StrapsContextApply = "Context", StrapsContextPin = "Context",
  StrapsContextUnpin = "Context",
  StrapsProvider = "Configuration", StrapsModel = "Configuration", StrapsEffort = "Configuration",
  StrapsLogin = "Configuration", StrapsLogout = "Configuration",
  StrapsRegistry = "Registry", StrapsEdit = "Registry", StrapsPromote = "Registry", StrapsEval = "Registry", StrapsHelp = "Registry",
}
local COMMAND_GROUP = M.COMMAND_GROUP
local CONTEXT_COMMANDS = { "StrapsContextPreview", "StrapsContextApply", "StrapsContextPin", "StrapsContextUnpin" }

function M.key_reference(bufnr)
  local keys, seen = {}, {}
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(bufnr, "n")) do
    local desc = map.desc
    if type(desc) == "string" and vim.startswith(desc, "straps:") and desc ~= require("straps.questions").KEY_DESC
      and not seen[map.lhs] then
      seen[map.lhs] = true
      keys[#keys + 1] = { map.lhs, vim.trim(desc:sub(#"straps:" + 1)) }
    end
  end
  local hidden = {}
  if not require("straps.context_management").enabled(bufnr) then
    for _, name in ipairs(CONTEXT_COMMANDS) do hidden[name] = true end
  end
  local groups = {}
  for name, cmd in pairs(vim.api.nvim_get_commands({})) do
    if vim.startswith(name, "Straps") and not hidden[name] then
      local group = COMMAND_GROUP[name] or "Extensions"
      local desc = cmd.desc and cmd.desc ~= "" and cmd.desc or cmd.definition or ""
      if vim.startswith(desc, "straps:") then desc = vim.trim(desc:sub(#"straps:" + 1)) end
      groups[group] = groups[group] or {}
      table.insert(groups[group], { ":" .. name, desc })
    end
  end
  local max_width = math.max(20, math.min(vim.o.columns - 4, 100))
  local lines = {}
  local function split_to(text, room)
    local pieces = {}
    while vim.fn.strdisplaywidth(text) > room do
      local n = 1
      while vim.fn.strdisplaywidth(vim.fn.strcharpart(text, 0, n + 1)) <= room do n = n + 1 end
      pieces[#pieces + 1] = vim.fn.strcharpart(text, 0, n)
      text = vim.fn.strcharpart(text, n)
    end
    pieces[#pieces + 1] = text
    return pieces
  end
  local function section(title, rows, width)
    lines[#lines + 1] = title
    for _, row in ipairs(sorted_rows(rows)) do
      local prefix = ("  %s%s  "):format(row[1], (" "):rep(width - vim.fn.strdisplaywidth(row[1])))
      local indent = (" "):rep(vim.fn.strdisplaywidth(prefix))
      if max_width - #indent < 20 then
        for _, piece in ipairs(split_to(vim.fn.strtrans(row[1]), max_width - 2)) do lines[#lines + 1] = "  " .. piece end
        prefix, indent = "    ", "    "
      end
      local room = max_width - #indent
      local current = prefix
      local first = vim.split(row[2], "\n", { plain = true })[1]
      local words = {}
      for word in first:gmatch("%S+") do
        vim.list_extend(words, split_to(word, room))
      end
      for _, word in ipairs(words) do
        if current ~= prefix and current ~= indent
            and vim.fn.strdisplaywidth(current) + 1 + vim.fn.strdisplaywidth(word) > #indent + room then
          lines[#lines + 1] = vim.fn.strtrans(current)
          current = indent .. word
        elseif current == prefix or current == indent then
          current = current .. word
        else
          current = current .. " " .. word
        end
      end
      lines[#lines + 1] = vim.fn.strtrans(current)
    end
  end
  local key_width = 0
  for _, row in ipairs(keys) do key_width = math.max(key_width, vim.fn.strdisplaywidth(row[1])) end
  section("Keys", keys, key_width)
  local command_width = 0
  for _, rows in pairs(groups) do
    for _, row in ipairs(rows) do command_width = math.max(command_width, vim.fn.strdisplaywidth(row[1])) end
  end
  for _, group in ipairs(COMMAND_GROUPS) do
    if groups[group] then
      lines[#lines + 1] = ""
      section(group, groups[group], command_width)
    end
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = "wipe"
  local width = 0
  for _, line in ipairs(lines) do width = math.max(width, vim.fn.strdisplaywidth(line)) end
  width = math.max(1, math.min(width + 1, max_width))
  local height = math.max(1, math.min(#lines, vim.o.lines - 4))
  local ok, win = pcall(vim.api.nvim_open_win, buf, false, {
    relative = "editor",
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = height,
    style = "minimal",
    border = "single",
    title = " straps keys ",
    zindex = 260,
  })
  if not ok then
    vim.notify("straps: cannot open the key reference: " .. tostring(win), vim.log.levels.WARN)
    return
  end
  local function close()
    pcall(vim.api.nvim_win_close, win, true)
  end
  for _, lhs in ipairs({ "q", "<Esc>" }) do
    vim.keymap.set("n", lhs, close, { buffer = buf, nowait = true, desc = "close the key reference" })
  end
  pcall(vim.api.nvim_set_current_win, win)
  return win
end

function M.map_session_keys(bufnr)
  vim.keymap.set("n", "<CR>", function()
    require("straps.steering").send(bufnr)
  end, { buffer = bufnr, desc = "straps: send / steer" })
  vim.keymap.set("n", "<S-CR>", function()
    require("straps.steering").send(bufnr, true)
  end, { buffer = bufnr, desc = "straps: stop and send now" })
  vim.keymap.set("n", "g?", function()
    M.key_reference(bufnr)
  end, { buffer = bufnr, desc = "straps: list session keys and commands" })
  vim.keymap.set("n", "gy", function()
    require("straps.permission_review").review_or_notify(bufnr)
  end, { buffer = bufnr, desc = "straps: review the pending permission request" })
  M.map_file_refs(bufnr)
  M.map_navigation(bufnr)
end

-- Buffer-local navigation for a session transcript: turn motions and the
-- outline. `]]`/`[[` are section motions in vim's own idiom (and unused in a
-- straps buffer); `gO` is the outline key :help and man.vim already use.
function M.map_navigation(bufnr)
  local function motion(dir)
    return function()
      M.goto_turn(dir, vim.v.count1)
    end
  end
  vim.keymap.set("n", "]]", motion(1), { buffer = bufnr, desc = "straps: next turn" })
  vim.keymap.set("n", "[[", motion(-1), { buffer = bufnr, desc = "straps: previous turn" })
  vim.keymap.set("n", "][", function()
    M.goto_turn_end(1, vim.v.count1)
  end, { buffer = bufnr, desc = "straps: next turn's last text line" })
  vim.keymap.set("n", "[]", function()
    M.goto_turn_end(-1, vim.v.count1)
  end, { buffer = bufnr, desc = "straps: previous turn's last text line" })
  vim.keymap.set("n", "gO", function()
    M.outline(bufnr)
  end, { buffer = bufnr, desc = "straps: outline the transcript" })
end

local fold_lifecycle = false
local fold_expr = "v:lua.require'straps.ui'.foldexpr(v:lnum)"
local fold_attached, fold_pending = {}, {}
local fold_snapshots = {}
M._fold_snapshots = fold_snapshots
local MARKER_LINE = "^%%%%%[straps:[%w_]+%]%%%%"
local SYSTEM_MARKER = "%%[straps:system]%%"
local TOOL_RESULT_MARKER = "%%[straps:tool_result]%%"

local function fold_window(win)
  if not vim.api.nvim_win_is_valid(win) then return nil end
  local buf = vim.api.nvim_win_get_buf(win)
  if vim.bo[buf].filetype ~= "straps" or vim.wo[win].foldmethod ~= "expr" or vim.wo[win].foldexpr ~= fold_expr then
    return nil
  end
  local outline = package.loaded["straps.outline"]
  if outline and outline.owns_folds(win, buf) then return nil end
  return buf
end

local function fold_starts(buf)
  local starts = {}
  for l, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if line:match(MARKER_LINE) and vim.fn.foldlevel(l) > 0
      and (l == 1 or vim.fn.foldlevel(l - 1) == 0 or tostring(M.foldexpr(l)):sub(1, 1) == ">") then
      starts[#starts + 1] = l
    end
  end
  return starts
end

function M.save_folds(win)
  pcall(function()
    win = win == 0 and vim.api.nvim_get_current_win() or win
    fold_snapshots[win] = nil
    local buf = fold_window(win)
    if not buf then return end
    local snapshot = { buf = buf, tick = vim.api.nvim_buf_get_changedtick(buf), foldlevel = vim.wo[win].foldlevel, closed = {} }
    vim.api.nvim_win_call(win, function()
      for _, l in ipairs(fold_starts(buf)) do snapshot.closed[l] = vim.fn.foldclosed(l) ~= -1 end
    end)
    fold_snapshots[win] = snapshot
  end)
end

function M.restore_folds(win)
  local snapshot = fold_snapshots[win]
  fold_snapshots[win] = nil
  if not snapshot or not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= snapshot.buf then
    return false
  end
  vim.api.nvim_win_call(win, function()
    vim.wo[win][0].foldlevel = snapshot.foldlevel
    if vim.api.nvim_buf_get_changedtick(snapshot.buf) ~= snapshot.tick then return end
    for l, closed in pairs(snapshot.closed) do
      if (vim.fn.foldclosed(l) ~= -1) ~= closed then
        vim.cmd(("silent! %d%s"):format(l, closed and "foldclose" or "foldopen"))
      end
    end
  end)
  return true
end

local function system_fold()
  return vim.api.nvim_buf_get_lines(0, 0, 1, false)[1] == SYSTEM_MARKER and vim.fn.foldlevel(1) > 0
end

function M.system_fold_states(buf)
  local states = {}
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if fold_window(win) == buf then
      vim.api.nvim_win_call(win, function()
        if system_fold() then states[win] = vim.fn.foldclosed(1) ~= -1 end
      end)
    end
  end
  return states
end

function M.restore_system_folds(buf, states)
  for win, closed in pairs(states) do
    if fold_window(win) == buf then
      vim.api.nvim_win_call(win, function()
        if system_fold() and (vim.fn.foldclosed(1) ~= -1) ~= closed then
          vim.cmd("silent! 1" .. (closed and "foldclose" or "foldopen"))
        end
      end)
    end
  end
end

local function editing_mode(mode)
  return mode:match("^[iR]") ~= nil
end

local editing_window

local function fold_record(buf)
  fold_pending[buf] = fold_pending[buf] or {}
  return fold_pending[buf]
end

local function pending_rows(buf, record)
  local count = vim.api.nvim_buf_line_count(buf)
  if record.whole then return 0, count end
  local function line(row) return vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] end
  local top = math.min(record.first, count - 1)
  local bottom = math.max(count - record.below, top)
  while bottom < count and (not line(bottom):match(MARKER_LINE) or vim.startswith(line(bottom), TOOL_RESULT_MARKER)) do
    bottom = bottom + 1
  end
  return top, math.min(bottom + 1, count)
end

local function update_window_folds(win, top, bottom, reopen_at_cursor)
  if vim.api.nvim_get_mode().mode:match("^[cr]") then return vim._foldupdate(win, top, bottom) end
  vim.api.nvim_win_call(win, function()
    local row, was_open = vim.fn.winline(), vim.fn.foldclosed(".") == -1
    vim._foldupdate(win, top, bottom)
    if reopen_at_cursor and was_open and vim.fn.foldclosed(".") ~= -1 then vim.cmd("normal! zv") end
    local lost = row - vim.fn.winline()
    if lost > 0 then
      local cursor = vim.fn.getcurpos()
      vim.cmd("normal! " .. lost .. vim.keycode("<C-y>"))
      vim.fn.setpos(".", cursor)
    end
  end)
end

function M._update_pending_folds(buf)
  local record = fold_pending[buf]
  if not record then return end
  local top, bottom = pending_rows(buf, record)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if vim.wo[win].foldmethod == "expr" and vim.wo[win].foldexpr == fold_expr then
      update_window_folds(win, top, bottom, win == vim.api.nvim_get_current_win() or win == editing_window)
    end
  end
  if record.states then M.restore_system_folds(buf, record.states) end
  fold_pending[buf] = nil
end

local function restore_columns(cursors)
  for win, cursor in pairs(cursors) do
    local now = vim.api.nvim_win_is_valid(win) and vim.fn.getcurpos(win)
    if now and now[2] == cursor[2] and not vim.deep_equal(now, cursor) then
      vim.api.nvim_win_call(win, function() vim.fn.setpos(".", cursor) end)
    end
  end
end

local function schedule_fold_update(buf)
  local record = fold_record(buf)
  if record.scheduled then return end
  record.scheduled = true
  vim.schedule(function()
    local current = fold_pending[buf]
    if not current then return end
    current.scheduled = nil
    if not editing_mode(vim.api.nvim_get_mode().mode) then return M._update_pending_folds(buf) end
    local cursors = { [vim.api.nvim_get_current_win()] = vim.fn.getcurpos() }
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do cursors[win] = vim.fn.getcurpos(win) end
    local call = ("<Cmd>lua require('straps.ui')._update_pending_folds(%d)<CR>"):format(buf)
    pcall(vim.cmd, "noautocmd normal! " .. vim.keycode(call))
    restore_columns(cursors)
  end)
end

local function attach_fold_updates(bufnr)
  if fold_attached[bufnr] then return end
  fold_attached[bufnr] = vim.api.nvim_buf_attach(bufnr, false, {
    on_lines = function(_, buf, _, first, _, new_last)
      if not editing_mode(vim.api.nvim_get_mode().mode) then return end
      local draft = require("straps.state").draft_row(buf)
      local below = vim.api.nvim_buf_line_count(buf) - new_last
      local record = fold_pending[buf]
      if not draft or first <= draft then
        record = fold_record(buf)
        record.first = math.min(record.first or first, first)
        record.below = math.min(record.below or below, below)
        schedule_fold_update(buf)
      elseif record and record.below then
        record.below = math.min(record.below, below)
      end
    end,
    on_detach = function(_, buf)
      fold_attached[buf], fold_pending[buf] = nil, nil
    end,
  })
end

function M.session_view(buf)
  local pending = fold_pending[buf]
  local highlighter = vim.treesitter.highlighter.active[buf]
  local view = { folds = {}, windows = {}, rendered = render_attached[buf] ~= nil,
    language = highlighter and highlighter.tree:lang() }
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    view.windows[win] = vim.api.nvim_win_call(win, vim.fn.winsaveview)
  end
  view.draft = require("straps.state").draft_row(buf)
  if pending and pending.states then
    view.folds = pending.states
  else
    local ok, folds = pcall(M.system_fold_states, buf)
    if ok then view.folds = folds end
  end
  return view
end

function M.reattach(buf, view)
  attach_fold_updates(buf)
  if editing_mode(vim.api.nvim_get_mode().mode) then
    local record = fold_record(buf)
    record.whole, record.states = true, next(view.folds) and view.folds or nil
    schedule_fold_update(buf)
  end
  pcall(M.restore_system_folds, buf, view.folds)
  if view.rendered then M.apply_render(buf) end
  if view.language then
    vim.treesitter.start(buf, view.language)
  elseif vim.bo[buf].syntax ~= "" then
    vim.bo[buf].syntax = vim.bo[buf].syntax
  end
end

function M.restore_cursors(buf, view, same_text)
  local draft = require("straps.state").draft_row(buf)
  for win, saved in pairs(view.windows) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
      local target = same_text and saved
      if not target and draft and view.draft then
        if saved.lnum > view.draft + 1 then
          target = { lnum = saved.lnum - view.draft + draft, col = saved.col, coladd = saved.coladd, curswant = saved.curswant }
        elseif saved.lnum > draft then
          target = { lnum = draft, col = 0 }
        end
      end
      if target then vim.api.nvim_win_call(win, function() vim.fn.winrestview(target) end) end
    end
  end
  require("straps.completion").finish(buf)
end

local function refresh_pending_folds()
  if editing_mode(vim.api.nvim_get_mode().mode) then return end
  for _, buf in ipairs(vim.tbl_keys(fold_pending)) do M._update_pending_folds(buf) end
end

local function update_folds_shown_while_editing(buf)
  if not editing_mode(vim.api.nvim_get_mode().mode) then return end
  fold_record(buf).whole = true
  schedule_fold_update(buf)
end

local function register_fold_lifecycle()
  if fold_lifecycle then return end
  fold_lifecycle = true
  local group = vim.api.nvim_create_augroup("StrapsFoldOptions", { clear = true })
  vim.api.nvim_create_autocmd("ModeChanged", {
    group = group,
    callback = function()
      local event = vim.v.event
      if next(fold_pending) and editing_mode(event.old_mode) and not editing_mode(event.new_mode) then
        refresh_pending_folds()
      end
    end,
  })
  vim.api.nvim_create_autocmd("InsertLeave", { group = group, callback = refresh_pending_folds })
  vim.api.nvim_create_autocmd({ "InsertEnter", "WinEnter" }, {
    group = group,
    callback = function() editing_window = vim.api.nvim_get_current_win() end,
  })
  vim.api.nvim_create_autocmd({ "BufWinEnter", "WinEnter" }, {
    group = group,
    callback = function(ev)
      local win = vim.api.nvim_get_current_win()
      if vim.api.nvim_win_get_buf(win) == ev.buf and vim.bo[ev.buf].filetype == "straps" then
        M.apply_fold_opts(ev.buf, win)
        if ev.event == "BufWinEnter" then update_folds_shown_while_editing(ev.buf) end
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    callback = function(ev)
      local win = tonumber(ev.match)
      if win then fold_snapshots[win] = nil end
    end,
  })
end

function M.apply_fold_opts(bufnr, target_win)
  register_fold_lifecycle()
  local ok, straps = pcall(require, "straps")
  local expanded = ok and type(straps) == "table" and straps.config
    and straps.config.tools_expanded
  local render_on = not (ok and type(straps) == "table" and straps.config and straps.config.render == false)
  local outline = package.loaded["straps.outline"]
  for _, win in ipairs(target_win and { target_win } or vim.fn.win_findbuf(bufnr)) do
    if not (outline and outline.owns_folds(win, bufnr)) then
      attach_fold_updates(bufnr)
      local first = vim.wo[win].foldexpr ~= fold_expr
      if vim.wo[win].foldmethod ~= "expr" then vim.wo[win][0].foldmethod = "expr" end
      if first then vim.wo[win][0].foldexpr = fold_expr end
      local text = "v:lua.require'straps.ui'.foldtext()"
      if vim.wo[win].foldtext ~= text then vim.wo[win][0].foldtext = text end
      if first then
        local restored_ok, restored = pcall(M.restore_folds, win)
        if not (restored_ok and restored) then vim.wo[win][0].foldlevel = expanded and 99 or 0 end
        M.apply_window_opts(win)
        update_folds_shown_while_editing(bufnr)
        if render_on then
          vim.wo[win][0].conceallevel = 2
          vim.wo[win][0].concealcursor = "nc"
        end
      end
      if render_on and not render_attached[bufnr] and vim.fn.win_gettype(win) ~= "autocmd" then
        for _, shown in ipairs(vim.fn.win_findbuf(bufnr)) do
          if vim.fn.win_gettype(shown) ~= "autocmd" then
            vim.wo[shown][0].conceallevel = 2
            vim.wo[shown][0].concealcursor = "nc"
          end
        end
        M.apply_render(bufnr)
      end
    end
  end
end

local function merge_item(value, key, item)
  local items, found = {}, false
  for part in value:gmatch("[^,]+") do
    if vim.startswith(part, key .. ":") then
      if not found then items[#items + 1] = item end
      found = true
    else
      items[#items + 1] = part
    end
  end
  if not found then items[#items + 1] = item end
  return table.concat(items, ",")
end

function M.apply_window_opts(win)
  vim.wo[win][0].fillchars = merge_item(vim.wo[win].fillchars, "fold", "fold: ")
  vim.wo[win][0].breakindentopt = merge_item(vim.wo[win].breakindentopt, "list", "list:-1")
  vim.wo[win][0].linebreak = true
  vim.wo[win][0].breakindent = true
end

M.LIST_PATTERN = [[^\s*\%([-*+]\|\d\+[.)]\)\s\+]]

function M.apply_buffer_opts(bufnr)
  vim.bo[bufnr].formatlistpat = M.LIST_PATTERN
  vim.bo[bufnr].omnifunc = "v:lua.require'straps.ask'.omnifunc"
end

local function clear_file_ref_match(win)
  local id = vim.w[win].straps_file_ref_match
  if id then
    pcall(vim.fn.matchdelete, id, win)
    vim.w[win].straps_file_ref_match = nil
  end
end

-- The match lifecycle autocmds are registered on first use, not in setup():
-- matches are created on paths that never ran setup() (:Straps and `:e
-- file.straps` both work without it), and users who never touch a session
-- shouldn't pay a WinEnter callback forever.
local file_ref_lifecycle = false

local function register_file_ref_lifecycle()
  if file_ref_lifecycle then
    return
  end
  file_ref_lifecycle = true
  local grp = vim.api.nvim_create_augroup("StrapsFileRefMatch", { clear = true })
  -- A match is window-scoped and, unlike window-local options, stays with the
  -- window across buffer switches: without cleanup a window that once showed
  -- a session would underline path:line-shaped text in every buffer it shows
  -- afterwards. Remove it when a non-straps buffer enters the window; apply
  -- it when a straps buffer does. Both events are needed: BufWinEnter for a
  -- buffer switch inside a window, WinEnter for a new or revisited window
  -- (:split of a visible buffer fires only the latter).
  vim.api.nvim_create_autocmd({ "BufWinEnter", "WinEnter" }, {
    group = grp,
    callback = function(ev)
      local win = vim.api.nvim_get_current_win()
      if vim.api.nvim_win_get_buf(win) ~= ev.buf then
        return
      end
      if vim.bo[ev.buf].filetype == "straps" then
        M.apply_file_ref_match(ev.buf)
      else
        clear_file_ref_match(win)
      end
    end,
  })
  -- An in-place filetype change (`:set ft=text`, a modeline) fires neither of
  -- the events above; drop the match from every window showing the buffer.
  vim.api.nvim_create_autocmd("FileType", {
    group = grp,
    callback = function(ev)
      if ev.match ~= "straps" then
        for _, win in ipairs(vim.fn.win_findbuf(ev.buf)) do
          clear_file_ref_match(win)
        end
      end
    end,
  })
end

--- Underline path:line[:col] references in every window showing bufnr, but
--- only when the treesitter highlighter owns the buffer — under legacy syntax
--- the strapsFileRef rule in syntax/straps.vim already does this. matchadd is
--- window-local and needs a window showing the buffer: the ftplugin, present_session and the FileType autocmd
--- all call this, guarded per-window by the returned match id.
function M.apply_file_ref_match(bufnr)
  if not vim.treesitter.highlighter.active[bufnr] then
    return
  end
  register_file_ref_lifecycle()
  for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
    if vim.w[win].straps_file_ref_match == nil then
      -- Same vim regex as strapsFileRef in syntax/straps.vim (and the Lua
      -- pattern in file_ref_at_cursor is its gf-side equivalent) — a change
      -- to what counts as a file ref must land in all three. Scope is wider
      -- than the legacy rule (window-wide, so marker lines and tool_use JSON
      -- bodies get underlines too): accepted, since gf works buffer-wide
      -- under both engines.
      vim.w[win].straps_file_ref_match = vim.fn.matchadd(
        "StrapsFileRef", [=[[[:alnum:]_./~-]\+:\d\+\%(:\d\+\)\=]=], 10, -1, { window = win })
    end
  end
end

-- Source for the fn.tool_display registry entry (compiled on first use). A pure
-- function(name, input) -> string; wholly self-contained so it round-trips
-- through registry.render. The whole body is pcall-guarded: any branch throwing
-- degrades to the bare tool name, and every branch guards nil/mis-typed input.
TOOL_DISPLAY_SRC = [==[
return function(name, input)
  local nm = type(name) == "string" and name or "tool"
  local ok, out = pcall(function()
    local inp = type(input) == "table" and input or {}
    local function str(v) return type(v) == "string" and v or nil end
    local function firstline(s)
      local nl = s:find("\n", 1, true)
      if nl then return s:sub(1, nl - 1), true end
      return s, false
    end
    local function preview()
      local keys = {}
      for k in pairs(inp) do keys[#keys + 1] = k end
      table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
      local p = ""
      for _, k in ipairs(keys) do
        local v = inp[k]
        local t = type(v)
        if t == "string" or t == "number" or t == "boolean" then
          p = (firstline(tostring(v)))
          break
        end
      end
      if #p > 50 then p = p:sub(1, 49) .. "…" end
      return p
    end
    local function default()
      local p = preview()
      if p ~= "" then return nm .. " " .. p end
      return nm
    end

    if nm == "bash" then
      local cmd = str(inp.command)
      if not cmd then return default() end
      local line, multi = firstline(cmd)
      return "$ " .. line .. (multi and " ⏎…" or "")
    elseif nm == "read_file" then
      local path = str(inp.path)
      if not path then return default() end
      local off, lim = inp.offset, inp.limit
      local suffix = ""
      if type(off) == "number" or type(lim) == "number" then
        suffix = ":" .. tostring(off or 0) .. "+" .. tostring(lim or 0)
      end
      return "read " .. path .. suffix
    elseif nm == "write_file" then
      local path = str(inp.path)
      if not path then return default() end
      local content = str(inp.content) or ""
      local n = content == "" and 0 or (select(2, content:gsub("\n", "\n")) + 1)
      return "write " .. path .. " (" .. n .. " lines)"
    elseif nm == "edit_file" then
      local path = str(inp.path)
      if not path then return default() end
      return "edit " .. path
    elseif nm == "glob" then
      local pat = str(inp.pattern)
      if not pat then return default() end
      return "glob " .. pat
    elseif nm == "grep" then
      local pat = str(inp.pattern)
      if not pat then return default() end
      local s = 'grep "' .. pat .. '"'
      local path = str(inp.path)
      if path then s = s .. " " .. path end
      return s
    elseif nm == "registry_get" then
      local n = str(inp.name)
      if not n then return default() end
      return "registry get " .. n
    elseif nm == "registry_list" then
      local kind = str(inp.kind)
      return "registry list" .. (kind and (" " .. kind) or "")
    elseif nm == "registry_define" then
      local n = str(inp.name)
      if not n then return default() end
      local kind = str(inp.kind)
      return "define " .. n .. (kind and (" (" .. kind .. ")") or "")
    elseif nm == "eval_lua" then
      local code = str(inp.code)
      if not code then return default() end
      return "lua " .. (firstline(code))
    end
    return default()
  end)
  if ok and type(out) == "string" then return out end
  return nm
end
]==]

--- Idempotent UI setup: folding for filetype=straps session buffers, plus
--- the default progress hook (a thin adapter; the mechanism lives above).
function M.setup()
  require("straps.registry").define_default({
    name = "hook.on_progress",
    kind = "hook",
    doc = "Default progress display: virtual text beside the transcript tail or below a narrow header. "
      .. "Redefine to reroute progress (vim.notify, fidget.nvim, ...).",
    source = [[return function(ev, ctx) return require("straps.ui").progress(ctx.bufnr, ev) end]],
  })
  -- fn.render IS the whole transcript presentation (conceal + extmarks +
  -- folds), redefinable via :StrapsEdit fn.render or turn-off-able to a no-op.
  -- The logic lives in ui._render (like hook.on_progress -> ui.progress).
  require("straps.registry").define_default({
    name = "fn.render",
    kind = "fn",
    doc = "Render the transcript: conceal raw markers, draw colored role rules "
      .. "and collapse tool calls to a summary. Display-only; never mutates "
      .. "buffer text. Redefine to reshape or no-op to show raw markers.",
    source = [[return function(bufnr, changed_only) return require("straps.ui")._render(bufnr, changed_only) end]],
  })
  require("straps.registry").define_default({
    name = "fn.agents_render",
    kind = "fn",
    doc = "Render the agent dashboard (straps://agents): loaded session trees, saved transcripts, "
      .. "native folds and highlights from ui.all_sessions. Fit visible windows, with a 76-cell "
      .. "windowless fallback. Redefine to reshape or restyle the listing.",
    source = [[return function(bufnr) return require("straps.ui")._agents_render(bufnr) end]],
  })
  -- fn.agents_winbar: the agents window's winbar (the keymap legend). Must
  -- return a statusline-format string and stay cheap — a winbar expression
  -- re-evaluates on every redraw. config.agents_winbar = false moves the
  -- legend to the first buffer line instead (drawn by fn.agents_render).
  require("straps.registry").define_default({
    name = "fn.agents_winbar",
    kind = "fn",
    doc = "The agents-buffer winbar: a width-bounded keymap legend as a "
      .. "statusline-format string. Keep it cheap (re-evaluated per redraw). "
      .. "Redefine to restyle or extend it.",
    source = [[return function() return require("straps.ui")._agents_winbar() end]],
  })
  -- fn.tool_display: a tool call -> a command-style one-liner (bash as `$ ...`,
  -- reads/writes/greps as terse verbs). Redefinable via :StrapsEdit
  -- fn.tool_display to add a formatter for an agent-defined tool or restyle.
  -- Defensive: input may be nil / wrong-shaped / missing keys — every branch
  -- guards and falls back to the default; a throw degrades to the tool name.
  require("straps.registry").define_default({
    name = "fn.tool_display",
    kind = "fn",
    doc = "Format an expanded tool call (name, input) as a command-style one-liner. "
      .. "An override also sets the closed-fold label and target. The first token is "
      .. "the label; the rest is the target. Result metadata is independent.",
    source = TOOL_DISPLAY_SRC,
  })
  M.apply_highlights()
  local group = vim.api.nvim_create_augroup(AUGROUP, { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "StrapsRunEnd",
    callback = function(ev) finish_partial_render(ev.data.bufnr) end,
  })
  vim.api.nvim_create_autocmd("WinResized", {
    group = group,
    callback = function()
      for bufnr in pairs(drawn_state) do finish_partial_render(bufnr) end
    end,
  })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    callback = function(ev) finish_partial_render(ev.buf) end,
  })
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = "straps",
    callback = function(ev)
      if not vim.b[ev.buf].did_ftplugin then M.apply_buffer_opts(ev.buf) end
      M.apply_fold_opts(ev.buf)
      M.apply_file_ref_match(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd("BufEnter", {
    group = group,
    callback = function(ev)
      if vim.b[ev.buf].straps_session then require("straps.ask").focused(ev.buf) end
    end,
  })
end

return M
