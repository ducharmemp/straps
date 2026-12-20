local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.runtimepath:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
require("straps").setup({ session_dir = vim.fn.tempname(), render = false })
local state, p, loop = require("straps.state"), require("straps.provenance"), require("straps.loop")
local api = vim.api
vim.cmd.source(vim.fn.fnameescape(root .. "/plugin/straps.lua"))
local start = loop.start
before_each(function() loop.start = function() end end)
after_each(function() loop.start = start end)

local function check(label, actual, expected)
  if vim.env.STRAPS_PROVENANCE_COUNTERFACTUAL == label then expected = false end
  assert(vim.deep_equal(actual, expected), label .. ": " .. vim.inspect(actual))
end

it("recovers exact submitted composer bytes after reopen while excluding notices and unsent text", function()
  local b = state.new_session()
  require("straps.ui").show_session(b, "none")
  local lines = { "", "[straps] real human input", "%%[straps:user_submitted]%% 1", "%%[[esc]]literal", " " }
  local text = table.concat(lines, "\n")
  api.nvim_buf_set_lines(b, state.draft_row(b) + 1, -1, false, lines)
  vim.cmd.StrapsSend()
  check("composer", p.get(b), { original = text, latest = text, distinct = false })
  check("parsed", state.parse(b).messages[1].content[1].text, text)
  vim.cmd.StrapsContinue("correction")
  vim.cmd.StrapsContinue()
  state.append(b, "user", nil, state.agent_message("peer", 12, "other"))
  api.nvim_buf_set_lines(b, state.draft_row(b) + 1, -1, false, { "not sent" })
  state.persist(b)
  local path = api.nvim_buf_get_name(b)
  api.nvim_buf_delete(b, { force = true })
  check("reopen", p.get(state.open_session_file(path)), { original = text, latest = "correction", distinct = true })
end)

it("distinguishes repeated equal submissions and never promotes legacy history", function()
  local b = state.new_session()
  state.seed_user(b, "first")
  require("straps.steering").send(b)
  p.append(b, "first")
  check("duplicates", p.get(b), { original = "first", latest = "first", distinct = true })
  local old = state.new_session()
  state.seed_user(old, "unattributed")
  state.append(old, "assistant", nil, "old response")
  p.append(old, "current")
  check("legacy", p.get(old), { latest = "current", distinct = false })
end)

it("retains separate piped material on the request but not in the submitted instruction", function()
  local b = state.new_session()
  state.seed_user(b, "explain\n\nquoted file")
  p.start(b, "explain")
  check("data", state.last_user_text(b), "explain\n\nquoted file")
  check("instruction", p.get(b).original, "explain")
end)

it("reads edited submissions through the next marker", function()
  local b = state.new_session()
  p.append(b, "submitted")
  local row = state.list_blocks(b)[2].marker_lnum
  check("marker", api.nvim_buf_get_lines(b, row - 1, row, false)[1], "%%[straps:user_original]%% editable")
  api.nvim_buf_set_lines(b, row, row + 1, false, { "different" })
  check("edited", p.get(b).original, "different")
  p.append(b, "latest\n")
  api.nvim_buf_set_lines(b, row, row + 1, false, { "one", "two", "" })
  check("multiline", p.get(b), { original = "one\ntwo\n", latest = "latest\n", distinct = true })
end)

it("checks only the required legacy submissions and excludes piped data", function()
  local b = state.new_session()
  local lines = { "%%[straps:user_original]%% 1 " .. vim.fn.sha256("first"), "first",
    "%%[straps:user_submitted]%% 2 " .. vim.fn.sha256("a\nb"), "data", "more data" }
  api.nvim_buf_set_lines(b, 0, -1, false, lines)
  local _, reason = p.get(b)
  check("legacy_edit", reason, "invalid latest submission at line 3")
  vim.list_extend(lines, { "%%[straps:user_submitted]%% 1 ab", "", "%%[straps:user_submitted]%% 1 " .. vim.fn.sha256("last"), "last" })
  api.nvim_buf_set_lines(b, 0, -1, false, lines)
  check("blank", p.get(b), { original = "first", latest = "last", distinct = true })
end)
