local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
require("straps").config.session_dir = vim.fn.tempname()
local registry = require("straps.registry")
require("straps.tools").register()

local function seed(bytes)
  local path = vim.fn.tempname() .. ".txt"
  local f = assert(io.open(path, "wb"))
  f:write(bytes)
  f:close()
  return path
end

local function disk(path)
  local f = assert(io.open(path, "rb"))
  local bytes = f:read("*a")
  f:close()
  return bytes
end

local function open(path)
  local buf = vim.fn.bufadd(path)
  registry.call("fn.load_file_buf", buf)
  return buf
end

local function text(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function call(tool, input)
  return pcall(registry.call, "tool." .. tool, input, { bufnr = 0 })
end

local function fail_before_write(buf)
  vim.api.nvim_create_autocmd("BufWritePre", { buffer = buf, once = true, callback = function() error("formatter failed", 0) end })
end

local edits = {
  write_file = function(path, new) return { path = path, content = new .. "\ntwo" } end,
  edit_file = function(path, new) return { path = path, old_string = "one", new_string = new } end,
  patch_file = function(path, new) return { path = path, hunks = { { start_line = 1, end_line = 1, new_text = new } } } end,
}

for name, case in pairs({
  ["write_file"] = { "write_file", function(path) return { path = path, content = "ONE\r\ntwo\r\n" } end },
  ["write_file with mixed line ends"] = { "write_file", function(path) return { path = path, content = "ONE\r\ntwo\n" } end },
  ["edit_file"] = { "edit_file", function(path) return { path = path, old_string = "one\r\ntwo", new_string = "ONE\r\ntwo" } end },
  ["patch_file"] = { "patch_file", function(path)
    return { path = path, hunks = { { start_line = 1, end_line = 2, new_text = "ONE\r\ntwo\r\n", expected_old_text = "one\r\ntwo\r\n" } } }
  end },
}) do
  it(name .. " writes each line end of a CRLF file once when the text has CRLF", function()
    local path = seed("one\r\ntwo\r\n")
    local ok, err = call(case[1], case[2](path))
    assert(ok, err)
    assert.equals("ONE\r\ntwo\r\n", disk(path))
  end)
end

it("write_file keeps CRLF in a file whose line ends are LF", function()
  local path = seed("one\ntwo\n")
  local ok, err = call("write_file", { path = path, content = "one\r\ntwo\r\n" })
  assert(ok, err)
  assert.equals("one\r\ntwo\r\n", disk(path))
end)

for tool, input in pairs(edits) do
  it(tool .. " restores the buffer when the save fails, and the same call then succeeds", function()
    local path = seed("one\ntwo\n")
    local buf = open(path)
    local fixendofline = vim.bo[buf].fixendofline
    fail_before_write(buf)
    local ok, err = call(tool, input(path, "ONE"))
    assert.is_false(ok)
    assert.truthy(err:find("^" .. tool .. ": could not save .*formatter failed; nothing changed$"), err)
    assert.is_nil(err:find("\n", 1, true))
    assert.same({ "one", "two" }, text(buf))
    assert.is_false(vim.bo[buf].modified)
    assert.is_true(vim.bo[buf].endofline)
    assert.equals(fixendofline, vim.bo[buf].fixendofline)
    assert.is_nil(vim.b[buf].straps_tool_nofixeol)
    assert.equals("one\ntwo\n", disk(path))
    assert.is_true((call(tool, input(path, "ONE"))))
    assert.equals("ONE", text(buf)[1])
    assert.truthy(disk(path):find("^ONE\ntwo"))
  end)

  it(tool .. " refuses a character that the file's encoding cannot represent", function()
    local path = seed("caf\233\none\ntwo\n")
    local buf = open(path)
    assert.equals("latin1", vim.bo[buf].fileencoding)
    local ok, err = call(tool, input(path, "a → b"))
    assert.is_false(ok)
    assert.truthy(err:find("is encoded in latin1, which cannot represent \"→\"; nothing changed", 1, true), err)
    assert.same({ "café", "one", "two" }, text(buf))
    assert.is_false(vim.bo[buf].modified)
    assert.equals("caf\233\none\ntwo\n", disk(path))
  end)
end

it("a redefined fn.save_file_buf that returns no string leaves the result of a completed write alone", function()
  local shipped = registry.get("fn.save_file_buf")
  for tool, input in pairs(edits) do
    for _, returned in ipairs({ "true", "{}", "'a note'" }) do
      local path = seed("one\ntwo\n")
      registry.define({ name = "fn.save_file_buf", kind = "fn", doc = "t",
        source = "return function(buf, tool, path, apply) vim.api.nvim_buf_call(buf, function() apply(); vim.cmd('silent write') end) return "
          .. returned .. " end" })
      local ok, out = call(tool, input(path, "ONE"))
      registry.define(shipped)
      assert.is_true(ok, out)
      assert.truthy(disk(path):find("^ONE\ntwo"))
      assert.equals(returned == "'a note'", out:find("\na note", 1, true) ~= nil, out)
    end
  end
end)

it("a failed save on a read-only file names the Vim error", function()
  local path = seed("one\n")
  vim.uv.fs_chmod(path, tonumber("444", 8))
  local buf = open(path)
  local ok, err = call("edit_file", { path = path, old_string = "one", new_string = "ONE" })
  assert.is_false(ok)
  assert.truthy(err:find("could not save " .. path .. ": E45: 'readonly' option is set", 1, true), err)
  assert.same({ "one" }, text(buf))
end)

it("unsaved user text stays in the buffer after a rollback", function()
  local path = seed("one\ntwo\n")
  local buf = open(path)
  vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "typed by the user" })
  fail_before_write(buf)
  assert.is_false((call("edit_file", { path = path, old_string = "one", new_string = "ONE" })))
  assert.same({ "one", "typed by the user" }, text(buf))
  assert.is_true(vim.bo[buf].modified)
  assert.equals("one\ntwo\n", disk(path))
