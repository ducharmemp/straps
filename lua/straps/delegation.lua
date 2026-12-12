local M = {}

local tools = { spawn = true, spawn_wait = true, send_message = true }
local child_routes, approvals, pending = {}, {}, {}
local spawn_process = vim.system
local provider_transport = require("straps.provider_transport")
local transport_system = provider_transport.system

function M.includes(name)
  return tools[name] == true
end

local function session(buf)
  return type(buf) == "number" and buf > 0 and buf <= 2147483647 and buf % 1 == 0
    and vim.api.nvim_buf_is_valid(buf) and vim.b[buf].straps_session == true
end
M.is_session = session

function M.message_target(parent, to)
  if not session(parent) then return nil, "no session buffer in context" end
  local my_parent = vim.b[parent].straps_parent
  local target
  if to == "parent" then
    if not session(my_parent) then return nil, "this session has no parent" end
    target = my_parent
  elseif type(to) == "string" and to:match("^%d+$") then
    target = tonumber(to)
    if not session(target) then return nil, ("buffer %s is not a straps session in this Neovim"):format(to) end
  else
    return nil, 'to must be a buffer number as digits, or "parent"'
  end
  if target == parent then return nil, "that is this session" end
  local their_parent = vim.b[target].straps_parent
  if require("straps.registry").granted(parent)["spawn:gated"] and target ~= my_parent and their_parent ~= parent
    and not (session(my_parent) and their_parent == my_parent) then
    return nil, "a permission-gated session may message only its parent, its own children, or its immediate siblings"
  end
  return target
end

function M.wait_target(parent, child)
  if not session(child) or child == parent then return false end
  local record, foreign = require("straps.call_report").lookup(parent, child)
  return record ~= nil or (not foreign and vim.b[child].straps_parent == parent), record
end

local function route(buf, provider_override)
  local registry = require("straps.registry")
  local providers = require("straps.provider")
  local config = (require("straps").config or {})
  local provider, _, err = providers.resolve_provider(buf, config)
  if provider_override and provider_override ~= "" then provider, err = provider_override, nil end
  assert(not err and providers.is_provider(provider), "provider unavailable or unknown")
  local slot = providers.provider_slot(provider)
  local base = assert(providers.base_url(provider, config))
  local definitions, custom = {}, false
  local function identity(name, required)
    local entry = registry.get(name)
    assert(entry or not required, "provider definition unavailable")
    definitions[name] = entry and entry.identity or false
    if entry and not registry.is_default(name) then custom = true end
    return entry ~= nil
  end
  identity("fn.provider", true)
  identity("fn.provider_" .. provider, true)
  if provider ~= "openai" then identity("fn.anthropic_messages", true) end
  identity(slot.key_fn, true)
  identity("fn.api_key_store", true)
  if provider == "openai" then
    for _, suffix in ipairs({ "oauth_credential", "codex_credential", "oauth_refresh", "codex_refresh", "codex_request" }) do
      identity("fn.openai_" .. suffix)
    end
  end
  assert(not custom, "custom provider destination unavailable")
  local oauth = require("straps.oauth")
  local auth, account, credential_hash, refresh_endpoint, refresh_client
  local endpoint = base .. (provider == "openai" and "/v1/responses" or "/v1/messages")
  do
    local credential, kind
    if provider == "openai" then
      credential = registry.try_call("fn.openai_oauth_credential")
      kind = credential and "oauth" or nil
      if not credential then
        credential = registry.try_call("fn.openai_codex_credential")
        kind = credential and "codex" or nil
      end
    end
    if credential then
      assert(base == oauth.API_ORIGIN, "login incompatible with provider endpoint")
      auth = kind
      credential_hash = vim.fn.sha256(assert(credential.access))
      if kind == "codex" then
        endpoint = oauth.CODEX_BASE_URL .. "/codex/responses"
        account = vim.fn.sha256(assert(credential.account_id))
        refresh_endpoint, refresh_client = oauth.CODEX_TOKEN_URL, oauth.CODEX_CLIENT_ID
      else
        local claims = oauth.jwt_payload(credential.access)
        local principal = claims and claims.sub
        account = vim.fn.sha256(type(principal) == "string" and principal ~= "" and principal or credential.access)
        refresh_endpoint = oauth.TOKEN_URL
      end
    else
      local key = registry.call("fn.api_key_store", provider)
      auth = key and "stored" or "none"
      local source = key
      if not key then
        for _, name in ipairs(slot.key_env) do
          local value = vim.trim(vim.env[name] or "")
          if value ~= "" then auth, source = "env:" .. name, value; break end
        end
      end
      account = source and vim.fn.sha256(source) or nil
    end
  end
  local transport = {}
  for _, name in ipairs({ "http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY",
    "no_proxy", "NO_PROXY", "SSL_CERT_FILE", "SSL_CERT_DIR", "CURL_CA_BUNDLE", "LD_PRELOAD", "LD_LIBRARY_PATH" }) do
    local value = vim.env[name]
    transport[name] = value and vim.fn.sha256(value) or false
  end
  local curl = vim.uv.fs_realpath(vim.fn.exepath("curl"))
  local stat = curl and vim.uv.fs_stat(curl)
  transport.curl = stat and { curl, stat.dev, stat.ino, stat.size, stat.mtime, stat.ctime } or nil
  assert(vim.system == spawn_process and provider_transport.system == transport_system, "custom request transport unavailable")
  return { provider = provider, base = base, endpoint = endpoint, auth = auth, account = account,
    refresh_endpoint = refresh_endpoint, refresh_client = refresh_client,
    definitions = definitions, transport = transport }, credential_hash
