local store = require("straps.session_tool_store")
local registry = require("straps.registry")
local M = {}
local sessions = {}

local function track(buf, path)
  local s = {path = path}
  sessions[buf] = s
  vim.api.nvim_create_autocmd("BufWipeout", {buffer = buf, once = true, callback = function() sessions[buf] = nil end})
  return s
end

function M.resumed(buf, path)
  if not sessions[buf] then track(buf, path).pending = true end
end

function M.update(buf, specs)
  if not vim.api.nvim_buf_is_valid(buf) or not vim.b[buf].straps_session then return end
  local path = vim.api.nvim_buf_get_name(buf)
  if vim.bo[buf].buftype ~= "" or path == "" then return end
  if registry.scope_parent(buf) or registry.granted(buf)["spawn:gated"] then return end
  local s = sessions[buf] or track(buf, path)
  assert(not s.pending and not s.blocked and s.path == path, "session tool snapshot pending or unavailable")
  local included = {}
  for _, spec in ipairs(specs) do included[spec.name] = true end
  for _, spec in ipairs(s.skipped or {}) do
    if not included[spec.name] then specs[#specs + 1] = spec end
  end
  s.revision = store.commit(path, s.revision, specs)
  s.skipped = vim.tbl_filter(function(spec) return not included[spec.name] end, s.skipped or {})
end

function M.rollover(buf, path, revision)
  local s = sessions[buf]
  assert(not s or (s.path == path and not s.pending and not s.blocked), "session tools are not ready")
  assert((s and s.revision or nil) == revision, "session tool snapshot changed")
  if revision then
    assert(not registry.scope_parent(buf) and not registry.granted(buf)["spawn:gated"], "child session tool manifest")
    local snap = store.read(path)
    assert(snap.revision == revision and snap.trusted, "session tool snapshot changed or untrusted")
  end
  return function(next_path)
    if s then s.path = next_path end
  end
end

local function warn(message)
  vim.notify("straps: session tools: " .. tostring(message), vim.log.levels.WARN)
end

function M.restore(buf, ctx, confirm)
  local s = sessions[buf]
  if not s or not s.pending then return end
  s.pending, s.blocked = false, true
  local ok, err = pcall(function()
    local snap = store.read(s.path)
    if not snap.revision then s.blocked = false; return end
    local names = {}
    for _, spec in ipairs(snap.tools) do names[#names + 1] = spec.name end
    assert(not registry.scope_parent(buf) and not registry.granted(buf)["spawn:gated"], "child authority unavailable for " .. table.concat(names, ", "))
    local reviewed = false
    if not snap.trusted then
      local prompt = "Review " .. s.path .. ".tools.json before restoring " .. table.concat(names, ", ") .. "?\nSHA-256 " .. snap.revision .. "\nApprove these definitions?"
      local function present() return require("straps.attention").prompt(ctx, "permission", vim.fn.confirm, prompt, "&Yes\n&No", 2) end
      reviewed = require("straps.relay").confirm(ctx, present, "restore session tools", prompt .. "\n" .. vim.json.encode(snap.tools), "Yes", "No") == 1
      assert(not (ctx.cancelled and ctx.cancelled()), "session tool review cancelled")
    end
    assert(snap.trusted or reviewed, "skipped untrusted " .. table.concat(names, ", "))
    s.skipped = {}
    for i, spec in ipairs(snap.tools) do
      if spec.name == "tool.registry_define" then
        table.insert(snap.tools, table.remove(snap.tools, i))
        break
      end
    end
    for _, spec in ipairs(snap.tools) do
      local accepted, reason = pcall(function()
        assert(registry.is_default("tool.registry_define"), "registry_define changed")
        local existing = registry.get(spec.name)
        assert(not existing or existing.scope ~= buf, "session already has this definition")
        local input = vim.deepcopy(spec)
        if input.input_schema then input.input_schema = vim.json.encode(input.input_schema) end
        local function permission(name, args, c)
          if not registry.is_default("hook.confirm") or not registry.is_default("fn.capability") or not registry.is_default("fn.readonly_policy") or registry.call("fn.capability", name, args) ~= "lua" then
            return confirm(name, args, c)
          end
          registry.call_hooks("hook.before_tool", name, args, c)
          return true
        end
        local allowed, why, execute = registry.gate_tool("registry_define", input, ctx, {confirm = permission})
        assert(allowed, why)
        store.admit(s.path, snap.revision, reviewed, function()
          assert(registry.is_default("tool.registry_define"), "registry_define changed")
          local ran, result = registry.restore_session_tool(buf, spec, execute, ctx)
          assert(ran, result)
        end)
      end)
      if not accepted then s.skipped[#s.skipped + 1] = spec; warn(spec.name .. ": " .. tostring(reason)) end
    end
    if #snap.tools == 0 then store.admit(s.path, snap.revision, reviewed, function() end) end
    s.revision, s.blocked = snap.revision, false
  end)
  if not ok then warn(err) end
end

return M
