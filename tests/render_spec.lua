-- tests/render_spec.lua — the transcript rendering layer (fn.render + themed
-- highlight groups + colored fold summaries). Rendering is display-only:
-- extmarks, conceal and folds over the untouched marker buffer. These assert
-- on nvim_buf_get_extmarks(details=true) and the exposed chunk builders, so
-- most cases need no real window/fold.
--   busted tests/render_spec.lua

local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

-- Runs `fn` at test time, in document order with the surrounding `it`s (the
-- old runner executed cases inline; busted collects first, then runs).
local function step(fn)
  local info = debug.getinfo(fn, "S")
  describe("step@" .. info.short_src .. ":" .. info.linedefined, function() setup(fn) end)
end


local straps = require("straps").setup({})
-- Hermetic: this suite builds session buffers; keep them off the real data dir.
straps.config.session_dir = vim.fn.tempname()
local ui = require("straps.ui")
local registry = require("straps.registry")
local state = require("straps.state")

ui.setup() -- registers fn.render + the highlight groups (setup already ran it,
-- but this documents the requirement and is idempotent via define_default)

local render_ns = vim.api.nvim_create_namespace("straps_render")

-- Build a scripted transcript in a straps buffer. Returns bufnr and a table of
-- the 1-based line numbers of a few landmark lines for row-precise asserts.
local TRANSCRIPT = {
  "%%[straps:system]%%",       -- 1
  "You are Cinch, a coding agent.",   -- 2
  "",                          -- 3
  "%%[straps:user]%%",         -- 4
  "hello there",               -- 5 (message body)
  "",                          -- 6
  "%%[straps:assistant]%%",    -- 7
  "I'll run a command.",       -- 8
  "",                          -- 9
  '%%[straps:tool_use]%% {"id":"t1","name":"bash"}', -- 10
  "{",                         -- 11
  '  "command": "echo hi"',    -- 12
  "}",                         -- 13
  "",                          -- 14
  '%%[straps:tool_result]%% {"id":"t1","is_error":false}', -- 15
  "hi",                        -- 16
  "",                          -- 17
  '%%[straps:tool_use]%% {"id":"t2","name":"grep"}', -- 18
  "{",                         -- 19
  '  "pattern": "boom"',       -- 20
  "}",                         -- 21
  "",                          -- 22
  '%%[straps:tool_result]%% {"id":"t2","is_error":true}', -- 23
  "no matches",                -- 24
}
local LN = {
  system_marker = 1,
  user_marker = 4,
  user_body = 5,
  assistant_marker = 7,
  assistant_body = 8,
  tool_use_ok = 10,
  tool_result_ok = 15,
  tool_use_err = 18,
}

local function make_buf()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = "straps"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, TRANSCRIPT)
  return buf
end

local function marks_on_row(buf, lnum)
  return vim.api.nvim_buf_get_extmarks(buf, render_ns,
    { lnum - 1, 0 }, { lnum - 1, -1 }, { details = true })
end

-- ------------------------------------------------------------ highlight groups
it("highlight groups resolve to their default link targets", function()
  local want = {
    StrapsRoleUser = "Function",
    StrapsRoleAgent = "Keyword",
    StrapsRoleSystem = "Comment",
    StrapsRoleNotice = "Identifier",
    StrapsTool = "Special",
    StrapsToolOk = "DiagnosticOk",
    StrapsToolError = "DiagnosticError",
    StrapsRule = "Comment",
    StrapsCardBorder = "Comment",
    StrapsWinbar = "WinBar",
    StrapsWinbarNC = "WinBarNC",
    StrapsProgress = "Comment",
  }
  for name, target in pairs(want) do
    local hl = vim.api.nvim_get_hl(0, { name = name, link = true })
    assert(hl.link == target,
      ("%s links to %s, want %s"):format(name, tostring(hl.link), target))
  end
end)

it("a user `hi link` override survives re-apply (default = true)", function()
  vim.api.nvim_set_hl(0, "StrapsTool", { link = "Constant" })
  ui.apply_highlights() -- re-link defaults; must not clobber the user override
  local hl = vim.api.nvim_get_hl(0, { name = "StrapsTool", link = true })
  assert(hl.link == "Constant", "user override lost, got " .. tostring(hl.link))
  -- restore the default so later cases see the shipped link
  vim.api.nvim_set_hl(0, "StrapsTool", { default = true, link = "Special" })
end)

-- ------------------------------------------------------------------ fn.render
local buf
local before_text
local before_modified
local before_parse
step(function()
  buf = make_buf()
  before_text = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  before_modified = vim.bo[buf].modified
  before_parse = vim.inspect(state.parse(buf))
  registry.call("fn.render", buf)
end)