end)

it("the rollback works when the buffer records no undo", function()
  local path = seed("one\ntwo\n")
  local buf = open(path)
  vim.bo[buf].undolevels = -1
  fail_before_write(buf)
  assert.is_false((call("edit_file", { path = path, old_string = "one", new_string = "ONE" })))
  assert.same({ "one", "two" }, text(buf))
  assert.is_false(vim.bo[buf].modified)
end)

it("the rollback also removes a change that a BufWritePre autocommand made before it failed", function()
  local path = seed("one\ntwo\n")
  local buf = open(path)
  vim.api.nvim_create_autocmd("BufWritePre", { buffer = buf, once = true, callback = function()
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "formatted" })
    error("formatter failed", 0)
  end })
  assert.is_false((call("edit_file", { path = path, old_string = "one", new_string = "ONE" })))
  assert.same({ "one", "two" }, text(buf))
end)

it("an autocommand that fails after the write keeps the edit and is reported", function()
  local path = seed("one\n")
  local buf = open(path)
  vim.api.nvim_create_autocmd("BufWritePost", { buffer = buf, once = true, callback = function() error("post failed", 0) end })
  local ok, out = call("edit_file", { path = path, old_string = "one", new_string = "ONE" })
  assert.is_true(ok, out)
  assert.truthy(out:find("the file was saved, but an autocommand failed after the write: .*post failed"), out)
  assert.same({ "ONE" }, text(buf))
  assert.equals("ONE\n", disk(path))
end)

it("an edit that the encoding can represent is saved in that encoding", function()
  local path = seed("caf\233\none\n")
  assert.is_true((call("edit_file", { path = path, old_string = "one", new_string = "é" })))
  assert.equals("caf\233\n\233\n", disk(path))
end)

it("a sjis file accepts a backslash and a tilde and refuses a character that sjis cannot hold", function()
  local path = seed("\130\160\none\ntwo\n")
  vim.cmd("edit ++enc=sjis " .. vim.fn.fnameescape(path))
  local buf = vim.api.nvim_get_current_buf()
  assert.same({ "あ", "one", "two" }, text(buf))
  local ok, out = call("edit_file", { path = path, old_string = "one", new_string = "a\\b ~ あ" })
  assert.is_true(ok, out)
  assert.equals("\130\160\na\\b ~ \130\160\ntwo\n", disk(path))
  for _, char in ipairs({ "é", "😀" }) do
    local refused, err = call("edit_file", { path = path, old_string = "two", new_string = "\\ " .. char })
    assert.is_false(refused)
    assert.truthy(err:find("is encoded in sjis, which cannot represent \"" .. char .. "\"", 1, true), err)
  end
  assert.equals("\130\160\na\\b ~ \130\160\ntwo\n", disk(path))
end)