end

M.resolve_route = route

local function resolved(buf, provider)
  local co = coroutine.create(function(...) return M.resolve_route(...) end)
  local ok, value, digest = coroutine.resume(co, buf, provider)
  if not ok or coroutine.status(co) ~= "dead" then return nil, "spawn: provider route unavailable" end
  return value, nil, digest
end

function M.targets(name, parent, input)
  if not session(parent) or type(input) ~= "table" then return nil, name .. ": invalid session or input" end
  if name == "send_message" then
    local target, why = M.message_target(parent, input.to)
    if not target then return nil, name .. ": " .. why end
    local registry = require("straps.registry")
    if not registry.is_default("fn.session_notify") then return nil, "send_message: stock delivery unavailable" end
    return { recipient = target }
  elseif name == "spawn_wait" then
    local bufs = input.buffers
    if type(bufs) ~= "table" or not vim.islist(bufs) or #bufs == 0 then return nil, "spawn_wait: expected child handles" end
    local valid = {}
    for _, child in ipairs(bufs) do
      if type(child) ~= "number" or not M.wait_target(parent, child) then return nil, "spawn_wait: invalid child handle" end
      valid[#valid + 1] = child
    end
    return valid
  end
  if input.provider ~= nil and type(input.provider) ~= "string" then return nil, "spawn: invalid provider" end
  local current, why = resolved(parent)
  if not current then return nil, why end
  local child = current
  if input.provider and input.provider ~= "" and input.provider ~= current.provider then
    child, why = resolved(parent, input.provider)
    if not child then return nil, why end
  end
  return { parent = current, child = child }
end

local function seen(session_id, route_value)
  for _, value in ipairs(approvals[session_id] or {}) do
    if vim.deep_equal(value, route_value) then return true end
  end
  return false
end

function M.approve(ctx, facts, validate)
  local parent, child = facts.parent, facts.child
  if not child.transport.curl then return false, "spawn: provider transport unavailable" end
  if vim.deep_equal(parent, child) or seen(ctx.bufnr, child) then return true end
  if pending[ctx.bufnr] then return false, "spawn: provider disclosure review already pending" end
  local label = child.provider .. " at " .. require("straps.provider").redact_url(child.endpoint) .. " (" .. child.auth .. ")"
  local title = "Share child task and metadata with " .. label .. "?"
  local ticket = {}
  pending[ctx.bufnr] = ticket
  local function clear_pending()
    if pending[ctx.bufnr] == ticket then pending[ctx.bufnr] = nil end
  end
  if ctx.on_cancel then ctx.on_cancel(clear_pending) end
  local ok_review, choice = pcall(require("straps.dock").confirm, ctx, function()
    return vim.fn.confirm(title, "&Yes\n&No", 2)
  end, { name = "spawn provider disclosure", title = title, target = label,
    choices = { { key = "y", label = "Yes", index = 1 }, { key = "n", label = "No", index = 2 } } })
  if pending[ctx.bufnr] ~= ticket then return false, "spawn: provider disclosure review expired" end
  clear_pending()
  if not ok_review or choice ~= 1 then return false, "spawn: provider disclosure denied or cancelled" end
  local ok, why = validate()
  if not ok then return false, why end
  approvals[ctx.bufnr] = approvals[ctx.bufnr] or {}
  table.insert(approvals[ctx.bufnr], vim.deepcopy(child))
  return true
end

function M.clear(buf)
  child_routes[buf], approvals[buf], pending[buf] = nil, nil, nil
end

function M.bind(child, facts)
  child_routes[child] = vim.deepcopy(facts.child)
end

function M.check_provider(ctx, argv)
  local expected = ctx and child_routes[ctx.bufnr]
  if not expected then return true end
  local current, _, credential_hash = resolved(ctx.bufnr)
  if not current or not vim.deep_equal(current, expected) or (ctx.cancelled and ctx.cancelled()) then return false end
  if not argv then return true end
  local endpoint
  for i, flag in ipairs(argv) do
    if flag == "-X" and argv[i + 1] == "POST" then endpoint = argv[i + 2]; break end
  end
  if endpoint ~= expected.endpoint or not expected.transport.curl then return false end
  local key, account
  for i, flag in ipairs(argv) do
    if argv[i + 1] and (flag == "-H" or flag == "--header") then
      key = argv[i + 1]:match("^[Aa]uthorization: Bearer (.+)$") or argv[i + 1]:match("^x%-api%-key: (.+)$") or key
      account = argv[i + 1]:match("^[Cc]hat[Gg][Pp][Tt]%-[Aa]ccount%-[Ii][Dd]: (.+)$") or account
    end
  end
  if expected.auth == "codex" or expected.auth == "oauth" then
    local identity_ok = expected.auth == "codex" and account and vim.fn.sha256(account) == expected.account
      or expected.auth == "oauth" and account == nil
    return identity_ok == true and key ~= nil and vim.fn.sha256(key) == credential_hash
  end
  return (key and vim.fn.sha256(key) or nil) == expected.account
end

return M