it("marker lines carry a conceal extmark and a role rule, inline where a fold can start", function()
  for _, spec in ipairs({
    { lnum = LN.user_marker, word = "you", hl = "StrapsRoleUser", pos = "inline" },
    { lnum = LN.assistant_marker, word = "Cinch", hl = "StrapsRoleAgent", pos = "overlay" },
    { lnum = LN.system_marker, word = "system", hl = "StrapsRoleSystem", pos = "inline" },
  }) do
    local marks = marks_on_row(buf, spec.lnum)
    assert(#marks > 0, "no render marks on marker line " .. spec.lnum)
    local saw_conceal, saw_rule = false, false
    for _, m in ipairs(marks) do
      local d = m[4]
      if d.conceal ~= nil then
        saw_conceal = true
      end
      if d.virt_text and d.virt_text_pos == spec.pos then
        for _, chunk in ipairs(d.virt_text) do
          if chunk[1] == spec.word and chunk[2] == spec.hl then
            saw_rule = true
          end
        end
      end
    end
    assert(saw_conceal, "no conceal mark on " .. spec.word .. " marker")
    assert(saw_rule, "no " .. spec.pos .. " rule with " .. spec.word .. "/" .. spec.hl)
  end
end)

it("only the plain assistant marker above the exact handoff heading takes an inline rule and a fold", function()
  for _, case in ipairs({
    { "%%[straps:assistant]%%", "Historical handoff:", "inline", ">1" },
    { "%%[straps:assistant]%%", "Historical handoff: notes", "overlay", 0 },
    { "%%[straps:assistant_message]%%", "Historical handoff:", "overlay", 0 },
  }) do
    local b = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(b, 0, -1, false, { case[1], case[2], "work" })
    registry.call("fn.render", b)
    local positions = {}
    for _, m in ipairs(marks_on_row(b, 1)) do positions[#positions + 1] = m[4].virt_text_pos end
    assert.are.same({ case[3] }, positions)
    local shown = vim.api.nvim_get_current_buf()
    vim.api.nvim_set_current_buf(b)
    local level = require("straps.ui").foldexpr(1)
    vim.api.nvim_set_current_buf(shown)
    vim.api.nvim_buf_delete(b, { force = true })
    assert.are.equal(case[4], level)
  end
end)

it("role rules read apart: per-role bar char + role-colored lead", function()
  local function rule_chunks(lnum, pos)
    for _, m in ipairs(marks_on_row(buf, lnum)) do
      local d = m[4]
      if d.virt_text and d.virt_text_pos == pos then
        return d.virt_text
      end
    end
  end
  local user = rule_chunks(LN.user_marker, "inline")
  local agent = rule_chunks(LN.assistant_marker, "overlay")
  local system = rule_chunks(LN.system_marker, "inline")
  assert(user and agent and system, "missing role rule on a marker line")
  assert(user[1][1]:find("─", 1, true) and not user[1][1]:find("━", 1, true),
    "user lead must use the light ─ bar")
  assert(agent[1][1]:find("━", 1, true) and not agent[1][1]:find("─", 1, true),
    "agent lead must use the heavy ━ bar")
  assert(system[1][1]:find("─", 1, true) and not system[1][1]:find("━", 1, true),
    "system lead must use the light ─ bar")
  assert(user[1][2] == "StrapsRoleUser",
    "user lead must carry StrapsRoleUser, got " .. tostring(user[1][2]))
  assert(agent[1][2] == "StrapsRoleAgent",
    "agent lead must carry StrapsRoleAgent, got " .. tostring(agent[1][2]))
  assert(system[1][2] == "StrapsRoleSystem",
    "system lead must carry StrapsRoleSystem, got " .. tostring(system[1][2]))
  assert(agent[#agent][1]:find("━", 1, true) and not agent[#agent][1]:find("─", 1, true),
    "agent trailing run must keep the heavy ━ bar")
  assert(user[#user][1]:find("─", 1, true) and not user[#user][1]:find("━", 1, true),
    "user trailing run must keep the light ─ bar")
  assert(system[#system][1]:find("─", 1, true) and not system[#system][1]:find("━", 1, true),
    "system trailing run must keep the light ─ bar")
  assert(user[#user][2] == "StrapsRule" and agent[#agent][2] == "StrapsRule" and system[#system][2] == "StrapsRule",
    "trailing bars must stay dim StrapsRule")
end)

it("message body lines carry no render extmark", function()
  assert(#marks_on_row(buf, LN.user_body) == 0,
    "user body line has a render extmark (color must live only on marks)")
end)

it("tool marker lines are concealed with a command-style card header", function()
  local marks = marks_on_row(buf, LN.tool_use_ok)
  local saw_conceal, saw_verb, saw_args, saw_gear = false, false, false, false
  for _, m in ipairs(marks) do
    local d = m[4]
    if d.conceal ~= nil then saw_conceal = true end
    if d.virt_lines then
      for _, vl in ipairs(d.virt_lines) do
        for _, chunk in ipairs(vl) do
          -- header is now `╭─ $ echo hi ────`: verb `$` (StrapsTool), args
          -- ` echo hi` (StrapsRule), border art (StrapsCardBorder). No ⚙.
          if chunk[1] == "$" and chunk[2] == "StrapsTool" then saw_verb = true end
          if chunk[1]:find("echo hi", 1, true) and chunk[2] == "StrapsRule" then saw_args = true end
          if chunk[1]:find("⚙", 1, true) then saw_gear = true end
        end
      end
    end
  end
  assert(saw_conceal, "tool_use marker not concealed")
  assert(saw_verb, "card header missing command verb ($ / StrapsTool)")
  assert(saw_args, "card header missing dim args (echo hi / StrapsRule)")
  assert(not saw_gear, "card header must no longer show the ⚙ glyph")
end)

it("fn.render is idempotent", function()
  local function snapshot()
    local all = vim.api.nvim_buf_get_extmarks(buf, render_ns, 0, -1, { details = true })
    local out = {}
    for _, m in ipairs(all) do
      out[#out + 1] = { m[2], m[3], vim.inspect(m[4]) }
    end
    return out
  end
  local a = snapshot()
  registry.call("fn.render", buf)
  local b = snapshot()
  assert(vim.deep_equal(a, b), "extmark set changed across two renders")
end)

it("render leaves buffer text, modified and parse unchanged", function()
  assert(vim.deep_equal(vim.api.nvim_buf_get_lines(buf, 0, -1, false), before_text),
    "render mutated buffer text")
  assert(vim.bo[buf].modified == before_modified, "render changed the modified flag")
  assert(vim.inspect(state.parse(buf)) == before_parse, "parse differs after render")
end)

-- --------------------------------------------------------------- fold summary
it("fold summary puts the muted status before the normal-contrast target", function()
  assert.same({
    { "▸ ", "StrapsRule" }, { "bash", "StrapsRule" }, { " · ", "StrapsRule" }, { "ok", "StrapsRule" },
    { "  echo hi", "Normal" },
  }, ui._fold_summary(buf, LN.tool_use_ok))
end)

it("fold summary colors an explicit failure", function()
  local chunks = ui._fold_summary(buf, LN.tool_use_err)
  assert.same({ "failed", "StrapsToolError" }, chunks[4])
end)

it("fold summary shows a nonzero exit code from the result marker", function()
  local b = vim.api.nvim_create_buf(false, true)
  local function status(attrs)
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {
      '%%[straps:tool_use]%% {"id":"x","name":"bash"}', '{"command":"false"}',
      '%%[straps:tool_result]%% {"id":"x",' .. attrs .. '}', "exit code: 9",
    })
    return ui._fold_summary(b, 1)[4]
  end
  assert.same({ "exit 1", "StrapsToolError" }, status('"is_error":false,"exit":1'))
  assert.same({ "exit -1", "StrapsToolError" }, status('"is_error":false,"exit":-1'))
  assert.same({ "exit 1", "StrapsToolError" }, status('"is_error":true,"exit":1'))
  for _, exit in ipairs({ "0", "1.5", '"1"', "true" }) do
    assert.same({ "ok", "StrapsRule" }, status('"is_error":false,"exit":' .. exit))
  end
  assert.same({ "ok", "StrapsRule" }, status('"is_error":false'))
end)

describe("structured fold metadata", function()
  local b
  before_each(function() b = vim.api.nvim_create_buf(false, true) end)
  after_each(function() vim.api.nvim_buf_delete(b, { force = true }) end)

  it("displays a known path and a zero count from the matching result marker", function()
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {
      '%%[straps:tool_use]%% {"id":"read","name":"read_file"}',
      '{"path":"src/file with spaces.lua","limit":15}',
      '%%[straps:tool_result]%% {"id":"other","is_error":true,"count":99}', "wrong result",
      '%%[straps:tool_result]%% {"id":"read","is_error":false,"count":0}', "failed, 20 results",
    })
    local chunks = ui._fold_summary(b, 1)
    assert.same({ "ok", "StrapsRule" }, chunks[4])
    assert.same({ " · count: 0", "StrapsRule" }, chunks[5])
    assert.same({ "  src/file with spaces.lua", "Normal" }, chunks[6])
  end)

  it("omits unknown metadata even when output looks like status or count", function()
    for _, attrs in ipairs({ '{"id":"x"}', '{"id":"x","is_error":"true","count":"12"}',
      '{"id":"x","count":-1}', '{"id":"x","count":1.5}' }) do
      vim.api.nvim_buf_set_lines(b, 0, -1, false, {
        '%%[straps:tool_use]%% {"id":"x","name":"custom"}', '{"body":"not a target"}',
        '%%[straps:tool_result]%% ' .. attrs, "Exit code: 1", "12 matches",
      })
      assert.same({ { "▸ ", "StrapsRule" }, { "custom", "StrapsRule" } }, ui._fold_summary(b, 1))
    end
  end)

  it("shows each call's own status in a batch", function()
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {
      '%%[straps:tool_use]%% {"id":"a","name":"custom"}', "{}",
      '%%[straps:tool_use]%% {"id":"b","name":"custom"}', "{}",
      '%%[straps:tool_use]%% {"id":"c","name":"custom"}', "{}",
      '%%[straps:tool_result]%% {"id":"a","is_error":false}', "one",
      '%%[straps:tool_result]%% {"id":"b","is_error":true}', "two",
      '%%[straps:tool_result]%% {"id":"c","is_error":false}', "three",
    })
    local function status(lnum) return ui._fold_summary(b, lnum)[4][1] end
    assert.are.equal("ok", status(1))
    assert.are.equal("failed", status(3))
    assert.are.equal("ok", status(5))
  end)

  it("pairs duplicate ids in order", function()
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {
      '%%[straps:tool_use]%% {"id":"x","name":"custom"}', "{}",
      '%%[straps:tool_use]%% {"id":"x","name":"another"}', "{}",
      '%%[straps:tool_result]%% {"id":"x","is_error":true,"count":5}', "failure",
      '%%[straps:tool_result]%% {"id":"x","is_error":false}', "fine",
    })
    assert.same({ { "▸ ", "StrapsRule" }, { "custom", "StrapsRule" }, { " · ", "StrapsRule" },
      { "failed", "StrapsToolError" }, { " · count: 5", "StrapsRule" } }, ui._fold_summary(b, 1))
    assert.same({ { "▸ ", "StrapsRule" }, { "another", "StrapsRule" }, { " · ", "StrapsRule" },
      { "ok", "StrapsRule" } }, ui._fold_summary(b, 3))
  end)

  it("does not use a result past a user marker", function()
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {
      '%%[straps:tool_use]%% {"id":"x","name":"custom"}', "{}", "%%[straps:user]%%",
      '%%[straps:tool_result]%% {"id":"x","is_error":true}', "failure",
    })
    assert.same({ { "▸ ", "StrapsRule" }, { "custom", "StrapsRule" } }, ui._fold_summary(b, 1))
  end)

  it("pairs results across assistant text within one turn, also for equal ids", function()
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {
      '%%[straps:tool_use]%% {"id":"x","name":"custom"}', "{}",
      "%%[straps:assistant]%%", "between",
      '%%[straps:tool_use]%% {"id":"x","name":"custom"}', "{}",
      "%%[straps:assistant]%%", "after",
      '%%[straps:tool_result]%% {"id":"x","is_error":true}', "first",
      '%%[straps:tool_result]%% {"id":"x","is_error":false}', "second",
    })
    assert.are.equal("failed", ui._fold_summary(b, 1)[4][1])
    assert.are.equal("ok", ui._fold_summary(b, 5)[4][1])
  end)

  it("does not use the result of a next turn that starts with text and reuses the id", function()
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {
      '%%[straps:tool_use]%% {"id":"x","name":"custom"}', "{}",
      '%%[straps:tool_use]%% {"id":"y","name":"custom"}', "{}",
      '%%[straps:tool_result]%% {"id":"y","is_error":false}', "only y",
      "%%[straps:assistant]%%", "next turn",
      '%%[straps:tool_use]%% {"id":"x","name":"custom"}', "{}",
      '%%[straps:tool_result]%% {"id":"x","is_error":true}', "second",
    })
    assert.same({ { "▸ ", "StrapsRule" }, { "custom", "StrapsRule" } }, ui._fold_summary(b, 1))
    assert.are.equal("failed", ui._fold_summary(b, 9)[4][1])
  end)

  it("uses a result after an empty assistant marker", function()
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {
      '%%[straps:tool_use]%% {"id":"x","name":"custom"}', "{}",
      '%%[straps:tool_use]%% {"id":"y","name":"custom"}', "{}",
      "%%[straps:assistant]%%", "",
      '%%[straps:tool_result]%% {"id":"x","is_error":true}', "failure",
      '%%[straps:tool_result]%% {"id":"y","is_error":false}', "fine",
    })
    assert.are.equal("failed", ui._fold_summary(b, 1)[4][1])
    assert.are.equal("ok", ui._fold_summary(b, 3)[4][1])
  end)

  it("does not count a same-id call from the previous turn", function()
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {
      '%%[straps:tool_use]%% {"id":"x","name":"custom"}', "{}",
      '%%[straps:tool_result]%% {"id":"x","is_error":true}', "first",
      "%%[straps:assistant]%%",
      '%%[straps:tool_use]%% {"id":"x","name":"custom"}', "{}",
      '%%[straps:tool_result]%% {"id":"x","is_error":false}', "second",
    })
    assert.are.equal("failed", ui._fold_summary(b, 1)[4][1])
    assert.are.equal("ok", ui._fold_summary(b, 6)[4][1])
  end)

  it("stops the same-id count at an empty assistant block before the call", function()
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {
      '%%[straps:tool_use]%% {"id":"x","name":"custom"}', "{}",
      "%%[straps:assistant]%%",
      '%%[straps:tool_use]%% {"id":"x","name":"custom"}', "{}",
      '%%[straps:tool_result]%% {"id":"x","is_error":false}', "only",
    })
    assert.are.equal("ok", ui._fold_summary(b, 4)[4][1])
    for _, chunk in ipairs(ui._fold_summary(b, 1)) do
      assert.are_not.equal("ok", chunk[1])
      assert.are_not.equal("failed", chunk[1])
    end
  end)

  it("shortens a long target in the middle to fit the window and keeps the status", function()
    local long = ("deep/"):rep(39) .. "proxmox-image.nix"
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {
      '%%[straps:tool_use]%% {"id":"r","name":"read_file"}',
      vim.json.encode({ path = long }),
      '%%[straps:tool_result]%% {"id":"r","is_error":true}', "boom",
    })
    local chunks = ui._fold_summary(b, 1, 60)
    local text = ""
    for _, chunk in ipairs(chunks) do text = text .. chunk[1] end
    assert(vim.fn.strdisplaywidth(text) <= 60, text)
    assert.same({ "failed", "StrapsToolError" }, chunks[4])
    assert(text:find("…", 1, true), text)
    assert(text:find("proxmox-image.nix", 1, true), text)
    local full = ui._fold_summary(b, 1)
    assert.same({ "  " .. long, "Normal" }, full[#full])
  end)

  it("foldtext fits the drawing window", function()
    local long = ("deep/"):rep(39) .. "proxmox-image.nix"
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {
      '%%[straps:tool_use]%% {"id":"r","name":"read_file"}',
      vim.json.encode({ path = long }),
      '%%[straps:tool_result]%% {"id":"r","is_error":false}', "ok",
    })
    vim.cmd("vsplit")
    local w = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(w, b)
    vim.api.nvim_win_set_width(w, 60)
    vim.wo[w][0].number = true
    vim.wo[w][0].foldmethod = "manual"
    vim.wo[w][0].foldtext = "v:lua.require'straps.ui'.foldtext()"
    vim.cmd("1,4fold")
    local text = vim.api.nvim_win_call(w, function() return vim.fn.foldtextresult(1) end)
    local textoff = vim.fn.getwininfo(w)[1].textoff
    vim.api.nvim_win_close(w, true)
    assert(textoff > 0, "number column")
    assert(vim.fn.strdisplaywidth(text) <= 60 - textoff, text)
    assert(text:find("^▸ read_file · ok  deep/deep/"), text)
    assert(text:find("proxmox%-image%.nix$"), text)
  end)

  it("shows a name input as the target", function()
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {
      '%%[straps:tool_use]%% {"id":"s","name":"skill"}', '{"name":"charting"}',
      '%%[straps:tool_result]%% {"id":"s","is_error":false}', "loaded",
    })
    local chunks = ui._fold_summary(b, 1)
    assert.same({ "  charting", "Normal" }, chunks[#chunks])
  end)

  it("renders and folds a tool call whose input holds a NUL byte", function()
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {
      '%%[straps:tool_use]%% {"id":"z","name":"bash"}', '{"command":"echo a\\u0000b"}',
      '%%[straps:tool_result]%% {"id":"z","is_error":false}', "ok",
    })
    local ok, err = pcall(ui._render, b)
    assert(ok, tostring(err))
    local chunks = ui._fold_summary(b, 1)
    assert.same({ "  echo a^@b", "Normal" }, chunks[#chunks])
  end)

  it("uses the available metadata on a standalone result", function()
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {
      '%%[straps:tool_result]%% {"id":"lonely","count":2}', "two items",
    })
    assert.same({
      { "▸ ", "StrapsRule" }, { "result", "StrapsRule" }, { " · count: 2", "StrapsRule" }, { "  lonely", "Normal" },
    }, ui._fold_summary(b, 1))
  end)
end)

