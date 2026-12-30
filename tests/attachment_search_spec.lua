vim.opt.rtp:prepend(vim.fn.getcwd())
local attachment_target = require("straps.protected_paths").attachment_target

describe("searches above the attachment store", function()
  local old, home, store
  before_each(function()
    old, home = vim.env.XDG_DATA_HOME, vim.fn.tempname()
    vim.env.XDG_DATA_HOME = home .. "/.local/share"
    store = vim.fn.stdpath("data") .. "/straps/attachments"
    vim.fn.mkdir(vim.fn.fnamemodify(store, ":h"), "p")
  end)

  after_each(function()
    vim.env.XDG_DATA_HOME = old
    vim.fn.delete(home, "rf")
  end)

  for _, name in ipairs({ "grep", "tree", "glob" }) do
    local function search(path)
      if name == "glob" then return attachment_target(name, { pattern = path .. "/**/*" }) end
      return attachment_target(name, { path = path, pattern = "needle" })
    end

    it("allows " .. name .. " from home before the store exists", function()
      assert.is_false(search(home))
    end)

    it("blocks " .. name .. " from home once the store exists", function()
      vim.fn.mkdir(store)
      assert.is_true(search(home))
    end)

    it("blocks " .. name .. " inside the store before creation", function()
      assert.is_true(search(store .. "/session"))
    end)
  end
end)
