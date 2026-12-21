-- tests/fetch_url_spec.lua — tool.fetch_url's address check, authority grammar and curl DNS pin.
--   busted tests/fetch_url_spec.lua
-- No network and no DNS lookup: vim.uv.getaddrinfo and vim.system are stubbed in every case.

local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local registry = require("straps.registry")
local net_address = require("straps.net_address")
require("straps.tools").register()

local ctx = {
  await = function(fn)
    local result
    fn(function(r) result = r end)
    vim.wait(5000, function() return result ~= nil end)
    return result
  end,
}

local function fetch(url, addresses)
  local saved = { dns = vim.uv.getaddrinfo, system = vim.system, exepath = vim.fn.exepath }
  local seen = { lookups = {}, commands = {} }
  vim.fn.exepath = function() return "/stub/curl" end
  vim.uv.getaddrinfo = function(host, _, _, callback)
    seen.lookups[#seen.lookups + 1] = host
    local list = {}
    for _, addr in ipairs(addresses or { "93.184.216.34" }) do list[#list + 1] = { addr = addr } end
    callback(nil, list)
    return {}
  end
  vim.system = function(cmd, _, on_exit)
    seen.commands[#seen.commands + 1] = cmd
    on_exit({ code = 0, stderr = "" })
    return { kill = function() end }
  end
  local ok, result = pcall(registry.call, "tool.fetch_url", { url = url }, ctx)
  vim.uv.getaddrinfo, vim.system, vim.fn.exepath = saved.dns, saved.system, saved.exepath
  seen.ok, seen.result = ok, result
  return seen
end

local function option_value(cmd, flag)
  for i, arg in ipairs(cmd) do
    if arg == flag then return cmd[i + 1] end
  end
end

local function has_flag(cmd, flag)
  return vim.tbl_contains(cmd, flag)
end

local function assert_refused(url, message, lookups)
  local seen = fetch(url)
  assert.is_false(seen.ok, url .. " was not refused")
  assert.truthy(tostring(seen.result):find(message, 1, true), url .. ": " .. tostring(seen.result))
  assert.are.equal(0, #seen.commands, url .. " reached curl")
  assert.are.equal(lookups or 0, #seen.lookups, url .. " lookup count")
end

local INTERNAL = "fetch_url: refusing to fetch an internal/loopback/link-local host ("
local NUMERIC = "fetch_url: refusing numeric host "
local GRAMMAR = "fetch_url: refusing host part '"

describe("fetch_url refuses internal address literals", function()
  for _, case in ipairs({
    { "http://[::ffff:127.0.0.1]/", "::ffff:127.0.0.1" },
    { "http://[::ffff:7f00:1]/", "::ffff:7f00:1" },
    { "http://[0:0:0:0:0:0:0:1]/", "0:0:0:0:0:0:0:1" },
    { "http://[::]/", "::" },
    { "http://[64:ff9b::a00:1]/", "64:ff9b::a00:1" },
    { "http://[ff02::1]/", "ff02::1" },
    { "http://[fe80::1]/", "fe80::1" },
    { "http://[FD00::1]:8080/", "fd00::1" },
    { "http://100.100.100.100/", "100.100.100.100" },
    { "http://198.18.0.1/", "198.18.0.1" },
    { "http://198.19.255.255/", "198.19.255.255" },
    { "http://224.0.0.1/", "224.0.0.1" },
    { "http://255.255.255.255/", "255.255.255.255" },
    { "http://0.0.0.0/", "0.0.0.0" },
  }) do
    it(case[1], function() assert_refused(case[1], INTERNAL .. case[2] .. ")") end)
  end
end)

describe("fetch_url refuses numeric hosts that are not four decimal octets", function()
  for _, host in ipairs({ "0177.0.0.1", "127.1", "2130706433", "0x7f.0.0.1", "0X7F.0.0.1", "1500000000", "example.0x10", "256.1.1.1" }) do
    it(host, function() assert_refused("http://" .. host .. "/", NUMERIC .. host:lower() .. ":") end)
  end
end)

describe("fetch_url refuses a host part outside the grammar", function()
  for _, url in ipairs({
    "http://１２７.0.0.1/",
    "http://127。0。0。1/",
    "http://münchen.de/",
    "http:///x",
    "http://:80/",
    "http://example.com:/",
    "http://example.com:8a/",
    "http://exa mple.com/",
    "http://example.com\\x/",
    "http://[::1]x/",
  }) do
    it(url, function() assert_refused(url, GRAMMAR) end)
  end

  it("a zone identifier", function()
    assert_refused("http://[::1%25lo]/", "fetch_url: refusing [::1%25lo]: not an IPv6 address")
  end)

  it("a bracketed IPv4 address", function()
    assert_refused("http://[127.0.0.1]/", "fetch_url: refusing [127.0.0.1]: not an IPv6 address")
  end)

  it("a trailing dot", function()
    assert_refused("http://example.com./", "fetch_url: refusing host example.com.: a host must not start with '-' or end with '.'")
  end)

  it("a leading hyphen", function()
    assert_refused("http://-a.example/", "fetch_url: refusing host -a.example: a host must not start with '-' or end with '.'")
  end)

  it("userinfo", function()
    assert_refused("http://a@example.com/", "fetch_url: refusing a URL with userinfo")
    assert_refused("http://user:pass@93.184.216.34/", "fetch_url: refusing a URL with userinfo")
  end)
end)

describe("fetch_url pins curl to the checked addresses", function()
  it("accepts an underscore host", function()
    local seen = fetch("http://my_bucket.example/")
    assert.is_true(seen.ok, tostring(seen.result))
    assert.are.same({ "my_bucket.example" }, seen.lookups)
    assert.are.equal(1, #seen.commands)
    assert.are.equal("my_bucket.example:80:93.184.216.34", option_value(seen.commands[1], "--resolve"))
  end)

  it("accepts an xn-- host", function()
    local seen = fetch("http://xn--mnchen-3ya.de/")
    assert.is_true(seen.ok, tostring(seen.result))
    assert.are.equal(1, #seen.commands)
    assert.are.equal("xn--mnchen-3ya.de:80:93.184.216.34", option_value(seen.commands[1], "--resolve"))
  end)

  it("passes every address of a host whose name starts with fd, with the https port", function()
    local seen = fetch("https://fdic.example/path?q=1", { "93.184.216.34", "2606:2800::1", "93.184.216.34" })
    assert.is_true(seen.ok, tostring(seen.result))
    assert.are.same({ "fdic.example" }, seen.lookups)
    assert.are.equal(1, #seen.commands)
    local cmd = seen.commands[1]
    assert.are.equal("fdic.example:443:93.184.216.34,[2606:2800::1]", option_value(cmd, "--resolve"))
    assert.are.equal("*", option_value(cmd, "--noproxy"))
    assert.are.equal("=http,https", option_value(cmd, "--proto"))
    assert.is_true(has_flag(cmd, "--globoff"))
    assert.are.equal("--", cmd[#cmd - 1])
    assert.are.equal("https://fdic.example/path?q=1", cmd[#cmd])
  end)

  it("accepts a host whose name starts with fe8", function()
    local seen = fetch("http://fe80.example/")
    assert.is_true(seen.ok, tostring(seen.result))
    assert.are.equal("fe80.example:80:93.184.216.34", option_value(seen.commands[1], "--resolve"))
  end)

  it("uses the URL's port and the lowercased host", function()
    local seen = fetch("http://Docs.Example:8080/x")
    assert.is_true(seen.ok, tostring(seen.result))
    assert.are.same({ "docs.example" }, seen.lookups)
    assert.are.equal("docs.example:8080:93.184.216.34", option_value(seen.commands[1], "--resolve"))
  end)

  it("passes no pin for a public address literal and still disables the proxy", function()
    for _, url in ipairs({ "http://93.184.216.34/x", "http://[2606:2800::1]:8080/x" }) do
      local seen = fetch(url)
      assert.is_true(seen.ok, tostring(seen.result))
      assert.are.equal(0, #seen.lookups)
      assert.are.equal(1, #seen.commands)
      assert.is_nil(option_value(seen.commands[1], "--resolve"))
      assert.are.equal("*", option_value(seen.commands[1], "--noproxy"))
      assert.is_true(has_flag(seen.commands[1], "--globoff"))
    end
  end)

  it("refuses a host with one internal address among public ones", function()
    local seen = fetch("http://mixed.example/", { "93.184.216.34", "::ffff:10.0.0.1", "2606:2800::1" })
    assert.is_false(seen.ok)
    assert.are.equal("fetch_url: refusing internal address ::ffff:10.0.0.1 for mixed.example", seen.result)
    assert.are.equal(0, #seen.commands)
  end)

  it("refuses a host whose address text does not parse", function()
    for _, text in ipairs({ "fe80::1%eth0", "93.184.216.034", "not-an-address" }) do
      local seen = fetch("http://odd.example/", { "93.184.216.34", text })
      assert.is_false(seen.ok)
      assert.are.equal("fetch_url: refusing unparseable address " .. text .. " for odd.example", seen.result)
      assert.are.equal(0, #seen.commands)
    end
  end)

  it("refuses localhost names without a lookup", function()
    assert_refused("http://localhost/", INTERNAL .. "localhost)")
    assert_refused("http://a.LOCALHOST:8080/", INTERNAL .. "a.localhost)")
  end)
end)

describe("net_address.parse", function()
  local function bytes_of(text)
    local family, bytes = net_address.parse(text)
    return family, bytes and table.concat(bytes, ".")
  end

  for _, case in ipairs({
    { "0.0.0.0", "ipv4", "0.0.0.0" },
    { "93.184.216.34", "ipv4", "93.184.216.34" },
    { "255.255.255.255", "ipv4", "255.255.255.255" },
    { "::", "ipv6", "0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0" },
    { "::1", "ipv6", "0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.1" },
    { "1::", "ipv6", "0.1.0.0.0.0.0.0.0.0.0.0.0.0.0.0" },
    { "2606:2800::1", "ipv6", "38.6.40.0.0.0.0.0.0.0.0.0.0.0.0.1" },
    { "1:2:3:4:5:6:7:8", "ipv6", "0.1.0.2.0.3.0.4.0.5.0.6.0.7.0.8" },
    { "1:2:3:4:5:6:7::", "ipv6", "0.1.0.2.0.3.0.4.0.5.0.6.0.7.0.0" },
    { "::2:3:4:5:6:7:8", "ipv6", "0.0.0.2.0.3.0.4.0.5.0.6.0.7.0.8" },
    { "FE80::ABCD", "ipv6", "254.128.0.0.0.0.0.0.0.0.0.0.0.0.171.205" },
    { "::ffff:127.0.0.1", "ipv6", "0.0.0.0.0.0.0.0.0.0.255.255.127.0.0.1" },
    { "::ffff:7f00:1", "ipv6", "0.0.0.0.0.0.0.0.0.0.255.255.127.0.0.1" },
    { "64:ff9b::10.0.0.1", "ipv6", "0.100.255.155.0.0.0.0.0.0.0.0.10.0.0.1" },
    { "1:2:3:4:5:6:1.2.3.4", "ipv6", "0.1.0.2.0.3.0.4.0.5.0.6.1.2.3.4" },
  }) do
    it("accepts " .. case[1], function()
      local family, bytes = bytes_of(case[1])
      assert.are.equal(case[2], family)
      assert.are.equal(case[3], bytes)
    end)
  end

  for _, text in ipairs({
    "", "1.2.3", "1.2.3.4.5", "01.2.3.4", "1.2.3.04", "00.0.0.0", "256.1.1.1", "1.2.3.1000", "1.2.3.-4", "1.2.3.4 ", " 1.2.3.4", "1.2.3.a",
    "0x7f.0.0.1", "127.1", "2130706433", "１２７.0.0.1", ":", ":::", "1:::2", "::1::", "1::2::3", "1:2:3:4:5:6:7", "1:2:3:4:5:6:7:8:9",
    "1:2:3:4:5:6:7:8::", "::1:2:3:4:5:6:7:8", ":1:2:3:4:5:6:7:8", "1:2:3:4:5:6:7:8:", "12345::1", "g::1", "::1%lo", "::1%25lo", "[::1]",
    "1.2.3.4::", "::1.2.3.4:5", "::ffff:01.2.3.4", "::ffff:1.2.3", "1:2:3:4:5:6:7:1.2.3.4", "1:2:3:4:5:1.2.3.4", "localhost",
  }) do
    it("rejects '" .. text .. "'", function() assert.is_nil(net_address.parse(text)) end)
  end

  it("rejects a value that is not a string", function()
    assert.is_nil(net_address.parse(nil))
    assert.is_nil(net_address.parse(2130706433))
  end)
end)

describe("net_address.internal", function()
  for _, text in ipairs({
    "0.1.2.3", "10.255.0.1", "100.64.0.0", "100.127.255.255", "127.0.0.1", "169.254.169.254", "172.16.0.1", "172.31.255.255", "192.168.0.1",
    "198.18.0.0", "198.19.255.255", "224.0.0.0", "240.0.0.1", "255.255.255.255", "::", "::1", "fc00::1", "fdff::1", "fe80::1", "febf::1",
    "ff00::1", "ffff::1", "::ffff:10.0.0.1", "::ffff:a00:1", "::ffff:169.254.169.254", "64:ff9b::7f00:1", "64:ff9b::192.168.0.1",
  }) do
    it("is true for " .. text, function() assert.is_true(net_address.internal(text)) end)
  end

  for _, text in ipairs({
    "1.0.0.1", "9.255.255.255", "11.0.0.0", "100.63.255.255", "100.128.0.0", "126.255.255.255", "128.0.0.1", "169.253.0.1", "169.255.0.1",
    "172.15.255.255", "172.32.0.0", "192.167.0.1", "192.169.0.1", "198.17.255.255", "198.20.0.0", "223.255.255.255", "93.184.216.34",
    "::2", "2606:2800::1", "fbff::1", "fe7f::1", "fec0::1", "::ffff:93.184.216.34", "64:ff9b::5db8:d822", "64:ff9b:1::a00:1",
  }) do
    it("is false for " .. text, function() assert.is_false(net_address.internal(text)) end)
  end

  it("is nil for text that does not parse", function()
    assert.is_nil(net_address.internal("127.1"))
    assert.is_nil(net_address.internal("fe80::1%eth0"))
  end)
end)

describe("fetch_url order of checks", function()
  it("refuses follow_redirects before any lookup", function()
    local saved, lookups = vim.uv.getaddrinfo, 0
    vim.uv.getaddrinfo = function() lookups = lookups + 1 end
    local ok, err = pcall(registry.call, "tool.fetch_url", { url = "http://redirect.example/", follow_redirects = true }, ctx)
    vim.uv.getaddrinfo = saved
    assert.is_false(ok)
    assert(tostring(err):find("redirects are not followed", 1, true), tostring(err))
    assert.equal(0, lookups)
  end)

  it("classifies the last label of a 20000-byte host in under a second", function()
    local started = vim.uv.hrtime()
    local seen = fetch("http://" .. ("a"):rep(20000) .. ".7/")
    assert.is_false(seen.ok)
    assert(tostring(seen.result):find("refusing numeric host", 1, true))
    assert(vim.uv.hrtime() - started < 1e9)
  end)
end)
