local M = {}

local REPOSITORY_DIRECTORIES = { [".git"] = true, [".jj"] = true }
local STARTUP_FILES = { [".straps.lua"] = true, [".nvim.lua"] = true, [".nvimrc"] = true, [".exrc"] = true, [".envrc"] = true }

local function within(key, directory)
  return key == directory or key:sub(1, #directory + 1) == directory .. "/"
end

local function named(path)
  local last
  for part in path:gmatch("[^/]+") do
    if REPOSITORY_DIRECTORIES[part] then return "inside a " .. part .. " directory" end
    last = part
  end
  if STARTUP_FILES[last] then return "a file named " .. last end
  return nil
end

function M.match(path)
  if type(path) ~= "string" or path == "" then return nil end
  if path:find("\0", 1, true) then return "a path with a NUL byte" end
  local path_key = require("straps.state").path_key
  local key = path_key(path)
  if within(key, path_key(vim.fn.stdpath("config"))) then return "inside the Neovim config directory" end
  local credentials = require("straps.oauth").config_dir()
  if credentials and within(key, path_key(credentials)) then return "inside the straps credential directory" end
  if key == path_key(vim.fn.stdpath("data") .. "/straps/trusted.json") then return "the straps trust store" end
  if within(key, path_key(vim.fn.stdpath("state") .. "/straps/session-tools")) then return "inside the straps session tool store" end
  if within(key, path_key(vim.fn.stdpath("data") .. "/site")) then return "inside the Neovim data site directory" end
  return named(vim.fn.fnamemodify(path, ":p")) or named(key)
end

local function path_argument(input) return { input.path } end

local function listed(values, pick)
  local out = {}
  if type(values) ~= "table" then return out end
  for _, value in ipairs(values) do out[#out + 1] = pick(value) end
  return out
end

local arguments = {
  write_file = path_argument,
  edit_file = path_argument,
  patch_file = path_argument,
  format = path_argument,
  rename_symbol = path_argument,
  undo_edit = path_argument,
  code_action = path_argument,
  fix_diagnostic = path_argument,
  delete_file = path_argument,
  delete_files = function(input) return listed(input.paths, function(path) return path end) end,
  move_file = function(input) return { input.to } end,
  move_files = function(input) return listed(input.moves, function(move) return type(move) == "table" and move.to or nil end) end,
}

function M.match_tool_call(name, input)
  local checked = arguments[name]
  if not checked or type(input) ~= "table" then return nil end
  for _, path in ipairs(checked(input)) do
    local reason = M.match(path)
    if reason then return reason, path end
  end
  return nil
end

return M
