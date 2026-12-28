local supported = {
  type = true, properties = true, required = true, items = true, enum = true, const = true,
  additionalProperties = true, minLength = true, maxLength = true, minimum = true, maximum = true,
  minItems = true, maxItems = true, uniqueItems = true, anyOf = true, oneOf = true,
  description = true, title = true, default = true, examples = true, format = true,
}

local dict_mt = getmetatable(vim.empty_dict())
local function is_list(v) return type(v) == "table" and getmetatable(v) ~= dict_mt and (next(v) == nil or vim.islist(v)) end
local function is_object(v)
  return type(v) == "table" and (getmetatable(v) == dict_mt or (next(v) ~= nil and not vim.islist(v)))
end

local type_checks = {
  string = function(v) return type(v) == "string" end,
  number = function(v) return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge end,
  integer = function(v) return type(v) == "number" and v == math.floor(v) and v ~= math.huge and v ~= -math.huge end,
  boolean = function(v) return type(v) == "boolean" end,
  null = function(v) return v == vim.NIL end,
  array = is_list,
  object = is_object,
}

local function validate(schema, value, path)
  if type(schema) == "boolean" then
    if schema then return true end
    return false, path .. " is not allowed"
  end
  if type(schema) ~= "table" then return nil, "unsupported schema at " .. path end
  for key in pairs(schema) do
    if not supported[key] then return nil, "unsupported schema keyword " .. tostring(key) .. " at " .. path end
  end
  if schema.type ~= nil then
    local types = type(schema.type) == "table" and schema.type or { schema.type }
    if #types == 0 then return nil, "malformed schema type at " .. path end
    local matched = false
    for _, t in ipairs(types) do
      local check = type_checks[t]
      if not check then return nil, "unsupported schema type " .. tostring(t) .. " at " .. path end
      if check(value) then matched = true end
    end
    if not matched then return false, path .. " must be " .. table.concat(types, " or ") end
  end
  if schema.enum ~= nil then
    local found = false
    for _, candidate in ipairs(schema.enum) do
      if vim.deep_equal(candidate, value) then found = true break end
    end
    if not found then return false, path .. " is not one of the allowed values" end
  end
  if schema.const ~= nil and not vim.deep_equal(schema.const, value) then return false, path .. " must equal its constant" end
  if type(value) == "string" and (schema.minLength or schema.maxLength) then
    local len = select(2, value:gsub("[^\128-\191]", ""))
    if schema.minLength and len < schema.minLength then return false, path .. " is too short" end
    if schema.maxLength and len > schema.maxLength then return false, path .. " is too long" end
  end
  if type(value) == "number" then
    if schema.minimum and value < schema.minimum then return false, path .. " is below its minimum" end
    if schema.maximum and value > schema.maximum then return false, path .. " is above its maximum" end
  end
  if is_list(value) and (schema.items or schema.minItems or schema.maxItems or schema.uniqueItems) then
    if schema.minItems and #value < schema.minItems then return false, path .. " has too few items" end
    if schema.maxItems and #value > schema.maxItems then return false, path .. " has too many items" end
    for i, item in ipairs(value) do
      if schema.items ~= nil then
        local ok, why = validate(schema.items, item, path .. "[" .. i .. "]")
        if not ok then return ok, why end
      end
      if schema.uniqueItems then
        for j = 1, i - 1 do
          if vim.deep_equal(value[j], item) then return false, path .. " has duplicate items" end
        end
      end
    end
  end
  if is_object(value) and (schema.properties or schema.required or schema.additionalProperties ~= nil) then
    local props = schema.properties or {}
    for _, key in ipairs(schema.required or {}) do
      if value[key] == nil then return false, path .. "." .. key .. " is required" end
    end
    for key, item in pairs(value) do
      local sub = props[key]
      local name = sub ~= nil and tostring(key) or "<undeclared property>"
      if sub == nil then sub = schema.additionalProperties end
      if sub ~= nil then
        local ok, why = validate(sub, item, path .. "." .. name)
        if not ok then return ok, why end
      end
    end
  end
  for _, combinator in ipairs({ "anyOf", "oneOf" }) do
    local alternatives = schema[combinator]
    if alternatives ~= nil and (type(alternatives) ~= "table" or #alternatives == 0) then
      return nil, "malformed schema " .. combinator .. " at " .. path
    end
    if alternatives ~= nil then
      local matches = 0
      for _, sub in ipairs(alternatives) do
        local ok, why = validate(sub, value, path)
        if ok == nil then return nil, why end
        if ok then matches = matches + 1 end
      end
      if matches == 0 or (combinator == "oneOf" and matches > 1) then
        return false, path .. " does not match " .. combinator
      end
    end
  end
  return true
end

return { validate = validate, is_list = is_list, is_object = is_object }
