-- tests/transcript_reads_spec.lua — state.list_blocks, state.last_user_text and
-- state.append_text: results stay equal to the full-buffer semantics while
-- reading only marker rows, the trailing block, and the tail's first bytes.
--   busted tests/transcript_reads_spec.lua

local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

require("straps").config.session_dir = vim.fn.tempname()
local state = require("straps.state")
local api = vim.api

local function buf(lines)
  local b = api.nvim_create_buf(true, false)
  api.nvim_buf_set_lines(b, 0, -1, false, lines)
  return b
end

local function lines_of(b)
  return api.nvim_buf_get_lines(b, 0, -1, false)
end

local function reference_blocks(b)
  local lines = state.transcript_lines(b)
  local out = {}
  for lnum, line in ipairs(lines) do
    local kind, attrs = state.match_marker(line)
    if kind then
      if out[#out] then out[#out].last_lnum = lnum - 1 end
      out[#out + 1] = { kind = kind, attrs = attrs, marker_lnum = lnum, first_lnum = lnum + 1, last_lnum = #lines }
    end
  end
  return out
end

local function longest_state_read(run)
  local readers = {
    { api, "nvim_buf_get_lines" }, { api, "nvim_buf_get_text" },
    { vim.fn, "getbufline" }, { vim.fn, "getline" }, { vim.fn, "getbufoneline" },
  }
  local longest = 0
  local function watch(original)
    return function(...)
      local from_state = debug.getinfo(2, "S").source:find("lua/straps/state.lua", 1, true)
      local result = original(...)
      if from_state then
        for _, line in ipairs(type(result) == "table" and result or { result }) do longest = math.max(longest, #line) end
      end
      return result
    end
  end
  for _, reader in ipairs(readers) do
    reader[3] = reader[1][reader[2]]
    reader[1][reader[2]] = watch(reader[3])
  end
  local ok, err = pcall(run)
  for _, reader in ipairs(readers) do reader[1][reader[2]] = reader[3] end
  assert(ok, err)
  return longest
end

local function output_row(b, deltas)
  local since_you_left = require("straps.since_you_left")
  local original, row = since_you_left.output, nil
  since_you_left.output = function(_, r) row = r end
  local ok, err = pcall(function() for _, delta in ipairs(deltas) do state.append_text(b, delta, true) end end)
  since_you_left.output = original
  assert(ok, err)
  return row
end

local function contents(b)
  return vim.tbl_map(function(block) return block.content end, state.block_texts(b))
end

describe("list_blocks", function()
  it("matches the full-scan reference on every marker variant", function()
    local b = buf({
      "%%[straps:system]%%", "sys", "",
      "%%[straps:user]%% inline hi", "more", "%%[[esc]]%%[straps:user]%%", "%% comment", "%%[straps:bogus]%%", "",
      '%%[straps:tool_use]%% {"id":"t1","name":"héllo"}', "{}", "",
      '%%[straps:tool_result]%% {"id":"t1","is_error":false}', "résult ✓", "",
      "%%[straps:user_seed]%% 1 abc", "seed", "",
      '%%[straps:tool_use]%% {"id":"x"}\0junk', "",
      '%%[straps:tool_result]%% {"id":"a\0b"}', "r", "",
      "%%[straps:assistant]%%", "reply", "",
      "%%[straps:user]%% " .. string.rep("y", 20000), "tail",
      "%%[straps:draft]%%", "draft text", "%%[straps:user]%% in draft",
    })
    local expected = reference_blocks(b)
    assert.are.equal(9, #expected)
    assert.are.same(expected, state.list_blocks(b))
  end)

  it("returns an empty index for an unloaded buffer", function()
    local b = vim.fn.bufadd(vim.fn.tempname() .. ".straps")
    assert.is_false(api.nvim_buf_is_loaded(b))
    assert.are.same({}, state.list_blocks(b))
  end)

  it("reads buffer 0 as the current buffer while another buffer is alternate", function()
    local alt = buf({ "x", "%%[straps:user]%%", "a" })
    local b = buf({ "%%[straps:system]%%", "s", "%%[straps:user]%% q" })
    api.nvim_set_current_buf(alt)
    api.nvim_set_current_buf(b)
    assert.are.equal(alt, vim.fn.bufnr("#"))
    api.nvim_buf_set_lines(b, -1, -1, false, {})
    local zero = state.list_blocks(0)
    assert.are.same(reference_blocks(b), zero)
    assert.are.same(state.list_blocks(b), zero)
  end)

  it("reads buffer 0 without an alternate buffer", function()
    local b = buf({ "%%[straps:system]%%", "s", "%%[straps:user]%% q" })
    api.nvim_set_current_buf(b)
    for _ = 1, 100 do
      local alt = vim.fn.bufnr("#")
      if alt == -1 then break end
      api.nvim_buf_delete(alt, { force = true })
    end
    assert.are.equal(-1, vim.fn.bufnr("#"))
    assert.is_true(state.transcript_end(0) > 0)
    local ok, zero = pcall(state.list_blocks, 0)
    assert(ok, zero)
    assert.are.same(reference_blocks(b), zero)
  end)

  it("does not serve buffer 0 from another buffer's index at an equal changedtick", function()
    local a = buf({ "%%[straps:system]%%", "only" })
    local b = buf({ "%%[straps:system]%%", "s", "%%[straps:user]%% q", "w" })
    assert.are.equal(api.nvim_buf_get_changedtick(a), api.nvim_buf_get_changedtick(b))
    api.nvim_set_current_buf(a)
    assert.are.equal(1, #state.list_blocks(0))
    api.nvim_set_current_buf(b)
    assert.are.same(state.list_blocks(b), state.list_blocks(0))
    assert.are.equal(2, #state.list_blocks(0))
  end)

  it("rescans when the draft boundary moves without a changedtick bump", function()
    local b = buf({ "%%[straps:user]%% hi", "x" })
    state.transcript_end(b)
    api.nvim_buf_set_lines(b, -1, -1, false, { "%%[straps:draft]%%", "draft text" })
    state.list_blocks(b)
    local tick = api.nvim_buf_get_changedtick(b)
    state.reset_draft(b)
    assert.are.equal(tick, api.nvim_buf_get_changedtick(b))
    local blocks = state.list_blocks(b)
    assert.are.equal(2, blocks[#blocks].last_lnum)
    assert.are.equal("hi\nx", state.last_user_text(b))
  end)

  it("serves an unchanged buffer from the cache", function()
    local b = buf({ "%%[straps:system]%%", "s", "%%[straps:user]%% q" })
    local first, second = state.list_blocks(b), state.list_blocks(b)
    assert.is_true(rawequal(first[1], second[1]))
  end)

  it("reads only marker rows on a cache miss", function()
    local b = buf({ "%%[straps:system]%%", "s", "%%[straps:tool_result]%% {\"id\":\"t\"}", string.rep("z", 50000), "%%[straps:user]%% q",
      string.rep("m", 50000) .. "%%[straps:user]%%" })
    state.transcript_end(b)
    api.nvim_buf_set_lines(b, -1, -1, false, {})
    local blocks
    local longest = longest_state_read(function() blocks = state.list_blocks(b) end)
    assert.are.equal(3, #blocks)
    assert.is_true(longest <= 200, "list_blocks read a " .. longest .. "-byte line")
  end)
end)

describe("last_user_text", function()
  local cases = {
    { "inline text on the marker", { "%%[straps:system]%%", "s", "%%[straps:user]%% hi", "x" }, "hi\nx", { "s", "hi\nx" } },
    { "inline text longer than 200 bytes is returned whole", { "%%[straps:user]%% " .. string.rep("i", 500) }, string.rep("i", 500),
      { string.rep("i", 500) } },
    { "inline text is not unescaped", { "%%[straps:user]%% %%[[esc]]x" }, "%%[[esc]]x", { "%%[[esc]]x" } },
    { "escaped lines", { "%%[straps:user]%%", "%%[[esc]]%%[straps:user]%%", "%%[[esc]]%%[[esc]]y" },
      "%%[straps:user]%%\n%%[[esc]]y", { "%%[straps:user]%%\n%%[[esc]]y" } },
    { "leading and trailing blank lines", { "%%[straps:user]%%", "", "  ", "a", "", "b", "", "" }, "a\n\nb", { "a\n\nb" } },
    { "user_seed with a trailing blank", { "%%[straps:user_seed]%% 0 ab", "y", "" }, "y\n", { "y\n" } },
    { "user_seed without a trailing blank", { "%%[straps:user_seed]%% 1 ab", "y" }, "y", { "y" } },
    { "user_original with a trailing blank", { "%%[straps:user_original]%% 0 ab", "y", "" }, "y\n", { "y\n" } },
    { "user_original without a trailing blank", { "%%[straps:user_original]%% 1 ab", "y" }, "y", { "y" } },
    { "user_submitted with a trailing blank", { "%%[straps:user_submitted]%% 0 ab", "y", "" }, "y\n", { "y\n" } },
    { "user_submitted without a trailing blank", { "%%[straps:user_submitted]%% 1 ab", "y" }, "y", { "y" } },
    { "a last block that is not user", { "%%[straps:user]%% q", "%%[straps:assistant]%%", "r" }, nil, { "q", "r" } },
    { "a trailing whitespace-only line", { "%%[straps:user]%%", "a", "  " }, "a", { "a" } },
    { "user_seed without a count", { "%%[straps:user_seed]%%", "", "y", "" }, "y", { "y" } },
    { "an empty trailing user block", { "%%[straps:system]%%", "s", "%%[straps:user]%%" }, "", { "s", "" } },
    { "an empty buffer", { "" }, nil, {} },
    { "text in the draft region", { "%%[straps:user]%% q", "w", "%%[straps:draft]%%", "drafted" }, "q\nw", { "q\nw" } },
  }
  for _, case in ipairs(cases) do
    it(case[1], function()
      local b = buf(case[2])
      assert.are.equal(case[3], state.last_user_text(b))
      assert.are.same(case[4], contents(b))
    end)
  end

  it("trims assistant and non-last attrs.lines blocks in block_texts", function()
    local b = buf({ "%%[straps:assistant_commentary]%%", "x", "", "%%[straps:user_seed]%% 1 abc", "y", "", "%%[straps:user]%%" })
    assert.are.same({ "x", "y", "" }, contents(b))
  end)

  it("keeps a non-last attrs.lines block's trailing blank that its count covers", function()
    local b = buf({ "%%[straps:user_seed]%% 2 abc", "y", "", "%%[straps:user]%%" })
    assert.are.same({ "y\n", "" }, contents(b))
  end)

  it("keeps the last line of non-last attrs blocks that do not end in a blank", function()
    local b = buf({ "%%[straps:user_seed]%% 0 ab", "y", "%%[straps:assistant_commentary]%%", "x", "%%[straps:user]%%" })
    assert.are.same({ "y", "x", "" }, contents(b))
  end)

  it("keeps a last attrs assistant block's trailing blank in block_texts", function()
    local b = buf({ "%%[straps:assistant_commentary]%%", "x", "" })
    assert.are.same({ "x\n" }, contents(b))
  end)

  it("trims a plain assistant block on both ends in block_texts", function()
    local b = buf({ "%%[straps:assistant]%%", "", "x", "", "", "%%[straps:user]%%" })
    assert.are.same({ "x", "" }, contents(b))
  end)

  it("reads buffer 0 as the current buffer", function()
    local b = buf({ "%%[straps:system]%%", "s", "%%[straps:user]%% hi", "x" })
    api.nvim_set_current_buf(b)
    assert.are.equal("hi\nx", state.last_user_text(0))
  end)

  it("reads only the trailing block", function()
    local b = buf({ "%%[straps:system]%%", string.rep("z", 50000), "%%[straps:user]%% q", "w" })
    state.transcript_end(b)
    state.list_blocks(b)
    local text
    local longest = longest_state_read(function() text = state.last_user_text(b) end)
    assert.are.equal("q\nw", text)
    assert.is_true(longest <= 200, "last_user_text read a " .. longest .. "-byte line")
  end)
end)

describe("append_text", function()
  local cases = {
    { "an empty buffer", { "" }, { "hello\nworld" }, { "hello", "world" } },
    { "a draft marker on the first line", { "%%[straps:draft]%%", "d" }, { "a\nb" }, { "a", "b", "%%[straps:draft]%%", "d" } },
    { "a short tail", { "%%[straps:user]%%", "ab" }, { "cd" }, { "%%[straps:user]%%", "abcd" } },
    { "a width-9 tail completing a marker", { "%%[straps:user]%%", "%%[straps" }, { ":user]%%" },
      { "%%[straps:user]%%", "%%[[esc]]%%[straps:user]%%" } },
    { "a width-10 tail equal to the marker prefix", { "%%[straps:user]%%", "%%[straps:" }, { "x" }, { "%%[straps:user]%%", "%%[straps:x" } },
    { "a marker tail without inline text", { "%%[straps:system]%%", "s", "%%[straps:assistant]%%" }, { "hi" },
      { "%%[straps:system]%%", "s", "%%[straps:assistant]%%", "hi" } },
    { "a marker tail with inline text", { "%%[straps:user]%% q" }, { "w" }, { "%%[straps:user]%% qw" } },
    { "a marker split across deltas", { "%%[straps:user]%%", "" }, { "%%[str", "aps:user]%%" },
      { "%%[straps:user]%%", "%%[[esc]]%%[straps:user]%%" } },
    { "an escape prefix split across deltas", { "%%[straps:user]%%", "%%[[esc]" }, { "]x" }, { "%%[straps:user]%%", "%%[[esc]]%%[[esc]]x" } },
    { "a multibyte tail cut inside a UTF-8 sequence", { "%%[straps:user]%%", "%%[straps\xc3\xa9x" }, { "y" },
      { "%%[straps:user]%%", "%%[straps\xc3\xa9xy" } },
    { "a marker line inside one delta", { "%%[straps:user]%%", "a" }, { "\n%%[straps:user]%%\n" },
      { "%%[straps:user]%%", "a", "%%[[esc]]%%[straps:user]%%", "" } },
    { "a delta starting with the escape prefix", { "%%[straps:system]%%", "s", "%%[straps:assistant]%%" }, { "%%[[esc]]z" },
      { "%%[straps:system]%%", "s", "%%[straps:assistant]%%", "%%[[esc]]%%[[esc]]z" } },
  }
  for _, case in ipairs(cases) do
    it(case[1], function()
      local b = buf(case[2])
      for _, delta in ipairs(case[3]) do state.append_text(b, delta) end
      assert.are.same(case[4], lines_of(b))
    end)
  end

  it("does not read the tail line", function()
    local b = buf({ "%%[straps:system]%%", "s", "%%[straps:assistant]%%", string.rep("q", 50000) .. "END" })
    state.transcript_end(b)
    local longest = longest_state_read(function()
      for _ = 1, 200 do state.append_text(b, "tok ") end
    end)
    assert.are.equal(string.rep("q", 50000) .. "END" .. string.rep("tok ", 200), lines_of(b)[4])
    assert.is_true(longest <= 200, "append_text read a " .. longest .. "-byte line")
  end)

  it("does not read a tail line that starts with part of the marker prefix", function()
    local b = buf({ "%%[straps:system]%%", "s", "%%[straps:assistant]%%", "%%[" .. string.rep("q", 50000) .. "END" })
    state.transcript_end(b)
    local longest = longest_state_read(function() state.append_text(b, "tok") end)
    assert.are.equal("%%[" .. string.rep("q", 50000) .. "ENDtok", lines_of(b)[4])
    assert.is_true(longest <= 200, "append_text read a " .. longest .. "-byte line")
  end)

  it("leaves no extmark behind after measuring the tail", function()
    local b = buf({ "%%[straps:system]%%", "s", "%%[straps:assistant]%%", "ab" })
    state.append_text(b, "cd")
    state.append_text(b, "\nef")
    assert.are.same({}, api.nvim_buf_get_extmarks(b, api.nvim_create_namespace("straps.line_length"), 0, -1, {}))
  end)

  it("marks the empty tail row as output start for a delta that opens with a newline", function()
    local b = buf({ "%%[straps:system]%%", "s", "%%[straps:assistant]%%", "" })
    assert.are.equal(3, output_row(b, { "\nx" }))
  end)

  it("marks the row after a non-empty tail as output start for a delta that opens with a newline", function()
    local b = buf({ "%%[straps:system]%%", "s", "%%[straps:assistant]%%", "ab" })
    assert.are.equal(4, output_row(b, { "\nx" }))
  end)

  it("marks the row after a one-byte tail as output start for a delta that opens with a newline", function()
    local b = buf({ "%%[straps:system]%%", "s", "%%[straps:assistant]%%", "a" })
    assert.are.equal(4, output_row(b, { "\nx" }))
  end)

  it("marks the row after a marker tail without inline text as output start", function()
    local b = buf({ "%%[straps:system]%%", "s", "%%[straps:assistant]%%" })
    assert.are.equal(3, output_row(b, { "hi" }))
  end)

  it("marks the tail row as output start for a delta without a leading newline", function()
    local b = buf({ "%%[straps:system]%%", "s", "%%[straps:assistant]%%", "ab" })
    assert.are.equal(3, output_row(b, { "cd" }))
  end)
end)