-- --------------------------------------------------------- fn.tool_display
it("fn.tool_display renders each builtin as a command-style line", function()
  local td = function(name, input) return registry.call("fn.tool_display", name, input) end
  local want = {
    { "bash", { command = "echo hi" }, "$ echo hi" },
    { "bash", { command = "echo hi\necho bye" }, "$ echo hi ⏎…" },
    { "read_file", { path = "foo.lua" }, "read foo.lua" },
    { "read_file", { path = "foo.lua", offset = 10, limit = 20 }, "read foo.lua:10+20" },
    { "write_file", { path = "foo.lua", content = "l1\nl2" }, "write foo.lua (2 lines)" },
    { "edit_file", { path = "foo.lua" }, "edit foo.lua" },
    { "glob", { pattern = "**/*.lua" }, "glob **/*.lua" },
    { "grep", { pattern = "boom" }, 'grep "boom"' },
    { "grep", { pattern = "boom", path = "lua/" }, 'grep "boom" lua/' },
    { "registry_get", { name = "tool.bash" }, "registry get tool.bash" },
    { "registry_list", {}, "registry list" },
    { "registry_define", { name = "hook.after_write", kind = "hook" }, "define hook.after_write (hook)" },
    { "eval_lua", { code = "return 1 + 1\nmore" }, "lua return 1 + 1" },
  }
  for _, w in ipairs(want) do
    local got = td(w[1], w[2])
    assert(got == w[3], ("%s -> %q, want %q"):format(w[1], tostring(got), w[3]))
  end
  -- unknown/agent-defined tool: falls back to name + a compact preview.
  local unknown = td("my_tool", { alpha = "value" })
  assert(type(unknown) == "string" and unknown:find("my_tool", 1, true),
    "unknown tool display should contain the name, got " .. tostring(unknown))
end)

it("fn.tool_display is defensive: bad/missing input never errors", function()
  local td = function(name, input) return registry.call("fn.tool_display", name, input) end
  for _, input in ipairs({ vim.empty_dict(), {}, }) do
    local ok, out = pcall(td, "bash", input)
    assert(ok and type(out) == "string", "bash with empty input should return a string")
  end
  local ok_nil, out_nil = pcall(td, "bash", nil)
  assert(ok_nil and type(out_nil) == "string", "bash with nil input should return a string")
  local ok_wt, out_wt = pcall(td, "read_file", "not-a-table")
  assert(ok_wt and type(out_wt) == "string", "wrong-typed input should return a string")
end)

local function expanded_header_verb(b)
  for _, mark in ipairs(marks_on_row(b, LN.tool_use_ok)) do
    for _, line in ipairs(mark[4].virt_lines or {}) do
      if line[1] and line[1][1] == "╭─ " then return line[2] end
    end
  end
end

local function with_tool_display(source, fn)
  local original = registry.get("fn.tool_display").source
  registry.define({ name = "fn.tool_display", kind = "fn", source = source })
  local ok, err = pcall(fn)
  registry.define({ name = "fn.tool_display", kind = "fn", source = original })
  if not ok then error(err) end
end

it("a broken fn.tool_display redefinition falls back in the header and fold", function()
  with_tool_display("return function() error('boom') end", function()
    local b = make_buf()
    registry.call("fn.render", b)
    assert.same({ "bash", "StrapsTool" }, expanded_header_verb(b))
    assert.same({
      { "▸ ", "StrapsRule" }, { "bash", "StrapsRule" }, { " · ", "StrapsRule" }, { "ok", "StrapsRule" },
    }, ui._fold_summary(b, LN.tool_use_ok))
  end)
end)

