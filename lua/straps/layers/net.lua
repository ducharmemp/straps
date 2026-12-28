-- straps/layers/net.lua — the NET layer: bounded, credential-free web fetch
-- (fetch_url) with its SSRF guard.
-- tools.lua registers the layer's prompt-fragment slot, fn.system_prompt_layer.net, which returns ''.

local M = {}

function M.register()
  local registry = require("straps.registry")
  local define = registry.define_default

  -- ---------------------------------------------------------------- fetch_url

  define({
    name = "tool.fetch_url",
    kind = "tool",
    capability = "net",
    doc = "Fetch an http(s) URL with curl using a timeout and byte cap. It sends"
      .. " no cookies or credentials, and it refuses a URL with userinfo (user:pass@host)."
      .. " The host must be a name made of A-Z a-z 0-9 . _ - or a bracketed IPv6 address,"
      .. " then an optional :port. Write an internationalized name in its xn-- form. An IPv6"
      .. " zone identifier is refused. An IPv4 address must be four decimal octets; other numeric"
      .. " forms (127.1, 0x7f.0.0.1, 2130706433) are refused. Hostnames are resolved first,"
      .. " internal addresses are refused, and curl connects only to the checked addresses."
      .. " No proxy is used, even when a proxy environment variable is set. Use for"
      .. " public docs or small artifacts, not secrets. Parameters: url (required);"
      .. " max_bytes (optional, default 200000, max 1000000); timeout_ms (optional,"
      .. " default 10000). Redirects are never followed: follow_redirects=true"
      .. " returns a refusal; read the Location header and fetch it with a"
      .. " second call. Failures (bad URL, internal host, DNS, missing curl) raise"
      .. " an error prefixed 'fetch_url: '.",
    input_schema = {
      type = "object",
      properties = {
        url = { type = "string", description = "http(s) URL to fetch." },
        max_bytes = { type = "integer", description = "Maximum body bytes (default 200000, max 1000000)." },
        timeout_ms = { type = "integer", description = "Timeout in milliseconds (default 10000)." },
        follow_redirects = { type = "boolean", description = "Deprecated safety flag. true returns a refusal; fetch each Location separately." },
      },
      required = { "url" },
    },
    source = [==[
return function(input, ctx)
  local url = input.url
  if type(url) ~= "string" or not url:match("^https?://") then
    error("fetch_url: url must start with http:// or https://", 0)
  end
  local net_address = require("straps.net_address")
  local function check_url(u)
    local authority = u:match("^https?://([^/?#]*)")
    if authority:find("@", 1, true) then
      return nil, "fetch_url: refusing a URL with userinfo (text before @ in the host part); fetch_url sends no credentials"
    end
    local literal, literal_port = authority:match("^%[([^%]]*)%](.*)$")
    local host, port = authority:match("^([A-Za-z0-9._-]+)(.*)$")
    if literal then host, port = literal, literal_port end
    if not host or (port ~= "" and not port:match("^:[0-9]+$")) then
      return nil, "fetch_url: refusing host part '" .. authority .. "': the host must be a bracketed IPv6 address or a name made of"
        .. " A-Z a-z 0-9 . _ - (write an internationalized name in its xn-- form), then an optional :port"
    end
    host = host:lower()
    local family = net_address.parse(host)
    if literal and family ~= "ipv6" then
      return nil, "fetch_url: refusing [" .. literal .. "]: not an IPv6 address (zone identifiers are not supported)"
    end
    if not literal and (host:sub(1, 1) == "-" or host:sub(-1) == ".") then
      return nil, "fetch_url: refusing host " .. host .. ": a host must not start with '-' or end with '.'"
    end
    if family then
      if net_address.internal(host) then
        return nil, "fetch_url: refusing to fetch an internal/loopback/link-local host (" .. host .. ")"
      end
      return true
    end
    local last_label = host:match("^.*%.(.*)$") or host
    if last_label:match("^[0-9]+$") or last_label:match("^0x") then
      return nil, "fetch_url: refusing numeric host " .. host .. ": write an IPv4 address as four decimal octets without leading zeros"
    end
    if host == "localhost" or host:match("%.localhost$") then
      return nil, "fetch_url: refusing to fetch an internal/loopback/link-local host (" .. host .. ")"
    end
    if not (ctx and ctx.await) then
      return nil, "fetch_url: requires a run ctx (ctx.await) to resolve " .. host
    end
    local r = ctx.await(function(resolve)
      local ok_req, req_err = pcall(vim.uv.getaddrinfo, host, nil, { socktype = "stream" }, function(e, a)
        resolve({ done = true, err = e, addresses = a })
      end)
      if not ok_req then
        resolve({ done = true, err = req_err })
        return
      end
      vim.defer_fn(function() resolve({ done = false }) end, 5000)
      if ctx.on_cancel then ctx.on_cancel(function() resolve({ done = false }) end) end
    end)
    local err, addresses = r and r.err, r and r.addresses
    if not (r and r.done) then return nil, "fetch_url: DNS lookup timed out for " .. host end
    if err or type(addresses) ~= "table" or #addresses == 0 then
      return nil, "fetch_url: could not resolve " .. host .. ": " .. tostring(err)
    end
    local pinned, seen = {}, {}
    for _, address in ipairs(addresses) do
      local text = address.addr
      local address_family = net_address.parse(text)
      if not address_family then
        return nil, "fetch_url: refusing unparseable address " .. tostring(text) .. " for " .. host
      end
      if net_address.internal(text) then
        return nil, "fetch_url: refusing internal address " .. text .. " for " .. host
      end
      if not seen[text] then
        seen[text] = true
        pinned[#pinned + 1] = address_family == "ipv6" and "[" .. text .. "]" or text
      end
    end
    local default_port = u:match("^https://") and "443" or "80"
    return true, nil, host .. ":" .. (port ~= "" and port:sub(2) or default_port) .. ":" .. table.concat(pinned, ",")
  end
  -- Curl cannot re-run our DNS policy before each redirect connection. Keep
  -- redirects manual so every destination gets a fresh confirmed, checked call.
  if input.follow_redirects then
    error("fetch_url: redirects are not followed automatically; inspect the Location header and fetch the destination separately", 0)
  end
  local ok_url, url_err, pin = check_url(url)
  if not ok_url then error(url_err, 0) end
  local curl = vim.fn.exepath("curl")
  if curl == "" then
    error("fetch_url: curl is not executable", 0)
  end
  local max_bytes = math.min(math.max(tonumber(input.max_bytes) or 200000, 1), 1000000)
  local timeout_ms = tonumber(input.timeout_ms) or 10000
  local cmd = { curl, "--disable", "--silent", "--show-error", "--include", "--globoff", "--proto", "=http,https", "--noproxy", "*",
    "--max-time", tostring(math.ceil(timeout_ms / 1000)) }
  if pin then cmd[#cmd + 1] = "--resolve"; cmd[#cmd + 1] = pin end
  cmd[#cmd + 1] = "--"; cmd[#cmd + 1] = url
  local chunks, n, capped, proc = {}, 0, false, nil
  local release = require("straps.registry").try_call("fn.subprocess_acquire", ctx,
    { tool = "fetch_url", bufnr = ctx.bufnr, cmd = url }) or function() end
  local res = ctx.await(function(resolve)
    local ok_spawn, spawned = pcall(vim.system, cmd, {
      text = true,
      timeout = timeout_ms,
      stdout = function(_, chunk)
        if not chunk or chunk == "" then return end
        if n >= max_bytes then capped = true; if proc then pcall(function() proc:kill(9) end) end; return end
        local keep = math.min(#chunk, max_bytes - n)
        chunks[#chunks + 1] = require("straps.state").utf8_cut(chunk, keep)
        n = n + keep
        if keep < #chunk then capped = true; if proc then pcall(function() proc:kill(9) end) end end
      end,
    }, function(out)
      release()
      resolve(out)
    end)
    if not ok_spawn then
      release()
      resolve({ code = -1, spawn_error = tostring(spawned) })
      return
    end
    proc = spawned
    if ctx.on_cancel then
      ctx.on_cancel(function()
        if proc then pcall(function() proc:kill(9) end) end
      end)
    end
  end)
  if res.spawn_error then
    error("fetch_url: could not spawn curl: " .. res.spawn_error, 0)
  end
  local body = table.concat(chunks)
  local lines = { "exit code: " .. tostring(res.code) }
  if capped then lines[#lines + 1] = "body truncated at " .. tostring(max_bytes) .. " bytes" end
  if res.stderr and res.stderr ~= "" then lines[#lines + 1] = "stderr:\n" .. res.stderr end
  lines[#lines + 1] = body
  return table.concat(lines, "\n")
end
]==],
  })
end

return M
