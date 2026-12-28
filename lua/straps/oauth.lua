local M = {}

M.AUTHORIZE_URL = "https://auth.openai.com/api/accounts/authorize"
M.TOKEN_URL = "https://auth.openai.com/api/accounts/oauth/token"
M.RESOURCE = "https://api.openai.com/v1"
M.API_ORIGIN = "https://api.openai.com"
M.REDIRECT_PORT = 1455
M.REDIRECT_HOSTS = { "127.0.0.1" }
M.CODEX_REDIRECT_HOSTS = { "127.0.0.1", "::1" }
M.REDIRECT_ORIGIN = "http://127.0.0.1:" .. M.REDIRECT_PORT
M.LOGIN_FILE = "openai_oauth.json"
M.REDIRECT_PATH = "/auth/callback"
M.REDIRECT_URI = M.REDIRECT_ORIGIN .. M.REDIRECT_PATH
M.DYNAMIC_CLIENT_ID = "dynamic_agent_client"
M.AGENT_NAME_HINT = "straps"
M.DIRECT_TOKEN_SCOPE = "chatgpt.tokens.use.direct"
M.SCOPE = "openid profile email offline_access resource.invoke " .. M.DIRECT_TOKEN_SCOPE
M.EXPIRY_MARGIN_MS = 3 * 60 * 1000
M.REFRESH_WINDOW_MS = 5 * 60 * 1000
M.LOGIN_TTL_MS = 15 * 60 * 1000
M.LOCK_STALE_MS = 20 * 1000
M.LOCK_DEADLINE_MS = 30 * 1000
M.CALLBACK_MAX_HEADER = 64 * 1024
M.CALLBACK_MAX_CLIENTS = 16
M.CALLBACK_IDLE_MS = 5000
M.CALLBACK_EXPIRY_CHECK_MS = 1000

M.CODEX_AUTHORIZE_URL = "https://auth.openai.com/oauth/authorize"
M.CODEX_TOKEN_URL = "https://auth.openai.com/oauth/token"
M.CODEX_CLIENT_ID = "app_EMoamEEZ73f0CkXaXp7hrann"
M.CODEX_REDIRECT_ORIGIN = "http://localhost:" .. M.REDIRECT_PORT
M.CODEX_REDIRECT_URI = M.CODEX_REDIRECT_ORIGIN .. M.REDIRECT_PATH
M.CODEX_SCOPE = "openid profile email offline_access"
M.CODEX_LOGIN_FILE = "openai_codex.json"
M.CODEX_BASE_URL = "https://chatgpt.com/backend-api"
M.CODEX_ORIGINATOR = "straps"
M.CODEX_CLIENT_VERSION = "1.180.0"
M.JWT_AUTH_CLAIM = "https://api.openai.com/auth"
local LEVELS_TO_ULTRA = { "low", "medium", "high", "xhigh", "max", "ultra" }
local LEVELS_TO_MAX = { "low", "medium", "high", "xhigh", "max" }
M.CODEX_MODELS = {
  { id = "gpt-6.1-sol", label = "GPT-6.1 Sol", context = 500000, reasoning = true, supported_reasoning_levels = LEVELS_TO_ULTRA },
  { id = "gpt-6.1-terra", label = "GPT-6.1 Terra", context = 500000, reasoning = true, supported_reasoning_levels = LEVELS_TO_ULTRA },
  { id = "gpt-6-astra", label = "GPT-6 Astra", context = 272000, reasoning = true, supported_reasoning_levels = LEVELS_TO_ULTRA },
  { id = "gpt-6-sol", label = "GPT-6 Sol", context = 272000, reasoning = true, supported_reasoning_levels = LEVELS_TO_ULTRA },
  { id = "gpt-6-luna", label = "GPT-6 Luna", context = 272000, reasoning = true, supported_reasoning_levels = LEVELS_TO_MAX },
  { id = "gpt-5.6-luna", label = "GPT-5.6 Luna", context = 272000, reasoning = true, supported_reasoning_levels = LEVELS_TO_MAX },
  { id = "gpt-5.6-sol", label = "GPT-5.6 Sol", context = 272000, reasoning = true, supported_reasoning_levels = LEVELS_TO_ULTRA },
  { id = "gpt-5.6-terra", label = "GPT-5.6 Terra", context = 272000, reasoning = true, supported_reasoning_levels = LEVELS_TO_ULTRA },
}
M.REASONING_LEVEL_ORDER = { "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra" }

M.pending_login = nil
M.pending_codex_login = nil

