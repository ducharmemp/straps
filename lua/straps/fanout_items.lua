local schema = require("straps.schema")
local state = require("straps.state")
local findings = require("straps.findings")
local M = {}

local function fail(message) error("fanout: " .. message, 0) end

local function positive(n)
  return type(n) == "number" and n > 0 and n <= 9007199254740991 and n == math.floor(n)
end

local function string_field(value, name)
  if type(value) ~= "string" or value == "" then fail(name .. " must be a non-empty string") end
  if state.utf8_scrub(value) ~= value then fail("invalid UTF-8 in " .. name) end
end

local function quote_types(field)
  if type(field) ~= "table" then return false end
  local options = field.anyOf or field.oneOf
  local has_string = false
  if field.type then
    for _, kind in ipairs(type(field.type) == "table" and field.type or { field.type }) do
      if kind == "string" then has_string = true elseif kind ~= "null" then return false end
    end
  elseif options then
    for _, option in ipairs(options) do
      local ok, includes_string = quote_types(option)
      if not ok then return false end
      has_string = has_string or includes_string
    end
  else
    return false
  end
  return true, has_string
end

local agent_fields = { "allow", "tools", "timeout_ms", "check", "check_input" }
local request_fields = { "schema", "max_requests", "max_tokens", "quote_field", "max_output_tokens" }

local function validate(input, ctx)
  local request = input.worker == "request"
  if not request and input.worker ~= nil and input.worker ~= "agent" then fail("worker must be agent or request") end
  for _, name in ipairs(request and agent_fields or request_fields) do
    if input[name] ~= nil then fail(name .. " requires worker = " .. (request and "agent" or "request")) end
  end
  string_field(input.model, "model")
  if input.provider ~= nil then string_field(input.provider, "provider") end
  if input.effort ~= nil then string_field(input.effort, "effort") end
  if not request then return false end
  local registry = require("straps.registry")
  local buf = ctx.bufnr
  if registry.scope_parent(buf) or vim.b[buf].straps_parent ~= nil or registry.granted(buf)["spawn:gated"] then
    fail("child sessions cannot use request workers")
  end
  string_field(input.instruction, "instruction")
  if not input.instruction:find("%S") then fail("instruction cannot be blank") end
  for _, name in ipairs({ "max_requests", "max_tokens", "max_output_tokens" }) do
    if (name ~= "max_output_tokens" or input[name] ~= nil) and not positive(input[name]) then fail(name .. " must be a positive integer") end
  end
  local valid, why = schema.check(input.schema)
  if not valid then fail("schema: " .. why) end
  if input.quote_field ~= nil then
    string_field(input.quote_field, "quote_field")
    local properties = type(input.schema) == "table" and input.schema.properties
    local ok, has_string = quote_types(properties and properties[input.quote_field])
    if not ok or not has_string then fail("quote_field must name a string field in schema") end
  end
  return true
end

local function source(input, request)
  local from = input.from
  if from == nil then return { findings = true } end
  if type(from) ~= "table" then fail("from must hold exactly one source") end
  local kind
  for name in pairs(from) do
    if name ~= "split" then
      if not vim.tbl_contains({ "tasks", "files", "findings", "handle" }, name) then fail("unknown from source: " .. tostring(name)) end
      if kind then fail("from must hold exactly one source") end
      kind = name
    end
  end
  if not kind then fail("from must hold exactly one source") end
  if kind == "handle" then
    if not request then fail("handle requires worker = request") end
    string_field(from.handle, "handle")
  elseif kind == "findings" then
    if from.findings ~= true then fail("from.findings must be true") end
  else
    if not schema.is_list(from[kind]) or #from[kind] == 0 then fail(kind .. " must be a non-empty array") end
    for i, value in ipairs(from[kind]) do string_field(value, kind .. "[" .. i .. "]") end
  end
  if from.split == nil then return from end
  if kind ~= "files" and kind ~= "handle" then fail("split requires files or handle") end
  if not request then
    if not schema.is_list(input.allow) then fail("split requires explicit read-only grants") end
    local registry = require('straps.registry')
    for _, name in ipairs(input.allow) do
      if type(name) ~= 'string' or not registry.is_default('tool.' .. name) or registry.get('tool.' .. name).capability_resolver or registry.try_call('fn.capability', name) ~= 'read' then
        fail('split requires read-only grants')
      end
    end
  end
  local size = type(from.split) == "string" and tonumber(from.split:match("^lines:(%d+)$") or "")
  if not positive(size) then fail("split must be lines:N with a positive integer N") end
  return from, size