it("redefining fn.tool_display changes both the header and next fold summary", function()
  with_tool_display("return function(_, input) return 'XX ' .. input.command end", function()
    local b = make_buf()
    registry.call("fn.render", b)
    assert.same({ "XX", "StrapsTool" }, expanded_header_verb(b))
    local chunks = ui._fold_summary(b, LN.tool_use_ok)
    assert.same({ "XX", "StrapsRule" }, chunks[2])
    assert.same({ "  echo hi", "Normal" }, chunks[#chunks])
  end)
  with_tool_display("return function(_, input) return 'XX ' .. ('long/'):rep(40) .. input.command end", function()
    local b = make_buf()
    local chunks = ui._fold_summary(b, LN.tool_use_ok, 40)
    local text = ""
    for _, chunk in ipairs(chunks) do text = text .. chunk[1] end
    assert(vim.fn.strdisplaywidth(text) <= 40, text)
    assert(text:find("…", 1, true) and text:find("echo hi", 1, true), text)
  end)
  assert.same({ "bash", "StrapsRule" }, ui._fold_summary(buf, LN.tool_use_ok)[2])
end)

-- ------------------------------------------------------------- config.render
it("config.render = false places no extmarks", function()
  local prev = straps.config.render
  straps.config.render = false
  local b2 = make_buf()
  registry.call("fn.render", b2)
  local marks = vim.api.nvim_buf_get_extmarks(b2, render_ns, 0, -1, {})
  straps.config.render = prev
  assert(#marks == 0, "render placed " .. #marks .. " extmarks with render=false")
end)

-- --------------------------------------------------------------- foldexpr/text
it("foldexpr merges a tool_use/tool_result pair into one fold", function()
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor", width = 40, height = 20, row = 1, col = 1,
  })
  vim.wo[win].foldmethod = "expr"
  vim.wo[win].foldexpr = "v:lua.require'straps.ui'.foldexpr(v:lnum)"
  vim.wo[win].foldlevel = 0 -- tool machinery closed (the default)
  vim.cmd("normal! zx")
  -- The tool_result marker line belongs to the fold opened at the tool_use.
  assert(vim.fn.foldlevel(LN.tool_use_ok) == 1, "tool_use should open a level-1 fold")
  assert(vim.fn.foldlevel(LN.tool_result_ok) == 1, "tool_result should stay in the fold")
  assert(vim.fn.foldclosed(LN.tool_result_ok) == vim.fn.foldclosed(LN.tool_use_ok),
    "tool_use and tool_result are not in the same fold")
  assert(vim.fn.foldclosed(LN.tool_use_ok) == LN.tool_use_ok,
    "at the default foldlevel the tool call should be closed")
  vim.wo[win][0].foldtext = "v:lua.require'straps.ui'.foldtext()"
  assert.equals("▸ bash · ok  echo hi", vim.fn.foldtextresult(LN.tool_use_ok))
  vim.api.nvim_win_set_cursor(win, { LN.tool_use_ok, 0 })
  vim.cmd("normal! zo")
  assert.equals(-1, vim.fn.foldclosed(LN.tool_result_ok))
  assert.equals(LN.tool_use_err, vim.fn.foldclosed(LN.tool_use_err))
  vim.cmd("normal! zc")
  assert.equals(LN.tool_use_ok, vim.fn.foldclosed(LN.tool_result_ok))
  -- ... while the conversation itself never folds.
  assert(vim.fn.foldlevel(LN.user_marker) == 0, "user marker must not open a fold")
  assert(vim.fn.foldlevel(LN.assistant_marker) == 0, "assistant marker must not open a fold")
  assert(vim.fn.foldclosed(LN.user_body) == -1, "user turn should never be folded")
  -- zM must not swallow the conversation either: turns have no folds to close.
  vim.cmd("normal! zM")
  assert(vim.fn.foldclosed(LN.user_marker) == -1, "zM must not hide the conversation")
  vim.api.nvim_win_close(win, true)
end)

describe("notice folds", function()
  local b, w
  before_each(function()
    b = vim.api.nvim_create_buf(false, true)
    vim.cmd("split")
    w = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(w, b)
    vim.wo[w][0].foldexpr = "0"
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {
      "%%[straps:user]%%", "[straps] status", "details",
      "%%[straps:user]%%", "[straps] from agent peer (buffer 42): hello", "more",
      "%%[straps:user]%%", "ordinary", "%%[straps:assistant]%%", "reply",
    })
    ui.apply_fold_opts(b)
    vim.cmd("normal! zX")
  end)
  after_each(function()
    straps.config.tools_expanded = false
    vim.api.nvim_win_close(w, true)
    vim.api.nvim_buf_delete(b, { force = true })
  end)
  it("closes adjacent harness and agent messages without folding ordinary turns", function()
    assert.equals(1, vim.fn.foldclosed(2))
    assert.equals(3, vim.fn.foldclosedend(1))
    assert.equals(4, vim.fn.foldclosed(5))
    assert.equals(6, vim.fn.foldclosedend(4))
    assert.equals(-1, vim.fn.foldclosed(8))
    assert.equals(-1, vim.fn.foldclosed(10))
  end)
  it("labels notice summaries with their source and headline", function()
    local harness = ui._fold_summary(b, 1)
    local agent = ui._fold_summary(b, 4)
    assert.same({ "harness", "StrapsRoleNotice" }, harness[2])
    assert.equals("   status", harness[3][1])
    assert.same({ "agent 42", "StrapsRoleNotice" }, agent[2])
    assert.equals("   hello", agent[3][1])
    vim.api.nvim_buf_set_lines(b, 4, 5, false, {
      "[straps] from agent 20261115-141132-476.straps (buffer 2263): message payload",
    })
    assert.equals("   message payload", ui._fold_summary(b, 4)[3][1])
  end)
  it("preserves manual opening when fold options are reapplied", function()
    vim.api.nvim_win_set_cursor(w, { 1, 0 })
    vim.cmd("normal! zo")
    ui.apply_fold_opts(b)
    assert.equals(-1, vim.fn.foldclosed(2))
    assert.equals(4, vim.fn.foldclosed(5))
  end)
  it("honors tools_expanded in a fresh window configuration", function()
    straps.config.tools_expanded = true
    vim.wo[w][0].foldexpr = "0"
    ui.apply_fold_opts(b)
    vim.cmd("normal! zX")
    assert.equals(99, vim.wo[w].foldlevel)
    assert.equals(-1, vim.fn.foldclosed(2))
    assert.equals(-1, vim.fn.foldclosed(5))
  end)
  it("reclassifies notices after edits", function()
    vim.api.nvim_buf_set_lines(b, 1, 2, false, { "ordinary now" })
    vim.api.nvim_buf_set_lines(b, 7, 8, false, { "[straps] new status" })
    assert.equals(-1, vim.fn.foldclosed(2))
    assert.equals(7, vim.fn.foldclosed(8))
  end)
  it("uses raw first nonblank content and marker-line content", function()
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {
      "%%[straps:user]%%", "", "[straps] status", "body",
      "%%[straps:user]%% [straps] marker status", "body",
      "%%[straps:user]%%", " [straps] indented", "body",
      "%%[straps:user]%%", "ordinary first", "[straps] later",
      "%%[straps:assistant]%%", "[straps] assistant text",
    })
    vim.cmd("normal! zX")
    assert.equals(1, vim.fn.foldclosed(3))
    assert.equals(5, vim.fn.foldclosed(6))
    assert.equals(-1, vim.fn.foldclosed(8))
    assert.equals(-1, vim.fn.foldclosed(12))
    assert.equals(-1, vim.fn.foldclosed(14))
  end)
end)

it("outline headline prefers text typed on the marker line itself", function()
  local b = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b, 0, -1, false, {
    "%%[straps:user]%% typed on the marker", "body line",
  })
  vim.cmd("split")
  local w = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(w, b)
  assert(ui.outline(b) == 1, "expected one turn in the outline")
  local text = vim.fn.getloclist(w)[1].text
  assert(text:find("typed on the marker", 1, true), "inline marker text should be the headline: " .. text)
  assert(not text:find("body line", 1, true), "body should not win over inline text: " .. text)
  vim.api.nvim_win_close(w, true)
end)

it("system block folds to a labelled summary (not shown inline in full)", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    "%%[straps:system]%%", "line one", "line two", "line three",
    "%%[straps:user]%%", "hi",
  })
  local chunks = ui._fold_summary(buf, 1) -- system marker is line 1
  local text, hls = "", {}
  for _, c in ipairs(chunks) do text = text .. c[1]; hls[c[2]] = true end
  assert(text:find("system prompt", 1, true), "system summary missing label: " .. text)
  assert(text:find("3 lines", 1, true), "system summary should count content lines: " .. text)
  assert(hls["StrapsRoleSystem"], "system label should use StrapsRoleSystem")
  assert(not text:find("⚙", 1, true), "system summary must not look like a tool call")
  -- foldexpr reads the current buffer via getline(), so make it current
  vim.api.nvim_set_current_buf(buf)
  assert(ui.foldexpr(1) == ">1", "system marker should open a level-1 fold")
  assert(ui.foldexpr(5) == 0, "the following user marker must not open a fold")
end)

describe("foldexpr in the temporary autocmd window", function()
  local FOLD_EXPR = "v:lua.require'straps.ui'.foldexpr(v:lnum)"
  local function scratch(lines)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    return buf
  end
  local function fold_levels(win, count)
    return vim.api.nvim_win_call(win, function()
      local levels = {}
      for l = 1, count do levels[l] = vim.fn.foldlevel(l) end
      return levels
    end)
  end
  local function finally(cleanup, ok, ...)
    cleanup()
    if not ok then error((...), 0) end
    return ...
  end

  it("evaluates the expression on a hidden buffer edited through nvim_buf_call and runs no transcript lookup", function()
    local hidden = scratch({ "one", "two", "three" })
    local foldexpr, transcript_end = ui.foldexpr, state.transcript_end
    local evaluations, lookups, win_type = 0, 0, nil
    ui.foldexpr = function(lnum)
      evaluations = evaluations + 1
      return foldexpr(lnum)
    end
    state.transcript_end = function(b)
      if b == hidden then lookups = lookups + 1 end
      return transcript_end(b)
    end
    finally(function() ui.foldexpr, state.transcript_end = foldexpr, transcript_end end, pcall(vim.api.nvim_buf_call, hidden, function()
      local method, expr = vim.wo[0][0].foldmethod, vim.wo[0][0].foldexpr
      win_type = vim.fn.win_gettype()
      vim.wo[0][0].foldexpr, vim.wo[0][0].foldmethod = FOLD_EXPR, "expr"
      local ok, err = pcall(vim.api.nvim_buf_set_text, hidden, 0, 0, 0, 1, { "x" })
      vim.wo[0][0].foldmethod, vim.wo[0][0].foldexpr = method, expr
      assert(ok, err)
    end))
    assert.are.equal("autocmd", win_type)
    assert.is_true(evaluations > 0)
    assert.are.equal(0, lookups)
  end)

  it("returns 0 for a marker line there and the fold level in a window that shows the buffer", function()
    local hidden = scratch({ "%%[straps:system]%%", "body" })
    local inside = vim.api.nvim_buf_call(hidden, function() return { vim.fn.win_gettype(), ui.foldexpr(1) } end)
    assert.are.same({ "autocmd", 0 }, inside)
    vim.cmd("split")
    local win = vim.api.nvim_get_current_win()
    local shown = finally(function() vim.api.nvim_win_close(win, true) end, pcall(function()
      vim.api.nvim_win_set_buf(win, hidden)
      return { vim.fn.win_gettype(), ui.foldexpr(1) }
    end))
    assert.are.same({ "", ">1" }, shown)
  end)

  it("updates fold levels in a window of another tabpage when a marker is added through nvim_buf_call", function()
    local buf = scratch({ "%%[straps:system]%%", "body one", "body two", "%%[straps:user]%%", "hi", "plain one", "plain two" })
    local first = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabnew")
    local other, win = vim.api.nvim_get_current_tabpage(), vim.api.nvim_get_current_win()
    local before, win_type, after = finally(function()
      vim.api.nvim_set_current_tabpage(other)
      vim.cmd("tabclose")
      vim.api.nvim_set_current_tabpage(first)
    end, pcall(function()
      vim.api.nvim_win_set_buf(win, buf)
      vim.wo[win].foldmethod, vim.wo[win].foldexpr = "expr", FOLD_EXPR
      vim.api.nvim_set_current_tabpage(first)
      local levels = fold_levels(win, 7)
      local kind = vim.api.nvim_buf_call(buf, function()
        vim.api.nvim_buf_set_lines(buf, 5, 6, false, { "%%[straps:tool_use]%%" })
        return vim.fn.win_gettype()
      end)
      return levels, kind, fold_levels(win, 7)
    end))
    assert.are.same({ 1, 1, 1, 0, 0, 0, 0 }, before)
    assert.are.equal("autocmd", win_type)
    assert.are.same({ 1, 1, 1, 0, 0, 1, 1 }, after)
  end)

  it("computes fold levels when a buffer edited while hidden is then shown", function()
    local hidden = scratch({ "%%[straps:user]%%", "hi" })
    vim.api.nvim_buf_call(hidden, function()
      local method, expr = vim.wo[0][0].foldmethod, vim.wo[0][0].foldexpr
      vim.wo[0][0].foldexpr, vim.wo[0][0].foldmethod = FOLD_EXPR, "expr"
      local ok, err = pcall(vim.api.nvim_buf_set_lines, hidden, 2, 2, false, { "%%[straps:tool_use]%%", "{}" })
      vim.wo[0][0].foldmethod, vim.wo[0][0].foldexpr = method, expr
      assert(ok, err)
    end)
    vim.cmd("split")
    local win = vim.api.nvim_get_current_win()
    local levels = finally(function() vim.api.nvim_win_close(win, true) end, pcall(function()
      vim.api.nvim_win_set_buf(win, hidden)
      vim.wo[win].foldmethod, vim.wo[win].foldexpr = "expr", FOLD_EXPR
      return fold_levels(win, 4)
    end))
    assert.are.same({ 0, 0, 1, 1 }, levels)
  end)
end)

