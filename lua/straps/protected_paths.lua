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
  local places, complete = require("straps.state").path_links(path)
  table.insert(places, 1, path_key(path))
  local credentials = require("straps.oauth").config_dir()
  local directories = {
    { path_key(vim.fn.stdpath("config")), "inside the Neovim config directory" },
    { credentials and path_key(credentials), "inside the straps credential directory" },
    { path_key(vim.fn.stdpath("data") .. "/straps/trusted.json"), "the straps trust store" },
    { path_key(vim.fn.stdpath("state") .. "/straps-org/trusted.json"), "the straps-org trust store" },
    { path_key(vim.fn.stdpath("state") .. "/straps-org/approved.json"), "the straps-org approval store" },
    { path_key(vim.fn.stdpath("state") .. "/straps-org/schedule"), "inside the straps-org schedule directory" },
    { path_key(vim.fn.stdpath("state") .. "/trust"), "the Neovim trust store" },
    { path_key(vim.fn.stdpath("state") .. "/straps/session-tools"), "inside the straps session tool store" },
    { path_key(vim.fn.stdpath("data") .. "/straps/attachments"), "inside the straps attachment store" },
    { path_key(vim.fn.stdpath("data") .. "/site"), "inside the Neovim data site directory" },
  }
  for _, place in ipairs(places) do
    for _, directory in ipairs(directories) do
      if directory[1] and within(place, directory[1]) then return directory[2] end
    end
  end
  table.insert(places, 1, vim.fn.fnamemodify(path, ":p"))
  for _, place in ipairs(places) do
    local reason = named(place)
    if reason then return reason end
  end
  return not complete and "a path that cannot be resolved" or nil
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

function M.attachment_target(name, input)
  if type(input) ~= "table" then return false end
  if name ~= "grep" and name ~= "tree" and name ~= "glob" and not (input.path or input.paths or input.moves
    or input.source or input.from or input.to) then return false end
  local state = require("straps.state")
  local root = state.path_key(vim.fn.stdpath("data") .. "/straps/attachments")
  local function targets(path, recursive)
    if type(path) ~= "string" or path:find("\0", 1, true) then return false end
    local key = state.path_key(path)
    if within(key, root) then return true end
    if recursive and (key == "/" or within(root, key)) then
      local _, _, code = vim.uv.fs_lstat(root)
      if code ~= "ENOENT" then return true end
    end
    for _, link in ipairs(state.path_links(path)) do
      if within(link, root) then return true end
    end
    return false
  end
  if name == "glob" and type(input.pattern) == "string" then
    local prefix = input.pattern:match("^[^*?%[{]*")
    return targets(prefix == input.pattern and prefix or prefix:match("^(.*/)") or ".", true)
  end
  if name == "grep" or name == "tree" then return targets(input.path or ".", true) end
  if targets(input.path) or targets(input.from) or targets(input.to) then return true end
  if type(input.source) == "table" and targets(input.source.path) then return true end
  if type(input.paths) == "table" then
    for _, path in ipairs(input.paths) do if targets(path) then return true end end
  end
  if type(input.moves) == "table" then
    for _, move in ipairs(input.moves) do
      if type(move) == "table" and (targets(move.from) or targets(move.to)) then return true end
    end
  end
  return false
end

return M