function M.now_ms()
  local sec, usec = vim.uv.gettimeofday()
  return sec * 1000 + math.floor(usec / 1000)
end

function M.flatten_levels(list)
  if type(list) ~= "table" then return nil end
  local out = {}
  for _, item in ipairs(list) do
    local level = type(item) == "table" and item.effort or item
    if type(level) == "string" and level ~= "" then out[#out + 1] = level end
  end
  return #out > 0 and out or nil
end

function M.codex_levels(entry)
  if type(entry) ~= "table" then return nil end
  local own = M.flatten_levels(entry.supported_reasoning_levels)
  if own then return own end
  for _, m in ipairs(M.CODEX_MODELS) do
    if m.id == entry.id then return M.flatten_levels(m.supported_reasoning_levels) end
  end
  return nil
end

function M.lowest_level(levels)
  if type(levels) ~= "table" or #levels == 0 then return nil end
  local present = {}
  for _, level in ipairs(levels) do present[level] = true end
  for _, level in ipairs(M.REASONING_LEVEL_ORDER) do
    if present[level] then return level end
  end
  return levels[1]
end

-- The XDG spec says to ignore a relative $XDG_CONFIG_HOME; a relative
-- $HOME is ignored too, so the store never lands in the working directory.
local function absolute(path)
  return path and path ~= "" and vim.startswith(path, "/") and path or nil
end

function M.config_dir()
  local config_home = absolute(vim.env.XDG_CONFIG_HOME)
  if not config_home then
    local home = absolute(vim.env.HOME)
    config_home = home and (home .. "/.config")
  end
  return config_home and (config_home .. "/straps") or nil
end

function M.ensure_dir(dir)
  local st = vim.uv.fs_stat(dir)
  if st then
    if st.mode % 64 ~= 0 then vim.uv.fs_chmod(dir, 448) end
    return
  end
  local parent = vim.fs.dirname(dir)
  if parent and parent ~= dir and not vim.uv.fs_stat(parent) then
    vim.fn.mkdir(parent, "p")
  end
  vim.uv.fs_mkdir(dir, 448)
end

function M.b64url(raw)
  return (vim.base64.encode(raw):gsub("%+", "-"):gsub("/", "_"):gsub("=", ""))
end

function M.random_b64url(n)
  return M.b64url(vim.uv.random(n))
end

function M.challenge(verifier)
  local raw = vim.fn.sha256(verifier):gsub("%x%x", function(h) return string.char(tonumber(h, 16)) end)
  return M.b64url(raw)
end

function M.pkce()
  local verifier = M.random_b64url(32)
  return verifier, M.challenge(verifier)
end

local function encode_component(s)
  return (tostring(s):gsub("[^A-Za-z0-9%-%._~]", function(c) return ("%%%02X"):format(c:byte()) end))
end

function M.form_encode(pairs_list)
  local parts = {}
  for _, kv in ipairs(pairs_list) do
    parts[#parts + 1] = encode_component(kv[1]) .. "=" .. encode_component(kv[2])
  end
  return table.concat(parts, "&")
end

function M.url_decode(s)
  return (s:gsub("+", " "):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

function M.parse_query(query)
  local out = {}
  for part in query:gmatch("[^&]+") do
    local k, v = part:match("^([^=]*)=?(.*)$")
    if k and k ~= "" then
      k = M.url_decode(k)
      if out[k] == nil then out[k] = M.url_decode(v) end
    end
  end
  return out
end

function M.callback_origin(url)
  local origin = vim.trim(url or ""):match("^(https?://[^/?#]+)")
  return origin and origin:lower()
end

function M.parse_callback(url, expected_state, opts)
  opts = opts or {}
  local want_origin = opts.origin or M.REDIRECT_ORIGIN
  local cmd = opts.cmd or ":StrapsLogin openai"
  url = vim.trim(url or "")
  local origin, path = url:match("^(https?://[^/?#]+)(/[^?#]*)")
  if not origin then
    error("straps: paste the full callback URL from the browser's address bar", 0)
  end
  if origin:lower() ~= want_origin or path ~= M.REDIRECT_PATH then
    error("straps: the pasted URL must start with " .. want_origin .. M.REDIRECT_PATH, 0)
  end
  local params = M.parse_query(url:match("%?([^#]*)") or "")
  if params.error and params.error ~= "" then
    error("straps: " .. (opts.label or "ChatGPT") .. " authorization failed: " .. params.error, 0)
  end
  if not params.code or params.code == "" then error("straps: the callback URL has no authorization code", 0) end
  if not params.state or params.state == "" then error("straps: the pasted URL has no OAuth state", 0) end
  if params.state ~= expected_state then
    error("straps: OAuth state mismatch; paste the URL from the most recent " .. cmd, 0)
  end
  if opts.require_client_id == false then return { code = params.code } end
  local client_id = vim.trim(params.client_id or "")
  if client_id == "" then error("straps: the callback URL has no issued client_id", 0) end
  return { code = params.code, client_id = client_id }
end

local STATUS_TEXT = {
  [200] = "OK", [400] = "Bad Request", [404] = "Not Found", [405] = "Method Not Allowed",
  [421] = "Misdirected Request", [431] = "Request Header Fields Too Large",
}
local PASTE_HINT = "If another Neovim started this sign-in, run <code>:StrapsLogin openai &lt;this page's URL&gt;</code> there."
local LARGE_HINT = "Copy this page's full URL from the address bar and run the <code>:StrapsLogin</code> paste command that"
  .. " Neovim showed when this sign-in started."
local STALE_HINT = "If you ran <code>:StrapsLogin</code> more than once, finish signing in from the page the most recent one opened."

local function html_escape(s)
  return (tostring(s):gsub("[&<>\"']", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;", ["'"] = "&#39;" }))
end

local function skippable_bind_error(err)
  return err:find("EADDRNOTAVAIL", 1, true) ~= nil or err:find("EAFNOSUPPORT", 1, true) ~= nil
end

function M.callback_server(spec)
  local uv = vim.uv
  local max_header = M.CALLBACK_MAX_HEADER
  local max_clients = M.CALLBACK_MAX_CLIENTS
  local idle_ms = spec.idle_ms or M.CALLBACK_IDLE_MS
  local listeners, bound, clients = {}, {}, {}
  local open, accepted, open_clients, port, ttl_timer, expiry_timer = true, 0, 0, spec.port, nil, nil

  local function close_handle(h)
    if h and not h:is_closing() then h:close() end
  end

  local function close_client(c)
    close_handle(c.idle)
    close_handle(c.tcp)
    if clients[c] then
      clients[c] = nil
      open_clients = open_clients - 1
    end
  end

  local function close()
    if not open then return end
    open = false
    for _, l in ipairs(listeners) do close_handle(l) end
    close_handle(ttl_timer)
    close_handle(expiry_timer)
    for c in pairs(clients) do
      if not c.parsed then close_client(c) end
    end
  end

  local function reply(c, code, body)
    c.parsed = true
    close_handle(c.idle)
    if c.tcp:is_closing() then return close_client(c) end
    local page = "<!doctype html><meta charset=\"utf-8\"><title>straps</title><p>" .. body .. "</p>\n"
    local msg = ("HTTP/1.1 %d %s\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\n"
      .. "Cache-Control: no-store\r\nConnection: close\r\n\r\n%s"):format(code, STATUS_TEXT[code], #page, page)
    local ok = c.tcp:write(msg, function() close_client(c) end)
    if not ok then close_client(c) end
  end

  local function handle(c, head)
    local method, target = (head .. "\r\n"):match("^(%u+) (%S+) HTTP/1%.[01]\r\n")
    if not method then return reply(c, 400, "Bad request.") end
    local host = ("\r\n" .. head .. "\r\n"):match("\r\n[Hh][Oo][Ss][Tt][ \t]*:[ \t]*([^\r\n]-)[ \t]*\r\n")
    host = host and host:lower()
    if host ~= "127.0.0.1:" .. port and host ~= "localhost:" .. port and host ~= "[::1]:" .. port then
      return reply(c, 421, "This server only answers requests addressed to the loopback address.")
    end
    if method ~= "GET" then return reply(c, 405, "Method not allowed.") end
    local path, query = target:match("^([^?#]*)%??([^#]*)")
    if path ~= spec.path then return reply(c, 404, "Not found.") end
    local params = M.parse_query(query)
    if params.state ~= spec.state then
      return reply(c, 400, "This page is not for the sign-in this Neovim is waiting for. " .. STALE_HINT .. " " .. PASTE_HINT)
    end
    close()
    local url = spec.origin .. target
    local parsed, perr = pcall(M.parse_callback, url, spec.state,
      { origin = spec.origin, label = spec.label, require_client_id = spec.require_client_id })
    if spec.expires_at and M.now_ms() > spec.expires_at then
      reply(c, 400, "This sign-in expired; run the <code>:StrapsLogin</code> command you used again in Neovim.")
    elseif parsed then
      reply(c, 200, "Sign-in received; return to Neovim.")
    else
      reply(c, 400, html_escape((tostring(perr):gsub("^straps: ", ""))) .. ". Return to Neovim.")
    end
    vim.schedule(function() pcall(spec.on_callback, url) end)
  end

  local function on_connection(listener)
    return function(lerr)
      if lerr then return end
      local tcp = uv.new_tcp()
      if not listener:accept(tcp) then return close_handle(tcp) end
      accepted = accepted + 1
      if not open or open_clients >= max_clients then return close_handle(tcp) end
      local c = { tcp = tcp, parts = {}, len = 0, tail = "" }
      clients[c] = true
      open_clients = open_clients + 1
      c.idle = uv.new_timer()
      c.idle:start(idle_ms, 0, function()
        if not c.parsed then close_client(c) end
      end)
      tcp:read_start(function(rerr, chunk)
        if c.parsed then return end
        if rerr or not chunk then return close_client(c) end
        local window = c.tail .. chunk
        local found = window:find("\r\n\r\n", 1, true)
        local head_end = found and c.len - #c.tail + found or nil
        c.parts[#c.parts + 1] = chunk
        c.len = c.len + #chunk
        c.tail = window:sub(-3)
        if (not head_end and c.len > max_header) or (head_end and head_end > max_header) then
          tcp:read_stop()
          return reply(c, 431, "The request was too large. " .. LARGE_HINT .. " " .. PASTE_HINT)
        end
        if not head_end then return end
        tcp:read_stop()
        c.parsed = true
        close_handle(c.idle)
        handle(c, table.concat(c.parts):sub(1, head_end - 1))
      end)
    end
  end

  for i, host in ipairs(spec.hosts) do
    local tcp = uv.new_tcp()
    local ok, err = tcp:bind(host, port)
    if ok then ok, err = tcp:listen(max_clients, on_connection(tcp)) end
    if ok then
      listeners[#listeners + 1] = tcp
      bound[#bound + 1] = host
      if i == 1 then port = tcp:getsockname().port end
    else
      close_handle(tcp)
      err = tostring(err)
      if i == 1 or not skippable_bind_error(err) then
        close()
        return nil, host .. ": " .. err
      end
    end
  end
  ttl_timer = uv.new_timer()
  ttl_timer:start(spec.ttl_ms or M.LOGIN_TTL_MS, 0, close)
  if spec.expires_at then
    local every = M.CALLBACK_EXPIRY_CHECK_MS
    expiry_timer = uv.new_timer()
    expiry_timer:start(every, every, function()
      if M.now_ms() > spec.expires_at then close() end
    end)
  end
  return { close = close, port = port, hosts = bound, accepted = function() return accepted end }
end

M.LOGIN_LISTENERS = {
  pending_login = { fn = "fn.openai_oauth_login", label = "ChatGPT", hosts = "REDIRECT_HOSTS", origin = "REDIRECT_ORIGIN",
    require_client_id = true },
  pending_codex_login = { fn = "fn.openai_codex_login", label = "Codex", hosts = "CODEX_REDIRECT_HOSTS",
    origin = "CODEX_REDIRECT_ORIGIN", require_client_id = false },
}

M.listener = nil

function M.close_listener(owner)
  local l = M.listener
  if l and (owner == l.field or owner == l.rec) then
    M.listener = nil
    pcall(function() l.server.close() end)
  end
end

function M.listening(field)
  local l = M.listener
  return l ~= nil and l.field == field and l.rec == M[field]
end

function M.cancel_login(field)
  local registry = require("straps.registry")
  local fn = M.LOGIN_LISTENERS[field].fn
  if registry.get(fn) then pcall(registry.call, fn, { cancel = true }) end
  M.close_listener(field)
end

function M.exchanging_notice(label)
  return "straps: exchanging the " .. label .. " authorization code..."
end

function M.listen_for_login(field, opts)
  opts = opts or {}
  local login = M.LOGIN_LISTENERS[field]
  local rec = M[field]
  local function on_callback(url)
    M.close_listener(rec)
    if M[field] ~= rec or rec.exchanging then return end
    local ok, err = pcall(require("straps.registry").call, login.fn, { callback_url = url, on_done = opts.on_done })
    local message = not ok and (tostring(err):gsub("^straps: ", "")) or nil
    if opts.on_done then
      if not ok then pcall(opts.on_done, message) end
    elseif ok then
      vim.notify(M.exchanging_notice(login.label), vim.log.levels.INFO)
    else
      vim.notify("straps: " .. message, vim.log.levels.ERROR)
    end
  end
  if M.listener then M.close_listener(M.listener.field) end
  local ok, server, err = pcall(opts.serve or M.callback_server, {
    hosts = M[login.hosts], port = M.REDIRECT_PORT, path = M.REDIRECT_PATH, origin = M[login.origin], label = login.label,
    require_client_id = login.require_client_id, state = rec.state, expires_at = rec.expires_at, ttl_ms = M.LOGIN_TTL_MS,
    on_callback = on_callback,
  })
  if ok and type(server) == "table" and type(server.close) == "function" then
    if M[field] ~= rec or rec.exchanging then
      pcall(server.close)
      return nil
    end
    M.listener = { field = field, rec = rec, server = server }
    return nil
  end
  if ok and server then return "opts.serve returned a server without a close function" end
  return tostring(ok and (err or "opts.serve returned no server and no error") or server)
end

function M.jwt_payload(token)
  if type(token) ~= "string" then return nil end
  local part = token:match("^[^.]+%.([^.]+)%.[^.]*$")
  if not part then return nil end
  local b64 = part:gsub("%-", "+"):gsub("_", "/")
  local rem = #b64 % 4
  if rem == 1 then return nil end
  if rem > 0 then b64 = b64 .. string.rep("=", 4 - rem) end
  local ok, raw = pcall(vim.base64.decode, b64)
  if not ok then return nil end
  local okj, payload = pcall(vim.json.decode, raw)
  if not okj or type(payload) ~= "table" then return nil end
  return payload
end

function M.login_identity(cred)
  return cred.login or vim.fn.sha256(cred.access)
end

function M.codex_account_id(access)
  local payload = M.jwt_payload(access)
  local auth = payload and payload[M.JWT_AUTH_CLAIM]
  local id = type(auth) == "table" and auth.chatgpt_account_id or nil
  if type(id) ~= "string" or id == "" or id:find("[%s%c\128-\255]") then return nil end
  return id
end

function M.codex_credential_from_token(token)
  if type(token) ~= "table" then error("straps: Codex OAuth token response is not an object", 0) end
  for _, field in ipairs({ "access_token", "refresh_token" }) do
    if type(token[field]) ~= "string" or vim.trim(token[field]) == "" then
      error("straps: Codex OAuth token response has invalid " .. field, 0)
    end
  end
  if type(token.expires_in) ~= "number" or token.expires_in <= 0 then
    error("straps: Codex OAuth token response has invalid expires_in", 0)
  end
  local account_id = M.codex_account_id(token.access_token)
  if not account_id then
    error("straps: the Codex access token has no usable ChatGPT account id", 0)
  end
  return {
    access = token.access_token,
    refresh = token.refresh_token,
    expires = M.now_ms() + token.expires_in * 1000 - M.EXPIRY_MARGIN_MS,
    account_id = account_id,
  }
end

function M.uuid4()
  local bit = require("bit")
  local b = { vim.uv.random(16):byte(1, 16) }
  b[7] = bit.bor(bit.band(b[7], 0x0f), 0x40)
  b[9] = bit.bor(bit.band(b[9], 0x3f), 0x80)
  local hex = {}
  for i = 1, 16 do hex[i] = ("%02x"):format(b[i]) end
  local h = table.concat(hex)
  return h:sub(1, 8) .. "-" .. h:sub(9, 12) .. "-" .. h:sub(13, 16) .. "-" .. h:sub(17, 20) .. "-" .. h:sub(21, 32)
end

function M.credential_from_token(token, client_id, require_id_token)
  local function need_string(field)
    local v = token[field]
    if type(v) ~= "string" or vim.trim(v) == "" then
      error("straps: OpenAI OAuth token response has invalid " .. field, 0)
    end
    return v
  end
  if type(token) ~= "table" then error("straps: OpenAI OAuth token response is not an object", 0) end
  local access = need_string("access_token")
  local refresh = need_string("refresh_token")
  local scope = need_string("scope")
  if require_id_token then need_string("id_token") end
  if type(token.expires_in) ~= "number" or token.expires_in <= 0 then
    error("straps: OpenAI OAuth token response has invalid expires_in", 0)
  end
  local scopes = vim.split(vim.trim(scope), "%s+")
  if not vim.tbl_contains(scopes, M.DIRECT_TOKEN_SCOPE) then
    error("straps: OpenAI OAuth grant did not include " .. M.DIRECT_TOKEN_SCOPE, 0)
  end
  return {
    access = access,
    refresh = refresh,
    expires = M.now_ms() + token.expires_in * 1000 - M.EXPIRY_MARGIN_MS,
    client_id = client_id,
    scopes = scopes,
  }
end

return M
