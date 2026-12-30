local M = {}
local catalogs = {}

local function denied(entry)
  if type(entry) ~= "table" or type(entry.capabilities) ~= "table" then return false end
  local value = entry.capabilities.image_input
  return value == false or type(value) == "table" and value.supported == false
end

function M.record(base, route, entries, chatgpt, identity)
  local refusals = {}
  for _, entry in ipairs(entries) do
    if denied(entry) then
      local id = chatgpt and entry.slug or entry.id
      if type(id) == "string" then refusals[id] = true end
    end
  end
  catalogs[base] = catalogs[base] or {}
  catalogs[base][route] = catalogs[base][route] or {}
  catalogs[base][route][identity or ''] = refusals
end

function M.allows(base, route, model, entries, preference, identity)
  if type(model) ~= 'string' or not model:find('%S') or vim.tbl_get(catalogs, base, route, identity or '', model) then return false end
  for _, entry in ipairs(entries or {}) do
    if denied(entry) and entry.id == model then return false end
  end
  return not denied(preference)
end

M.denied = denied
return M