it("the system block starts folded closed", function()
  local sbuf = vim.api.nvim_create_buf(false, true)
  vim.bo[sbuf].filetype = "straps"
  vim.api.nvim_buf_set_lines(sbuf, 0, -1, false, {
    "%%[straps:system]%%", "sys one", "sys two", "",
    "%%[straps:user]%%", "hello", "",
    "%%[straps:assistant]%%", "hi", "",
  })
  vim.cmd("split")
  local w = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(w, sbuf)
  ui.apply_fold_opts(sbuf)
  assert(vim.fn.foldclosed(1) == 1, "the system block should start closed, got " .. vim.fn.foldclosed(1))
  assert(vim.fn.foldclosed(5) == -1, "the conversation should still start open")
  -- It must stay closed as the transcript grows (appends are the normal case).
  vim.api.nvim_buf_set_lines(sbuf, -1, -1, false, { "%%[straps:user]%%", "more" })
  assert(vim.fn.foldclosed(1) == 1, "the system fold should survive an append")
  -- zR still opens everything; zM never touches the conversation (no turn folds).
  vim.cmd("normal! zR")
  assert(vim.fn.foldclosed(1) == -1, "zR should open the system fold")
  vim.cmd("normal! zM")
  assert(vim.fn.foldclosed(5) == -1, "zM must not collapse conversation turns")
  vim.api.nvim_win_close(w, true)
end)

it("a transcript with no system block folds sanely too", function()
  local nbuf = vim.api.nvim_create_buf(false, true)
  vim.bo[nbuf].filetype = "straps"
  vim.api.nvim_buf_set_lines(nbuf, 0, -1, false, { "%%[straps:user]%%", "hello" })
  vim.cmd("split")
  local w = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(w, nbuf)
  ui.apply_fold_opts(nbuf)
  -- Turns never fold, so the conversation is never collapsed on you at open.
  assert(vim.fn.foldclosed(1) == -1, "a leading user turn must not start closed")
  vim.api.nvim_win_close(w, true)
end)

-- ------------------------------------------------------------- turn navigation
it("]] / [[ step between conversation turns", function()
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor", width = 60, height = 20, row = 1, col = 1,
  })
  vim.api.nvim_win_set_cursor(win, { 1, 0 })
  assert(ui.goto_turn(1, 1), "forward motion should move")
  assert(vim.api.nvim_win_get_cursor(win)[1] == LN.user_marker,
    "first ]] should land on the user turn, got " .. vim.api.nvim_win_get_cursor(win)[1])
  assert(ui.goto_turn(1, 1), "second forward motion should move")
  assert(vim.api.nvim_win_get_cursor(win)[1] == LN.assistant_marker,
    "second ]] should land on the assistant turn")
  -- count is honored, and tool markers are never targets.
  vim.api.nvim_win_set_cursor(win, { 1, 0 })
  assert(ui.goto_turn(1, 2), "count-2 motion should move")
  assert(vim.api.nvim_win_get_cursor(win)[1] == LN.assistant_marker,
    "2]] should skip to the second turn")
  assert(ui.goto_turn(-1, 1), "backward motion should move")
  assert(vim.api.nvim_win_get_cursor(win)[1] == LN.user_marker, "[[ should go back one turn")
  assert(ui.goto_turn(-1, 1) == false, "no turn before the first: should decline")
  vim.api.nvim_win_set_cursor(win, { LN.assistant_marker, 0 })
  assert(ui.goto_turn(1, 1) == false, "no turn after the last: should decline")
  vim.api.nvim_win_close(win, true)
end)

it("][ / [] step between the last text lines of conversation turns", function()
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor", width = 60, height = 20, row = 1, col = 1,
  })
  vim.api.nvim_win_set_cursor(win, { 1, 0 })
  assert(ui.goto_turn_end(1, 1), "forward motion should move")
  assert(vim.api.nvim_win_get_cursor(win)[1] == LN.user_body,
    "first ][ should land on the user turn's last text line, got " .. vim.api.nvim_win_get_cursor(win)[1])
  assert(ui.goto_turn_end(1, 1), "second forward motion should move")
  assert(vim.api.nvim_win_get_cursor(win)[1] == LN.assistant_body,
    "second ][ should land on the assistant text, not inside its tool calls, got "
    .. vim.api.nvim_win_get_cursor(win)[1])
  vim.api.nvim_win_set_cursor(win, { 1, 0 })
  assert(ui.goto_turn_end(1, 2), "count-2 motion should move")
  assert(vim.api.nvim_win_get_cursor(win)[1] == LN.assistant_body, "2][ should skip to the second turn end")
  vim.api.nvim_win_set_cursor(win, { LN.tool_use_err, 0 })
  assert(ui.goto_turn_end(-1, 1), "backward motion should move")
  assert(vim.api.nvim_win_get_cursor(win)[1] == LN.assistant_body, "[] from a tool call should return to the turn text")
  assert(ui.goto_turn_end(-1, 1), "second backward motion should move")
  assert(vim.api.nvim_win_get_cursor(win)[1] == LN.user_body, "[] should go back one turn end")
  assert(ui.goto_turn_end(-1, 1) == false, "no turn end before the first: should decline")
  vim.api.nvim_win_set_cursor(win, { LN.tool_use_err, 0 })
  assert(ui.goto_turn_end(1, 1) == false, "no turn end after the last: should decline")
  vim.api.nvim_win_close(win, true)
end)

it("gO outlines the transcript into the findings list", function()
  -- A real split, not a float: set_locations only routes to a window's private
  -- location list for non-floating session windows (ui.session_win).
  vim.cmd("split")
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  local n = ui.outline(buf)
  assert(n == 2, "expected 2 turns in the outline, got " .. tostring(n))
  local items = vim.fn.getloclist(win)
  assert(#items == 2, "loclist should hold the turns, got " .. #items)
  assert(items[1].lnum == LN.user_marker, "first entry should point at the user marker")
  assert(items[1].text:find("you", 1, true) and items[1].text:find("hello there", 1, true),
    "first entry should read as role + headline: " .. items[1].text)
  assert(items[2].lnum == LN.assistant_marker, "second entry should point at the assistant marker")
  assert(items[2].text:find("2 tools", 1, true),
    "assistant entry should note its tool calls: " .. items[2].text)
  assert(vim.fn.getloclist(win, { title = 0 }).title == "straps: outline", "outline should title its list")
  vim.api.nvim_win_close(win, true)
end)

-- state.new_session/open_session_file set filetype=straps on a buffer that
-- has no window yet, so the FileType autocmd's vim.opt_local (window-local
-- fold options) had nothing to attach to; a session opened via
-- ui.open_session() ended up with foldmethod=manual and no folds at all.
-- open_session_buffer must re-apply the fold options once the buffer is
-- actually in a window.
it("ui.open_session()'s window actually gets fold options and navigation maps", function()
  local sbuf = ui.open_session()
  local w = vim.fn.win_findbuf(sbuf)[1]
  assert(w, "open_session should leave the buffer in a window")
  assert(vim.wo[w].foldmethod == "expr", "foldmethod should be expr, got " .. vim.wo[w].foldmethod)
  assert(vim.wo[w].foldexpr ~= "", "foldexpr should be set")
  assert(vim.wo[w].foldlevel == 0,
    "tools_expanded defaults false: foldlevel should be 0 (tools closed), got "
    .. vim.wo[w].foldlevel)
  local maps = {}
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(sbuf, "n")) do maps[m.lhs] = true end
  for _, lhs in ipairs({ "]]", "[[", "][", "[]", "gO" }) do
    assert(maps[lhs], "session buffer should map " .. lhs)
  end
  vim.api.nvim_win_close(w, true)
end)

-- A window option in Neovim carries TWO values: a per-(window, buffer) one
-- (`&l:`, what `:setlocal` writes) and a per-window one (`&g:`, what `:set`
-- writes in addition). straps used the plain `vim.wo[w].opt = v`, which is
-- `:set`, so the transcript's options landed on the per-window value too. That
-- value outlives the session buffer in that window: a split off the session
-- window, or any file swapped into it (gf, :edit, <C-o>), then folded by the
-- straps foldexpr with conceallevel=2 — the user's source file wearing the
-- transcript's fold rules, which reads as "my folds broke". `vim.wo[w][0]` is
-- `:setlocal`: per-(window, buffer) only. Every window-option write in straps
-- must use that form, and these cases assert on the per-window value directly,
-- since that is the dimension the bug lived in.
local function per_window(win, name)
  return vim.api.nvim_win_call(win, function() return vim.fn.eval("&g:" .. name) end)
end
local function per_window_buffer(win, name)
  return vim.api.nvim_win_call(win, function() return vim.fn.eval("&l:" .. name) end)
end