local function type_line(buf, line)
  vim.api.nvim_buf_call(buf, function() vim.cmd("let &l:undolevels = &l:undolevels") end)
  vim.api.nvim_buf_set_lines(buf, 0, 1, false, { line })
end

local function run_in(buf, command)
  vim.api.nvim_buf_call(buf, function() vim.cmd("silent " .. command) end)
end

local histories = {
  ["undone to the first text"] = { { "A", "B", "undo", "undo" }, "one", { "A", "B" } },
  ["undone in part"] = { { "A", "B", "undo" }, "A", { "B" } },
  ["undone on a second branch"] = { { "A", "undo", "B", "undo" }, "one", { "B" } },
  ["moved to an older branch"] = { { "A", "B", "undo", "C", "undo 2", "undo" }, "A", { "B" } },
  ["not undone"] = { { "A", "B" }, "B", {} },
  ["empty"] = { {}, "one", {} },
}

for name, history in pairs(histories) do
  it("redo after a failed save does what it did before when the history is " .. name, function()
    local path, undo_file = seed("one\ntwo\n"), vim.fn.tempname()
    local buf = open(path)
    for _, step in ipairs(history[1]) do
      if step:find("^undo") then run_in(buf, step) else type_line(buf, step) end
    end
    vim.api.nvim_create_autocmd("BufWritePre", { buffer = buf, once = true, callback = function()
      type_line(buf, "FORMATTED")
      error("formatter failed", 0)
    end })
    assert.is_false((call("edit_file", { path = path, old_string = "two", new_string = "REJECTED" })))
    assert.same({ history[2], "two" }, text(buf))
    run_in(buf, "wundo! " .. vim.fn.fnameescape(undo_file))
    local function redo_all()
      for _, expected in ipairs(history[3]) do
        run_in(buf, "redo")
        assert.same({ expected, "two" }, text(buf))
      end
      run_in(buf, "silent! redo")
      assert.same({ history[3][#history[3]] or history[2], "two" }, text(buf))
    end
    redo_all()
    for _ = 1, #history[3] do run_in(buf, "undo") end
    assert.same({ history[2], "two" }, text(buf))
    run_in(buf, "rundo " .. vim.fn.fnameescape(undo_file))
    redo_all()
  end)
end

it("unsaved user text that the encoding cannot represent refuses the save and stays in the buffer", function()
  local path = seed("caf\233\none\ntwo\n")
  local buf = open(path)
  vim.api.nvim_buf_set_lines(buf, 2, 3, false, { "→" })
  local ok, err = call("edit_file", { path = path, old_string = "one", new_string = "ONE" })
  assert.is_false(ok)
  assert.truthy(err:find("cannot represent \"→\"", 1, true), err)
  assert.same({ "café", "one", "→" }, text(buf))
  assert.equals("caf\233\none\ntwo\n", disk(path))
end)

it("write_file without string content is refused and an empty string empties the file", function()
  local path = seed("one\n")
  for _, content in ipairs({ false, 3 }) do
    local ok, err = call("write_file", { path = path, content = content or nil })
    assert.is_false(ok)
    assert.truthy(err:find("write_file: content must be a string", 1, true), err)
    assert.equals("one\n", disk(path))
  end
  assert.is_true((call("write_file", { path = path, content = "" })))
  assert.truthy(#disk(path) <= 1)
end)

it("edit_file without a string new_string is refused and an empty string deletes the match", function()
  local path = seed("one two\n")
  for _, new in ipairs({ false, 3 }) do
    local ok, err = call("edit_file", { path = path, old_string = "one ", new_string = new or nil })
    assert.is_false(ok)
    assert.truthy(err:find("edit_file: new_string must be a string", 1, true), err)
    assert.equals("one two\n", disk(path))
  end
  assert.is_true((call("edit_file", { path = path, old_string = "one ", new_string = "" })))
  assert.equals("two\n", disk(path))
end)