end

local function check_path(path)
  local reason = require("straps.protected_paths").match(path)
  if reason then fail("protected path " .. path .. ": " .. reason) end
end

local function read(path, ctx)
  check_path(path)
  local data, why = require("straps.pipeline").gated_buffer(path, ctx)
  if not data then fail(path .. ": " .. why) end
  if data == "" then fail("empty source: " .. path) end
  return data
end

local function chunks(label, data, size, add)
  if data == "" then fail("empty source: " .. label) end
  if not size then return add(label, data) end
  local first, start, pos, line = 1, 1, 1, 0
  while pos <= #data do
    pos = (data:find("\n", pos, true) or #data) + 1
    line = line + 1
    if line - first + 1 == size or pos > #data then
      add(("%s:%d-%d"):format(label, first, line), data:sub(start, pos - 1))
      first, start = line + 1, pos
    end
  end
end

local function locations(items, ctx, add, selected)
  local paths, files = {}, {}
  for i, item in ipairs(items) do
    if not selected or selected[i] then
      local b = item.bufnr
      if not b or b <= 0 or not vim.api.nvim_buf_is_valid(b) or not findings.is_file_buffer(b) or vim.b[b].straps_session then
        fail("finding " .. i .. " needs a file buffer")
      end
      local path = vim.api.nvim_buf_get_name(b)
      string_field(path, "finding " .. i .. " path")
      check_path(path)
      paths[i] = path
    end
  end
  for i, item in ipairs(items) do
    local path = paths[i]
    if path then
      if not files[path] then
        local data = read(path, ctx)
        files[path] = vim.split(data, "\n", { plain = true })
        if data:sub(-1) == "\n" then table.remove(files[path]) end
      end
      local lines, n = files[path], item.lnum
      if not positive(n) or n > #lines then fail("invalid line for finding " .. i) end
      local context = table.concat(lines, "\n", math.max(1, n - 20), math.min(#lines, n + 20))
      add(path .. ":" .. n, (item.text or "") .. "\n" .. context, i)
    end
  end
end

function M.prepare(input, ctx)
  local request = validate(input, ctx)
  local from, size = source(input, request)
  local items = from.findings and findings.get_locations(ctx.bufnr)
  if items and not request then return items end
  local selected
  if request and input.entries ~= nil then
    if not schema.is_list(input.entries) or #input.entries == 0 then fail("entries must be a non-empty array of indices") end
    selected = {}
    for _, i in ipairs(input.entries) do
      if not positive(i) then fail("entries must contain positive integers") end
      selected[i] = true
    end
  end
  local result, count = {}, 0
  local function add(label, text, index)
    count = index or count + 1
    if selected and not selected[count] then return end
    if request and state.utf8_scrub(text) ~= text then fail("invalid UTF-8 in " .. label) end
    if not request and from.files then text = size and "Read the specified line range in the file." or "Read the specified file." end
    if not request or #result < input.max_requests then result[#result + 1] = { source = label, text = text, index = count } end
  end
  if items then
    locations(items, ctx, add, selected)
    count = #items
  elseif from.tasks then
    for i, task in ipairs(from.tasks) do add("task:" .. i, task) end
  elseif from.files then
    for _, path in ipairs(from.files) do check_path(path) end
    for _, path in ipairs(from.files) do chunks(path, read(path, ctx), size, add) end
  else
    local data, why = require("straps.handles").lookup(ctx.bufnr, from.handle)
    if not data then fail(why) end
    chunks(from.handle, data, size, add)
  end
  if count == 0 then fail("source is empty") end
  if selected then
    for i in pairs(selected) do if i > count then fail("entries index " .. i .. " exceeds item count " .. count) end end
    count = vim.tbl_count(selected)
  end
  if request and count > input.max_requests then fail(count .. " items exceed max_requests = " .. input.max_requests) end
  return result
end

return M
