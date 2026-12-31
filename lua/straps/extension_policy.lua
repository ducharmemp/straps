local M = {}

function M.protected(name)
  return name == "hook.confirm" or name == "fn.capability" or name == "fn.readonly_policy"
    or name == "tool.registry_define" or name == "hook.guard" or name:sub(1, 11) == "hook.guard."
end

function M.scheduling_error(spec)
  for _, flag in ipairs({ "read", "write" }) do
    if spec[flag] ~= nil then
      if spec.kind ~= "tool" then return flag .. " is only valid for tools" end
      if type(spec[flag]) ~= "boolean" then return flag .. " must be a boolean" end
    end
  end
end

local function definition_category(input)
  if type(input) ~= "table" or type(input.name) ~= "string" or type(input.source) ~= "string"
    or (input.scope ~= nil and input.scope ~= "session") then return "define" end
  local kind = input.kind
  if kind ~= "tool" and kind ~= "hook" and kind ~= "fn" and kind ~= "skill" then return "define" end
  if M.scheduling_error(input) then return "define" end
  local suffix = input.name:match("^" .. kind .. "%.(.+)$")
  if not suffix or not suffix:match(kind == "tool" and "^[%w_%-]+$" or "^[%w_][%w_%.%-]*$")
    or M.protected(input.name) then return "define" end
  return kind == "skill" and "read" or "lua"
end

function M.tool_category(entry)
  if M.protected(entry.name) then return "define" end
  return entry.scope ~= nil and "lua" or "agent_tool"
end

local grantable = { "edit", "delete", "exec", "lua", "net", "spawn" }

local added = {}

function M.add_category(name)
  if not M.core_category(name) and not vim.tbl_contains(added, name) then added[#added + 1] = name end
end

function M.added_categories()
  return vim.list_extend({}, added)
end

function M.grantable()
  return vim.list_extend(vim.list_extend({}, grantable), added)
end

function M.core_category(name)
  return name == "read" or name == "define" or name == "agent_tool" or vim.tbl_contains(grantable, name)
end

local resolvers = {
  registry_define = definition_category,
  fanout = function(input)
    return type(input) == "table" and input.worker == "request" and "net" or "spawn"
  end,
  indexed_edit = function(input)
    return type(input) == "table" and input.index ~= nil and "edit" or "read"
  end,
  undo_edit = function(input)
    return type(input) == "table" and input.history == true and "read" or "edit"
  end,
  transcript_excise = function(input)
    return type(input) == "table" and input.blocks == nil and input.range == nil and "read" or "agent_tool"
  end,
}

function M.resolver(name)
  return resolvers[name]
end
return M
