local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
local permission, api, uv = require("straps.image_permission"), vim.api, vim.uv
local confirm, stdpath = vim.fn.confirm, vim.fn.stdpath
local ctx, dir, path, dest, answer, prompt, calls, action
local function await(start)
  local result
  start(function(...) result = { ... } end)
  if not vim.wait(2000, function() return result ~= nil end) then error("worker timeout") end
  return unpack(result)
end
local function acquire(file) return permission.acquire(ctx, { path = file or path }, dest) end
local function refusal(fn)
  local ok, err = pcall(fn)
  return not ok and tostring(err):match("Image [^\n]+$") or "unexpected result"
end

describe("persistent image permission", function()
  before_each(function()
    dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    dir = uv.fs_realpath(dir)
    path = dir .. "/first.png"
    vim.fn.writefile({ "first" }, path, "b")
    ctx = { bufnr = api.nvim_create_buf(false, true), await = await, cancelled = function() return false end }
    dest = { provider = "vendor", endpoint = "https://endpoint", route = "api-key", model = "vision", account_identity = "account" }
    answer, calls, prompt, action = 2, 0, nil, nil
    vim.fn.confirm = function(text)
      prompt, calls = text, calls + 1
      if action then action() end
      return answer
    end
  end)
  after_each(function()
    vim.fn.confirm, vim.fn.stdpath = confirm, stdpath
    api.nvim_buf_delete(ctx.bufnr, { force = true })
    vim.fn.delete(dir, "rf")
  end)
  it("asks about the destination and repeated use", function()
    local raw, name = acquire()
    assert.equals("first", raw)
    assert.equals("first.png", name)
    for _, part in ipairs({ "private copy on disk", "Scratch sessions keep it in memory", "each request until you release",
      "vendor / vision / api-key (https://endpoint)", path }) do
      assert.is_truthy(prompt:find(part, 1, true))
    end
    answer = 1
    assert.equals("Image permission denied", refusal(acquire))
  end)
  it("limits a file grant to the path, account and buffer lifetime", function()
    answer = 3
    local _, _, remember = acquire()
    answer = 1
    assert.equals("Image permission denied", refusal(acquire))
    remember()
    vim.fn.writefile({ "second" }, path, "b")
    assert.equals("second", acquire())
    local other = dir .. "/other.png"
    vim.fn.writefile({ "other" }, other, "b")
    assert.equals("Image permission denied", refusal(function() acquire(other) end))
    dest.account_identity = "other"
    assert.equals("Image permission denied", refusal(acquire))
    dest.account_identity = "account"
    api.nvim_exec_autocmds("BufUnload", { buffer = ctx.bufnr })
    assert.equals("Image permission denied", refusal(acquire))
  end)
  it("keeps directory grants out of subdirectories and replay", function()
    answer = 4
    local _, _, remember = acquire()
    answer = 1
    assert.equals("Image permission denied", refusal(acquire))
    remember()
    vim.fn.writefile({ "other" }, dir .. "/other", "b")
    assert.equals("other", acquire(dir .. "/other"))
    vim.fn.mkdir(dir .. "/sub")
    vim.fn.writefile({ "nested" }, dir .. "/sub/file", "b")
    assert.equals("Image permission denied", refusal(function() acquire(dir .. "/sub/file") end))
    local function renew() return permission.renew(ctx, { filename = "first.png", receipt = "receipt-42" }, dest) end
    assert.equals("Image permission denied", refusal(renew))
    answer = 2
    assert.is_true(renew())
    assert.is_truthy(prompt:find("receipt-42", 1, true))
  end)
  it("rejects replacement during consent and discards the pending grant", function()
    answer = 3
    action = function()
      uv.fs_rename(path, path .. ".old")
      vim.fn.writefile({ "other" }, path, "b")
    end
    assert.equals("Image file changed or failed safety checks", refusal(acquire))
    action, answer = nil, 1
    assert.equals("Image permission denied", refusal(acquire))
  end)
  it("requires fresh consent for producer bytes and escapes the display name", function()
    local function produce() return permission.acquire(ctx, { bytes = "a\0b", filename = "name\nfile" }, dest) end
    assert.equals("a\0b", produce())
    assert.is_truthy(prompt:find("name\\x0Afile", 1, true))
    answer = 3
    assert.equals("Image permission denied", refusal(produce))
  end)
  it("rejects an interrupted approval", function()
    action = function() ctx.cancelled = function() return true end end
    assert.equals("Image request stopped", refusal(acquire))
  end)
  it("rejects links, directories, oversized files and the private store before asking", function()
    uv.fs_symlink(path, dir .. "/link")
    uv.fs_symlink(dir, dir .. "/alias")
    local big = dir .. "/big"
    local fd = uv.fs_open(big, "w", 384)
    uv.fs_ftruncate(fd, require("straps.png").MAX_BYTES + 1)
    uv.fs_close(fd)
    local store = dir .. "/straps/attachments"
    vim.fn.mkdir(store, "p")
    vim.fn.writefile({ "private" }, store .. "/image", "b")
    vim.fn.stdpath = function(key) return key == "data" and dir or stdpath(key) end
    for _, name in ipairs({ dir .. "/link", dir .. "/alias/first.png", dir, big, store .. "/image" }) do
      assert.equals("Image file changed or failed safety checks", refusal(function() acquire(name) end), name)
    end
    uv.fs_link(path, dir .. "/hard")
    assert.equals("Image file changed or failed safety checks", refusal(acquire))
    assert.equals(0, calls)
  end)
end)
