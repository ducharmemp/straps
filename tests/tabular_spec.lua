local script = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(script, ":p"), ":h:h")
vim.opt.runtimepath:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local tabular = require("straps.tabular")
local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")

local function write(name, text)
  local path = dir .. "/" .. name
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
  return path
end

local function scratch(lines)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  return buf
end

describe("straps.tabular", function()
  it("reports the decoder's reason for a JSON syntax error", function()
    local path = vim.fn.tempname()
    assert(vim.fn.writefile({ '[{"a":1},]' }, path) == 0)
    local rows, err = require("straps.tabular").read({ format = "json", path = path })
    assert.is_nil(rows)
    assert.matches("^invalid JSON: %S", err)
  end)

  it("reads exactly 10000 JSON rows", function()
    local path = vim.fn.tempname()
    assert(vim.fn.writefile({ "[" .. string.rep('{"a":1},', 9999) .. '{"a":1}]' }, path) == 0)
    local rows = assert(require("straps.tabular").read({ format = "json", path = path }))
    assert.are.equal(10000, #rows)
  end)

  it("writes a number as text with every significant digit", function()
    local text = require("straps.tabular").number_text
    assert.are.equal("123456789012343", text(123456789012343))
    assert.are.equal("1000000000000000", text(1e15))
    assert.are.equal("0.1", text(0.1))
    assert.are.equal("0.30000000000000004", text(0.1 + 0.2))
    assert.are.equal("-2.5", text(-2.5))
  end)

  it("trims a CSV number in time linear in its blanks and refuses blanks inside it", function()
    local tabular = require("straps.tabular")
    assert.are.equal(12.5, tabular.number(" \t12.5 \t", true))
    assert.is_nil(tabular.number("   ", true))
    local start = vim.uv.hrtime()
    assert.is_nil(tabular.number("1" .. string.rep(" ", 40000) .. "2", true))
    assert.is_nil(tabular.number(string.rep("1", 40000) .. "x", true))
    assert.is_nil(tabular.number(string.rep("1", 40000) .. ".5x", true))
    assert.are.equal(1, tabular.number("1" .. string.rep(" ", 40000), true))
    assert.is_true((vim.uv.hrtime() - start) / 1e6 < 200)
  end)

  it("reads CSV rows as string-valued objects with the origin", function()
    local path = write("a.csv", 'name,n\n"a, b",1\nc,2\n')
    local rows, origin = tabular.read({ format = "csv", path = path })
    assert.are.same({ { name = "a, b", n = "1" }, { name = "c", n = "2" } }, rows)
    assert.are.equal(path, origin)
  end)

  it("reads JSON rows with typed values", function()
    local path = write("a.json", '[{"name":"a","n":1.5},{"name":"b","n":null}]')
    local rows = tabular.read({ format = "json", path = path })
    assert.are.equal(1.5, rows[1].n)
    assert.are.equal("b", rows[2].name)
  end)

  it("returns CSV header order and JSON first-seen key order", function()
    local _, _, csv_columns = tabular.read({ format = "csv", path = write("order.csv", "z,a,m\n1,2,3\n") })
    assert.are.same({ "z", "a", "m" }, csv_columns)
    local _, _, json_columns = tabular.read({ format = "json",
      path = write("order.json", '[{"z":1,"nest":{"q":1},"a":2},{"a":3,"m":4}]') })
    assert.are.same({ "z", "nest", "a", "m" }, json_columns)
  end)

  it("reads a buffer line range and names it in the origin", function()
    local buf = scratch({ "junk", "k,v", "x,1", "tail" })
    local rows, origin = tabular.read({ format = "csv", bufnr = buf, start_line = 2, end_line = 3 })
    assert.are.same({ { k = "x", v = "1" } }, rows)
    assert.are.equal(("buffer %d:2-3"):format(buf), origin)
  end)

  it("prefers a loaded buffer over the file on disk", function()
    local path = write("b.csv", "k\ndisk\n")
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "buffer" })
    local rows = tabular.read({ format = "csv", path = path })
    assert.are.equal("buffer", rows[1].k)
  end)

  local refusals = {
    { "format", { format = "tsv", path = "x" }, "source format must be csv or json" },
    { "both path and bufnr", { format = "csv", path = "x", bufnr = 1 }, "source needs exactly one of path or bufnr" },
    { "neither path nor bufnr", { format = "csv" }, "source needs exactly one of path or bufnr" },
    { "empty path", { format = "csv", path = "" }, "invalid source path" },
    { "fractional bufnr", { format = "csv", bufnr = 1.5 }, "invalid source bufnr" },
    { "zero start_line", { format = "csv", bufnr = 1, start_line = 0 }, "invalid source line range" },
    { "directory", { format = "csv", path = dir }, "source path must be a regular file" },
    { "line range on a file", { format = "csv", path = "/nonexistent/x.csv", start_line = 1 }, "line range requires a loaded buffer" },
    { "an unloaded bufnr", { format = "csv", bufnr = 99999 }, "source buffer must be loaded and valid" },
    { "a path with a NUL byte", { format = "csv", path = "a\0b" }, "invalid source path" },
    { "a bufnr above 2147483647", { format = "csv", bufnr = 2147483648 }, "invalid source bufnr" },
  }
  for _, case in ipairs(refusals) do
    it("refuses " .. case[1], function()
      local rows, err = tabular.read(case[2])
      assert.is_nil(rows)
      assert.are.equal(case[3], err)
    end)
  end

  local parse_refusals = {
    { "duplicate CSV headers", "csv", "a,a\n1,2\n", "CSV headers must be non-empty and unique" },
    { "an empty CSV header", "csv", "a,\n1,2\n", "CSV headers must be non-empty and unique" },
    { "text after a closing CSV quote", "csv", 'a\n"x"y\n', "invalid CSV quoting in row 1" },
    { "a quote inside an unquoted CSV field", "csv", 'a\n1\nx"y\n', "invalid CSV quoting in row 2" },
    { "a quote inside a CSV header", "csv", 'a"b\n1\n', "invalid CSV quoting in the header" },
    { "a JSON number with a leading zero", "json", '[{"a":01}]', "invalid JSON value" },
    { "a JSON NaN", "json", '[{"a":NaN}]', "invalid JSON value" },
    { "a JSON object in place of an array", "json", '{}', "JSON must be an array of row objects" },
    { "a bare carriage return", "csv", "a\r1\n", "invalid CSV line ending" },
    { "empty CSV text", "csv", "", "CSV needs a header" },
    { "a raw control character in a JSON string", "json", "[{\"a\":\"x\ty\"}]", "invalid control character in JSON string" },
    { "ragged CSV rows", "csv", "a,b\n1\n", "CSV row 1 has 1 field; the header has 2" },
    { "a long CSV row", "csv", "a\n1,2,3\n", "CSV row 1 has 3 fields; the header has 1" },
    { "unterminated quotes", "csv", 'a\n"x\n', "unterminated CSV quote" },
    { "header-only CSV", "csv", "a,b\n", "source contains no data rows" },
    { "NUL bytes", "csv", "a\n\0\n", "source contains a NUL byte" },
    { "duplicate JSON keys", "json", '[{"a":1,"a":2}]', "duplicate JSON object key" },
    { "a JSON object at the top", "json", '{"a":1}', "JSON must be an array of row objects" },
    { "JSON array rows", "json", "[[1]]", "JSON rows must be objects" },
  }
  for i, case in ipairs(parse_refusals) do
    it("refuses " .. case[1], function()
      local path = write(("p%d.%s"):format(i, case[2]), case[3])
      local rows, err = tabular.read({ format = case[2], path = path })
      assert.is_nil(rows)
      assert.are.equal(case[4], err)
    end)
  end

  it("refuses a file over the size limit", function()
    local path = write("big.csv", "a\n" .. string.rep("1\n", tabular.MAX_BYTES / 2))
    local rows, err = tabular.read({ format = "csv", path = path })
    assert.is_nil(rows)
    assert.are.equal("source exceeds 1048576 bytes", err)
  end)

  it("refuses more than 10000 data rows and accepts exactly 10000", function()
    local rows, err = tabular.read({ format = "csv", path = write("many.csv", "a\n" .. string.rep("1\n", 10001)) })
    assert.is_nil(rows)
    assert.are.equal("source exceeds 10000 rows", err)
    rows = tabular.read({ format = "csv", path = write("max.csv", "a\n" .. string.rep("1\n", 10000)) })
    assert.are.equal(10000, #rows)
    rows, err = tabular.read({ format = "json", path = write("many.json", "[" .. string.rep("{},", 10000) .. "{}]") })
    assert.is_nil(rows)
    assert.are.equal("source exceeds 10000 rows", err)
  end)

  it("counts a last CSV row without a trailing newline toward the row limit", function()
    local rows, err = tabular.read({ format = "csv", path = write("many_open.csv", "a\n" .. string.rep("1\n", 10000) .. "1") })
    assert.is_nil(rows)
    assert.are.equal("source exceeds 10000 rows", err)
  end)

  it("refuses a buffer line range that ends before it starts or past the end", function()
    local buf = scratch({ "a", "1", "2" })
    assert.are.same({ nil, "invalid source line range" }, { tabular.read({ format = "csv", bufnr = buf, start_line = 3, end_line = 2 }) })
    assert.are.same({ nil, "invalid source line range" }, { tabular.read({ format = "csv", bufnr = buf, end_line = 9 }) })
  end)

  it("refuses a buffer over the size limit", function()
    local buf = scratch({ "a", string.rep("x", tabular.MAX_BYTES) })
    assert.are.same({ nil, "source exceeds 1048576 bytes" }, { tabular.read({ format = "csv", bufnr = buf }) })
  end)

  it("refuses a file it cannot open and escapes control characters in the reason", function()
    local path = write("locked\tfile.csv", "a\n1\n")
    vim.uv.fs_chmod(path, 0)
    local rows, err = tabular.read({ format = "csv", path = path })
    vim.uv.fs_chmod(path, 420)
    assert.is_nil(rows)
    assert.matches("^cannot open source: EACCES", err)
    assert.is_nil(err:find("\t", 1, true))
    assert.truthy(err:find("locked\\x09file.csv", 1, true))
  end)

  it("records only row-level JSON keys, decoded, in first-seen order", function()
    local text = '[{"a":{"b":{"c":1}},"d":[{"e":1},[{"f":2}]],"g":"h:i"},{"q\\"r":1,"1":2,"":3}]'
    local rows, _, columns = tabular.read({ format = "json", path = write("keys.json", text) })
    assert.are.equal(2, #rows)
    assert.are.same({ "a", "d", "g", 'q"r', "1", "" }, columns)
  end)

  it("drops a UTF-8 byte-order mark at the start of the source", function()
    local rows, _, columns = tabular.read({ format = "csv", path = write("bom.csv", "\239\187\191a,b\n1,2\n") })
    assert.are.same({ "a", "b" }, columns)
    assert.are.equal("1", rows[1].a)
    rows = tabular.read({ format = "json", path = write("bom.json", '\239\187\191[{"a":1}]') })
    assert.are.equal(1, rows[1].a)
  end)

  it("returns JSON null as vim.NIL and lists its key", function()
    local rows, _, columns = tabular.read({ format = "json", path = write("null.json", '[{"a":null,"b":1}]') })
    assert.are.equal(vim.NIL, rows[1].a)
    assert.are.same({ "a", "b" }, columns)
  end)

  it("validates source fields without reading and checks column names", function()
    assert.is_true(tabular.validate({ format = "csv", path = "/nonexistent/x.csv" }))
    local ok, err = tabular.validate({ format = "csv" })
    assert.is_falsy(ok)
    assert.are.equal("source needs exactly one of path or bufnr", err)
    assert.is_true(tabular.column_name("n"))
    assert.is_false(tabular.column_name(""))
    assert.is_false(tabular.column_name("a\tb"))
  end)

  it("escapes control characters in the origin", function()
    local buf = scratch({ "a", "1" })
    vim.api.nvim_buf_set_name(buf, dir .. "/odd\tname.csv")
    local _, origin = tabular.read({ format = "csv", path = dir .. "/odd\tname.csv" })
    assert.are.equal(dir .. "/odd\\x09name.csv:1-2", origin)
  end)

  it("parses numbers for CSV strings and passes JSON numbers through", function()
    assert.are.equal(2.5, tabular.number(" 2.5 ", true))
    assert.is_nil(tabular.number("0x10", true))
    assert.are.equal(3, tabular.number(3, false))
    assert.is_nil(tabular.number("3", false))
    assert.is_nil(tabular.number(math.huge, false))
  end)
end)