-- Each case sets EVERY option it checks to a user value that differs from the
-- straps one, or the assertion cannot fail: a user global that already equals
-- what straps writes (foldlevel 0, relativenumber false) pins nothing.
it("session window options are per-(window,buffer), never per-window", function()
  local user = { foldmethod = "indent", foldexpr = "0", foldtext = "foldtext()",
    foldlevel = 7, conceallevel = 0, concealcursor = "" }
  local prev = {}
  for name, val in pairs(user) do
    prev[name] = vim.api.nvim_get_option_value(name, { scope = "global" })
    vim.api.nvim_set_option_value(name, val, { scope = "global" })
  end

  local sbuf = ui.open_session()
  local w = vim.fn.win_findbuf(sbuf)[1]
  assert(w, "open_session should leave the buffer in a window")
  -- The straps options ARE applied, on the per-(window, buffer) value...
  assert(per_window_buffer(w, "foldmethod") == "expr",
    "session window should fold by expr, got " .. tostring(per_window_buffer(w, "foldmethod")))
  assert(tostring(per_window_buffer(w, "foldexpr")):find("straps", 1, true),
    "session window should use the straps foldexpr, got " .. tostring(per_window_buffer(w, "foldexpr")))
  assert(tostring(per_window_buffer(w, "foldtext")):find("straps", 1, true),
    "session window should use the straps foldtext, got " .. tostring(per_window_buffer(w, "foldtext")))
  assert(per_window_buffer(w, "foldlevel") == 0,
    "tools_expanded defaults false: foldlevel should be 0, got " .. tostring(per_window_buffer(w, "foldlevel")))
  assert(per_window_buffer(w, "conceallevel") == 2,
    "session window should conceal markers, got " .. tostring(per_window_buffer(w, "conceallevel")))
  assert(per_window_buffer(w, "concealcursor") == "nc",
    "session window should set concealcursor, got " .. tostring(per_window_buffer(w, "concealcursor")))
  -- ...and every per-window value still holds the USER's setting, so none of
  -- them can follow the window onto another buffer.
  for name, want in pairs(user) do
    assert(per_window(w, name) == want,
      ("per-window '%s' leaked: %s (user set %s)"):format(name,
        tostring(per_window(w, name)), tostring(want)))
  end

  for name, val in pairs(prev) do
    vim.api.nvim_set_option_value(name, val, { scope = "global" })
  end
  vim.api.nvim_win_close(w, true)
end)

it("agents window options are per-(window,buffer), never per-window", function()
  local user = { wrap = true, cursorline = false, number = true,
    relativenumber = true, signcolumn = "yes", foldcolumn = "4" }
  local straps_side = { wrap = 0, cursorline = 1, number = 0,
    relativenumber = 0, signcolumn = "no", foldcolumn = "0" }
  local prev = {}
  for name, val in pairs(user) do
    prev[name] = vim.api.nvim_get_option_value(name, { scope = "global" })
    vim.api.nvim_set_option_value(name, val, { scope = "global" })
  end

  local abuf = ui.open_agents()
  local w = vim.fn.win_findbuf(abuf)[1]
  assert(w, "open_agents should leave the buffer in a window")
  for name, want in pairs(straps_side) do
    assert(per_window_buffer(w, name) == want,
      ("agents window should set %s=%s, got %s"):format(name, tostring(want),
        tostring(per_window_buffer(w, name))))
  end
  for name, val in pairs(user) do
    local want = (val == true and 1) or (val == false and 0) or val
    assert(per_window(w, name) == want,
      ("per-window '%s' leaked: %s (user set %s)"):format(name,
        tostring(per_window(w, name)), tostring(want)))
  end

  for name, val in pairs(prev) do
    vim.api.nvim_set_option_value(name, val, { scope = "global" })
  end
  vim.api.nvim_win_close(w, true)
end)

-- The two cases above cover the windows a test can open and inspect. The
-- remaining write sites are pinned statically instead: every window-option write in
-- the plugin's own source must use the `vim.wo[...][0]` form. This also catches
-- a NEW site added later, which a per-window case never would.
it("every window-option write in the source uses the :setlocal form", function()
  local offenders = {}
  for _, rel in ipairs({ "lua/straps/ui.lua", "lua/straps/editor.lua", ".straps.lua" }) do
    local path = root .. "/" .. rel
    if vim.fn.filereadable(path) == 1 then
      for lnum, line in ipairs(vim.fn.readfile(path)) do
        -- `vim.wo[<idx>].<opt> =` with no `[0]` between them is the `:set`
        -- form. Skip comment lines: the doc-comments here spell the rule out
        -- using the very form they warn against.
        local code = not line:match("^%s*%-%-")
        local opt = code and line:match("vim%.wo%[[^%]]*%]%.([%w_]+)%s*=[^=]")
        local ok_opt, info = false, nil
        if opt then
          ok_opt, info = pcall(vim.api.nvim_get_option_info2, opt, {})
        end
        if ok_opt and info then
          -- A global-local option (winbar, statusline) is already :setlocal
          -- under this form, so it is not an offender.
          if info.scope == "win" and not info.global_local then
            offenders[#offenders + 1] = ("%s:%d %s"):format(rel, lnum, opt)
          end
        end
      end
    end
  end
  assert(#offenders == 0,
    "window options written with the :set form (use vim.wo[w][0]): "
    .. table.concat(offenders, ", "))
end)

-- ---------------------------------------------------------- notice rules
-- A user block that carries a harness notice or a peer-agent message (the
-- `[straps] ` content convention, state.notice_of) is not the user's turn and
-- must not render as `you`. The marker-line inline form and an indented
-- lookalike are covered: the classifier reads the raw first content line.
local nbuf
local NLN = {}
step(function()
  nbuf = vim.api.nvim_create_buf(false, true)
  vim.bo[nbuf].filetype = "straps"
  local long_label = string.rep("x", 70) .. ".straps"
  vim.api.nvim_buf_set_lines(nbuf, 0, -1, false, {
    "%%[straps:user]%%",                                              -- 1 you
    "plain words",                                                    -- 2
    "",                                                               -- 3
    "%%[straps:user]%%",                                              -- 4 harness
    "",                                                               -- 5 (leading blank)
    "[straps] subagent buffer 9: finished — task: x.",                -- 6
    "",                                                               -- 7
    "%%[straps:user]%%",                                              -- 8 agent 104
    state.agent_message(long_label, 104, "hold off on loop.lua"),     -- 9
    "",                                                               -- 10
    "%%[straps:user]%% [straps] Multiplayer: inline on the marker",  -- 11 harness (inline)
    "",                                                               -- 12
    "%%[straps:user]%%",                                              -- 13 you (indented lookalike)
    "  [straps] not a notice",                                        -- 14
    "",                                                               -- 15
    "%%[straps:user]%%",                                              -- 16 you (colon form)
    "[straps: orphaned tool result (id t9) — ...]",                   -- 17
    "",                                                               -- 18
    "%%[straps:assistant]%%",                                         -- 19
    "ok",                                                             -- 20
  })
  NLN = { you = 1, harness = 4, agent = 8, inline = 11, indented = 13, colon = 16 }
  registry.call("fn.render", nbuf)
end)

local function rule_of(lnum)
  for _, m in ipairs(marks_on_row(nbuf, lnum)) do
    local d = m[4]
    if d.virt_text and d.virt_text_pos == "inline" then
      return d.virt_text
    end
  end
end

it("a harness notice in a user block renders as `harness`, not `you`", function()
  for _, lnum in ipairs({ NLN.harness, NLN.inline }) do
    local v = rule_of(lnum)
    assert(v, "no role rule on line " .. lnum)
    assert(v[2][1] == "harness", ("line %d label: %s"):format(lnum, v[2][1]))
    assert(v[2][2] == "StrapsRoleNotice" and v[1][2] == "StrapsRoleNotice",
      "notice label and lead must carry StrapsRoleNotice")
    assert(v[1][1]:find("┄", 1, true), "notice lead must use the ┄ bar")
  end
end)

it("a peer-agent message renders as `agent N` with the buffer number", function()
  local v = rule_of(NLN.agent)
  assert(v, "no role rule on the agent-message marker")
  assert(v[2][1] == "agent 104", "label: " .. tostring(v[2][1]))
  assert(v[2][2] == "StrapsRoleNotice", "agent label must carry StrapsRoleNotice")
end)

it("the user's own words keep the `you` rule, lookalikes included", function()
  for _, lnum in ipairs({ NLN.you, NLN.indented, NLN.colon }) do
    local v = rule_of(lnum)
    assert(v, "no role rule on line " .. lnum)
    assert(v[2][1] == "you" and v[2][2] == "StrapsRoleUser",
      ("line %d should render as you/StrapsRoleUser, got %s/%s"):format(lnum, v[2][1], v[2][2]))
  end
end)

it("gO labels notices as harness / agent N and aligns the label column", function()
  vim.cmd("split")
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, nbuf)
  local n = ui.outline(nbuf)
  assert(n == 7, "expected 7 turns, got " .. tostring(n))
  local items = vim.fn.getloclist(win)
  -- Column width is the widest label ("agent 104", 9 cells) plus one space.
  assert(items[1].text:match("^you       plain words"), "you row misaligned: " .. items[1].text)
  assert(items[2].text:match("^harness   %[straps%]"), "harness row: " .. items[2].text)
  assert(items[3].text:match("^agent 104 %[straps%]"), "agent row: " .. items[3].text)
  assert(items[5].text:match("^you       "), "indented lookalike should be you: " .. items[5].text)
  vim.api.nvim_win_close(win, true)
end)

describe("rendering during a run", function()
  local loop = require("straps.loop")
  local original_running = loop.running
  local streaming

  before_each(function()
    streaming = nil
    loop.running = function(b) return b == streaming end
  end)
  after_each(function() loop.running = original_running end)

  local function render_marks(b)
    local shown = {}
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(b, render_ns, 0, -1, { details = true })) do
      shown[#shown + 1] = vim.inspect({ m[2], m[3], m[4] })
    end
    table.sort(shown)
    return shown
  end

  local function add_probe(b, row)
    return vim.api.nvim_buf_set_extmark(b, render_ns, row, 0, { id = 1000000 + row, undo_restore = false })
  end

  local function survived(b, probe)
    local found = #vim.api.nvim_buf_get_extmark_by_id(b, render_ns, probe, {}) > 0
    vim.api.nvim_buf_del_extmark(b, render_ns, probe)
    return found
  end

  local function session(turns)
    local b = state.new_session()
    local lines = {}
    for i = 1, turns do
      vim.list_extend(lines, { "%%[straps:user]%%", "question " .. i, "", "%%[straps:assistant]%%", "answer " .. i, "",
        '%%[straps:tool_use]%% {"name":"bash","id":"t' .. i .. '"}', '{"command":"ls ' .. i .. '"}', "",
        '%%[straps:tool_result]%% {"id":"t' .. i .. '"}', "one", "two", "" })
    end
    vim.list_extend(lines, { "%%[straps:assistant]%%", "streamed", "", "%%[straps:draft]%%", "draft text" })
    vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
    vim.bo[b].undolevels = 1000
    ui.detach_render(b)
    ui.apply_render(b)
    streaming = b
    return b
  end

  local function break_undo(b)
    vim.api.nvim_buf_call(b, function() vim.cmd("let &l:undolevels = &l:undolevels") end)
  end

  local function append_words(b, text)
    local row = state.transcript_end(b) - 1
    vim.api.nvim_buf_set_text(b, row, 0, row, 0, { text or "word " })
  end

  local function exchange_header(info, chunks)
    if info.kind ~= "assistant" then return end
    local last
    for _, blk in ipairs(state.list_blocks(info.buf)) do
      if blk.marker_lnum - 1 > info.row then
        if blk.kind == "assistant" then return { { "stub" } } end
        if blk.kind == "user" then last = blk; break end
      end
    end
    return { { last and "earlier " or "latest " }, chunks[3] }
  end

  it("redraws the blocks from the preceding assistant marker and keeps the marks above it", function()
    local b = session(20)
    local blocks = state.list_blocks(b)
    local streamed = blocks[#blocks]
    assert(streamed.kind == "assistant")
    local above, changed = add_probe(b, streamed.marker_lnum - 2), add_probe(b, streamed.marker_lnum - 1)
    append_words(b)
    registry.call("fn.render", b, true)
    assert(survived(b, above), "the marks above the change were redrawn")
    assert(not survived(b, changed), "the changed block was not redrawn")
  end)

  it("matches a full render after random edits", function()
    local remove = ui.add_decorator({ header = exchange_header })
    math.randomseed(7)
    local ok, err = pcall(function()
      local b = session(12)
      local function id() return "t" .. math.random(1, 16) end
      local block = {
        function() return { "%%[straps:user]%%", "next question", "" } end,
        function() return { "%%[straps:user]%%", "[straps] a harness notice", "" } end,
        function() return { "%%[straps:assistant]%%", "text", "" } end,
        function() return { "%%[straps:assistant]%%", '[[straps-evidence]] {"claim":"text","quote":"one"}', "" } end,
        function() return { '%%[straps:tool_use]%% {"name":"grep","id":"' .. id() .. '"}', '{"pattern":"x"}', "" } end,
        function() return { '%%[straps:tool_result]%% {"id":"' .. id() .. '"}', "a", "b", "c", "" } end,
      }
      local function undo() vim.api.nvim_buf_call(b, function() vim.cmd("silent! undo") end) end
      local edits = {
        function() append_words(b) end,
        function()
          local row = state.transcript_end(b)
          vim.api.nvim_buf_set_lines(b, row, row, false, block[math.random(#block)]())
        end,
        function()
          local row = math.random(0, state.transcript_end(b))
          vim.api.nvim_buf_set_lines(b, row, row, false, block[math.random(#block)]())
        end,
        function()
          local last = state.transcript_end(b)
          local row = math.random(math.max(0, last - 12), last - 1)
          vim.api.nvim_buf_set_lines(b, row, math.min(last, row + math.random(1, 12)), false, {})
        end,
        function()
          local last = state.transcript_end(b)
          local row = math.random(0, last - 1)
          vim.api.nvim_buf_set_lines(b, row, row + 1, false, { "replaced" })
        end,
        function() vim.api.nvim_buf_set_lines(b, -1, -1, false, { "more draft" }) end,
        function() ui.record_turn_stats(b, id(), math.random(1000, 90000), math.random(1, 5000)) append_words(b) end,
        undo,
        undo,
        undo,
        function() vim.api.nvim_buf_call(b, function() vim.cmd("silent! redo") end) end,
      }
      local partial = 0
      for i = 1, 200 do
        if state.transcript_end(b) < 40 then b = session(12) end
        local picks = {}
        for _ = 1, 4 do
          local probe = add_probe(b, 0)
          for _ = 1, math.random(1, 3) do
            picks[#picks + 1] = math.random(#edits)
            break_undo(b)
            edits[picks[#picks]]()
          end
          registry.call("fn.render", b, true)
          if survived(b, probe) then partial = partial + 1 end
        end
        local changed_only = render_marks(b)
        ui._render(b)
        local full = render_marks(b)
        assert(vim.deep_equal(changed_only, full), ("marks differ from a full render after step %d (edits %s)\n%s"):format(
          i, table.concat(picks, ","), vim.diff(table.concat(full, "\n"), table.concat(changed_only, "\n"))))
      end
      assert(partial >= 50, "too few steps kept earlier marks: " .. partial)
    end)
    remove()
    assert(ok, err)
  end)

  local function count_renders(target, body)
    local original, calls = ui._render, {}
    ui._render = function(b, changed_only)
      if b == target then calls[#calls + 1] = { changed_only = changed_only, at = vim.uv.hrtime() / 1e6 } end
      return original(b, changed_only)
    end
    local ok, err = pcall(body, calls)
    ui._render = original
    assert(ok, err)
  end

  local function with_manual_clock(body)
    local hrtime, new_timer = vim.uv.hrtime, vim.uv.new_timer
    local now, timers = math.floor(hrtime() / 1e6), {}
    vim.uv.hrtime = function() return now * 1e6 end
    vim.uv.new_timer = function()
      local timer = {}
      function timer:start(delay, every, callback) self.at, self.every, self.callback = now + delay, every, callback end
      function timer:stop() self.at = nil end
      function timer:close() self.at, self.closed = nil, true end
      function timer:is_active() return self.at ~= nil end
      function timer:is_closing() return self.closed == true end
      timers[#timers + 1] = timer
      return timer
    end
    local function run_scheduled()
      local done = false
      vim.schedule(function() done = true end)
      assert(vim.wait(10000, function() return done end, 1), "scheduled callbacks did not run")
    end
    local function advance(ms)
      for _ = 1, ms do
        now = now + 1
        for _, timer in ipairs(vim.list_slice(timers)) do
          if timer.at and timer.at <= now then
            timer.at = timer.every > 0 and now + timer.every or nil
            timer.callback()
            run_scheduled()
          end
        end
      end
    end
    local ok, err = pcall(body, advance, function() return now end)
    vim.uv.hrtime, vim.uv.new_timer = hrtime, new_timer
    assert(ok, err)
  end

  it("renders 250 ms after the first change while edits arrive faster than the debounce, and 30 ms after the last one", function()
    with_manual_clock(function(advance, now)
      local b = session(2)
      advance(1000)
      count_renders(b, function(calls)
        local first, waits = nil, {}
        for _ = 1, 300 do
          first = first or now()
          append_words(b)
          advance(5)
          if #calls > #waits then
            waits[#waits + 1] = calls[#calls].at - first
            first = nil
          end
        end
        assert.are.same({ 250, 250, 250, 250, 250, 250 }, waits)
        append_words(b)
        local last = now()
        advance(1000)
        assert.are.equal(7, #calls)
        assert.are.equal(30, calls[7].at - last)
        for _, call in ipairs(calls) do assert(call.changed_only, "a render during the run was a full render") end
      end)
      ui.detach_render(b)
    end)
  end)

  it("a full render follows the end of the run", function()
    local b = session(6)
    vim.wait(100, function() return false end, 5)
    local probe = add_probe(b, 0)
    append_words(b)
    vim.wait(100, function() return false end, 5)
    assert(survived(b, probe), "the render during the run was a full render")
    probe = add_probe(b, 0)
    streaming = nil
    count_renders(b, function(calls)
      vim.api.nvim_exec_autocmds("User", { pattern = "StrapsRunEnd", data = { bufnr = b, reason = "ok" } })
      assert(vim.wait(2000, function() return #calls > 0 end, 5), "no render after the run ended")
      assert(not calls[1].changed_only, "the render after the run was not a full render")
    end)
    assert(not survived(b, probe), "the first mark was not redrawn after the run")
  end)

  it("an undo keeps the marks above the redrawn blocks in place", function()
    local b = session(4)
    vim.api.nvim_buf_set_lines(b, 4, 5, false, { '[[straps-evidence]] {"claim":"answer","quote":"one"}' })
    ui._render(b)
    break_undo(b)
    vim.api.nvim_buf_set_lines(b, 39, state.transcript_end(b), false, {})
    ui._render(b)
    break_undo(b)
    vim.api.nvim_buf_call(b, function() vim.cmd("silent undo") end)
    registry.call("fn.render", b, true)
    local changed_only = render_marks(b)
    ui._render(b)
    assert.are.same(render_marks(b), changed_only)
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(b, render_ns, 0, -1, { details = true })) do
      assert(mark[4].undo_restore == false, "Neovim would restore this mark after an undo: " .. vim.inspect(mark))
    end
  end)

  it("a full render follows when a hidden session returns to a window during a run", function()
    local remove = ui.add_decorator({ header = function(info)
      local win = vim.fn.win_findbuf(info.buf)[1]
      return { { win and "width " .. vim.api.nvim_win_get_width(win) or "hidden" } }
    end })
    local ok, err = pcall(function()
      local b = session(4)
      vim.cmd("vsplit")
      local win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_width(win, 31)
      vim.wait(100, function() return false end, 5)
      for _ = 1, 2 do
        append_words(b)
        vim.wait(100, function() return false end, 5)
      end
      assert(render_marks(b)[2]:find("hidden", 1, true) or render_marks(b)[1]:find("hidden", 1, true), "the session was not rendered while hidden")
      vim.api.nvim_win_set_buf(win, b)
      assert(vim.wait(2000, function() return not table.concat(render_marks(b)):find("hidden", 1, true) end, 5),
        "headers kept the hidden width")
      assert(table.concat(render_marks(b)):find("width 31", 1, true), "headers lack the window width")
      vim.api.nvim_win_close(win, true)
    end)
    remove()
    assert(ok, err)
  end)

  it("a full render follows a run that a context transaction fault stopped", function()
    loop.running = original_running
    local management = require("straps.context_management")
    local has_pending, snapshot = management.has_pending, management.snapshot_pending
    local provider = registry.get("fn.provider")
    registry.define({ name = "fn.provider", kind = "fn", source = [=[return function()
      _G.straps_fault_turn = true
      return { stop_reason = "tool_use", content = { { type = "tool_use", id = "fault1", name = "registry_list", input = {} } } }
    end]=] })
    _G.straps_fault_turn = nil
    local b, ends, during
    local ok, err = pcall(function()
      b = session(6)
      vim.b[b].straps_session = true
      management.has_pending = function(buf)
        if buf ~= b or not _G.straps_fault_turn then return has_pending(buf) end
        append_words(b)
        vim.wait(150, function() return false end, 5)
        during = add_probe(b, 0)
        return true
      end
      management.snapshot_pending = function() error("fault fixture", 0) end
      local id = vim.api.nvim_create_autocmd("User", { pattern = "StrapsRunEnd", callback = function() ends = true end })
      state.append(b, "user", nil, "go")
      loop.start(b)
      count_renders(b, function(calls)
        assert(vim.wait(5000, function() return during and not loop.running(b) end, 5), "the run did not stop")
        vim.wait(2000, function() return #calls > 0 and not calls[#calls].changed_only end, 5)
      end)
      vim.api.nvim_del_autocmd(id)
      assert(vim.b[b].straps_run_reason == "error" and not ends, "the run did not end through a transaction fault")
      assert(not survived(b, during), "the marks from the run were not redrawn after the fault")
    end)
    management.has_pending, management.snapshot_pending = has_pending, snapshot
    registry.define({ name = "fn.provider", kind = "fn", source = provider.source })
    assert(ok, err)
  end)

  it("redraws the headers above the change after a resize or a new fn.tool_display", function()
    local remove = ui.add_decorator({ header = function(info)
      return { { "width " .. vim.api.nvim_win_get_width(vim.fn.win_findbuf(info.buf)[1]) } }
    end })
    local display = registry.get("fn.tool_display").source
    local ok, err = pcall(function()
      vim.cmd("vsplit")
      local win = vim.api.nvim_get_current_win()
      local b = session(6)
      vim.api.nvim_win_set_buf(win, b)
      ui._render(b)
      append_words(b)
      vim.wait(100, function() return false end, 5)
      local function shows(text)
        local shown = render_marks(b)
        return (shown[1] .. shown[2] .. shown[3]):find(text, 1, true) ~= nil
      end
      vim.api.nvim_win_set_width(win, 31)
      vim.api.nvim_exec_autocmds("WinResized", {})
      assert(vim.wait(2000, function() return shows("width 31") end, 5), "the first header kept the old width")
      vim.api.nvim_win_set_width(win, 33)
      append_words(b)
      registry.call("fn.render", b, true)
      assert(shows("width 33"), "an edit after a resize left the first header at the old width")
      append_words(b)
      registry.call("fn.render", b, true)
      registry.define({ name = "fn.tool_display", kind = "fn", source = "return function() return 'redefined call' end" })
      append_words(b)
      registry.call("fn.render", b, true)
      local shown = render_marks(b)
      local _, count = table.concat(shown):gsub("redefined", "")
      assert(count == 6, "tool headers with the new display: " .. count)
      vim.api.nvim_win_close(win, true)
    end)
    registry.define({ name = "fn.tool_display", kind = "fn", source = display })
    remove()
    assert(ok, err)
  end)

  it("redraws everything after a sign column takes text columns at an unchanged window width", function()
    local b = session(6)
    local win = vim.api.nvim_open_win(b, false, { split = "right" })
    local ok, err = pcall(function()
      local function kept_after_append()
        local probe = add_probe(b, 0)
        append_words(b)
        registry.call("fn.render", b, true)
        return survived(b, probe)
      end
      vim.wo[win].signcolumn = "no"
      ui._render(b)
      assert(kept_after_append(), "a second render at the same text width redrew everything")
      local before = vim.fn.getwininfo(win)[1]
      vim.wo[win].signcolumn = "yes"
      local after = vim.fn.getwininfo(win)[1]
      assert.are.equal(before.width, after.width)
      assert.are.equal(before.textoff + 2, after.textoff)
      assert(not kept_after_append(), "the render after the sign column appeared kept marks")
      assert(kept_after_append(), "the second render with the sign column redrew everything")
    end)
    vim.api.nvim_win_close(win, true)
    assert(ok, err)
  end)

  it("redraws everything after a resize of the second window that shows the session in a tab page", function()
    local b = session(6)
    vim.cmd("tabnew")
    vim.api.nvim_win_set_buf(0, b)
    local second = vim.api.nvim_open_win(b, false, { relative = "editor", width = 50, height = 5, row = 1, col = 1 })
    local ok, err = pcall(function()
      local function kept_after_append()
        local probe = add_probe(b, 0)
        append_words(b)
        registry.call("fn.render", b, true)
        return survived(b, probe)
      end
      assert.are.equal(second, vim.api.nvim_tabpage_list_wins(0)[2])
      ui._render(b)
      assert(kept_after_append(), "a second render at the same widths redrew everything")
      vim.api.nvim_win_set_width(second, 43)
      assert(not kept_after_append(), "the render after the second window's resize kept marks")
      assert(kept_after_append(), "the second render after the resize redrew everything")
    end)
    vim.cmd("silent! tabonly!")
    assert(ok, err)
  end)

  describe("with the session in two tab pages", function()
    local b, first_tab, second_tab, first_win, second_win

    before_each(function()
      vim.cmd("tabnew")
      first_tab, first_win = vim.api.nvim_get_current_tabpage(), vim.api.nvim_get_current_win()
      b = session(6)
      vim.api.nvim_win_set_buf(first_win, b)
      vim.cmd("tab split")
      second_tab, second_win = vim.api.nvim_get_current_tabpage(), vim.api.nvim_get_current_win()
      vim.cmd("vnew")
      vim.api.nvim_set_current_win(second_win)
    end)
    after_each(function()
      vim.cmd("silent! tabonly!")
      vim.cmd("silent! only!")
    end)

    local function getwininfo_targets(body)
      local original, targets = vim.fn.getwininfo, {}
      vim.fn.getwininfo = function(win, ...)
        targets[#targets + 1] = win or false
        return original(win, ...)
      end
      local ok, err = pcall(body)
      vim.fn.getwininfo = original
      assert(ok, err)
      return targets
    end

    local function kept_after_append()
      local probe = add_probe(b, 0)
      append_words(b)
      registry.call("fn.render", b, true)
      return survived(b, probe)
    end

    it("reads the text width only of the current tab page's windows", function()
      local targets = getwininfo_targets(function() ui._render(b) end)
      assert.are.same({ second_win }, targets)
      vim.api.nvim_set_current_tabpage(first_tab)
      targets = getwininfo_targets(function() ui._render(b) end)
      assert.are.same({ first_win }, targets)
    end)

    it("redraws everything at the first render in a tab page and keeps earlier marks after a tab switch without a resize", function()
      ui._render(b)
      assert(kept_after_append(), "a second render in the same tab page redrew everything")
      vim.api.nvim_set_current_tabpage(first_tab)
      assert(not kept_after_append(), "the first render with the other tab page current kept marks")
      assert(kept_after_append(), "a second render in the other tab page redrew everything")
      vim.api.nvim_set_current_tabpage(second_tab)
      assert(kept_after_append(), "a render after a tab switch without a resize redrew everything")
      vim.api.nvim_set_current_tabpage(first_tab)
      assert(kept_after_append(), "a render after the switch back redrew everything")
    end)

    it("keeps the marks above the change when no window of the current tab page shows the session", function()
      vim.cmd("tabnew")
      ui._render(b)
      assert(kept_after_append(), "a render in a tab page without the session redrew everything")
      vim.api.nvim_set_current_tabpage(second_tab)
      assert(not kept_after_append(), "the first render in a tab page that shows the session kept marks")
    end)

    it("redraws everything at the first render after entering a tab page whose window was resized", function()
      ui._render(b)
      vim.api.nvim_set_current_tabpage(first_tab)
      ui._render(b)
      local width = vim.api.nvim_win_get_width(second_win)
      vim.api.nvim_win_set_width(second_win, width - 7)
      assert.are.equal(width - 7, vim.api.nvim_win_get_width(second_win))
      assert(kept_after_append(), "a resize in the other tab page redrew everything in this one")
      vim.api.nvim_set_current_tabpage(second_tab)
      assert(not kept_after_append(), "the render after entering the resized tab page kept marks")
      assert(kept_after_append(), "the second render after the resize redrew everything")
    end)

    it("drops the widths of a closed tab page", function()
      local drawn_state
      for i = 1, 60 do
        local name, value = debug.getupvalue(ui._render, i)
        if name == "drawn_state" then drawn_state = value end
      end
      ui._render(b)
      vim.api.nvim_set_current_tabpage(first_tab)
      ui._render(b)
      assert.is_table(drawn_state[b].widths[second_tab])
      vim.cmd("tabclose " .. vim.api.nvim_tabpage_get_number(second_tab))
      assert.is_false(vim.api.nvim_tabpage_is_valid(second_tab))
      assert(kept_after_append(), "a render after the other tab page closed redrew everything")
      assert.are.same({ first_tab }, vim.tbl_keys(drawn_state[b].widths))
    end)

    it("uses the tab page of the nvim_win_call window", function()
      ui._render(b)
      vim.api.nvim_set_current_tabpage(first_tab)
      ui._render(b)
      local kept
      local targets = getwininfo_targets(function()
        vim.api.nvim_win_call(second_win, function() kept = kept_after_append() end)
      end)
      assert.are.same({ second_win }, targets)
      assert(kept, "a render inside nvim_win_call on the other tab page's window redrew everything")
      vim.api.nvim_win_set_width(second_win, vim.api.nvim_win_get_width(second_win) - 7)
      vim.api.nvim_win_call(second_win, function() kept = kept_after_append() end)
      assert(not kept, "a render inside nvim_win_call kept marks after that window was resized")
      assert(kept_after_append(), "the resize of the other tab page's window redrew everything in the current tab page")
    end)
  end)
end)
