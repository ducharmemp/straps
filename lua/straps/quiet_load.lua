local M = {}
local api = vim.api

M.IGNORED_EVENTS = { "OptionSet", "BufReadPre", "BufRead", "BufReadPost", "BufNewFile", "BufEnter", "BufWinEnter", "BufLeave", "BufWinLeave" }
M.FINDINGS_GROUP = require("straps.findings").MARKS_GROUP

local group = api.nvim_create_augroup("StrapsQuietLoad", { clear = true })

local function config()
  local ok, straps = pcall(require, "straps")
  return ok and type(straps) == "table" and rawget(straps, "config") or {}
end

function M.with_ignored(events, fn)
  local saved = vim.o.eventignore
  local extra = table.concat(events, ",")
  vim.o.eventignore = saved == "" and extra or (saved .. "," .. extra)
  local ok, err = pcall(fn)
  vim.o.eventignore = saved
  if not ok then error(err, 0) end
end

function M.needs_full_read(name)
  for _, au in ipairs(api.nvim_get_autocmds({ event = { "BufReadPre", "BufRead", "BufReadPost", "BufNewFile" } })) do
    if au.once and not au.buflocal and au.pattern == "*" then return true end
  end
  if name == "" then return false end
  local tail = vim.fn.fnamemodify(name, ":t")
  for _, au in ipairs(api.nvim_get_autocmds({ event = { "BufReadPre", "BufReadCmd" } })) do
    local pattern = au.pattern
    if not au.buflocal and type(pattern) == "string" and pattern ~= "*" then
      local ok, re = pcall(vim.regex, vim.fn.glob2regpat(pattern))
      if ok and re:match_str(pattern:find("/", 1, true) and name or tail) then return true end
    end
  end
  return false
end

function M.detection_on()
  local ok, out = pcall(api.nvim_exec2, "filetype", { output = true })
  return ok and out.output:find("detection:ON", 1, true) ~= nil
end

local function group_exists(name)
  return (pcall(api.nvim_get_autocmds, { group = name }))
end

local function fire_read_post(buf, name)
  local function fire() api.nvim_exec_autocmds("BufReadPost", { group = name, modeline = true }) end
  if api.nvim_get_current_buf() == buf then fire() else api.nvim_buf_call(buf, fire) end
end

local function run_read_post(buf, name)
  if group_exists(name) then
    local file = api.nvim_buf_get_name(buf)
    local ok, err = pcall(fire_read_post, buf, name)
    if not ok then
      vim.notify(("straps: BufReadPost for augroup %s failed on %s: %s"):format(name, file, err), vim.log.levels.WARN)
    end
  end
end

function M.load(buf)
  if api.nvim_buf_is_loaded(buf) then return false end
  require("straps.state").file_path(api.nvim_buf_get_name(buf), "load_file_buf")
  vim.b[buf].straps_tool_nofixeol = nil
  local cfg = config()
  if cfg.quiet_tool_loads == false or M.needs_full_read(api.nvim_buf_get_name(buf)) then
    vim.fn.bufload(buf)
    return true
  end
  local ok, err = pcall(M.with_ignored, M.IGNORED_EVENTS, function() vim.fn.bufload(buf) end)
  if api.nvim_buf_is_loaded(buf) then vim.b[buf].straps_quiet_load = true end
  if not ok then error(err, 0) end
  if M.detection_on() then
    api.nvim_buf_call(buf, function() vim.cmd("silent! filetype detect") end)
  end
  for _, name in ipairs(cfg.quiet_load_groups or {}) do
    if name ~= M.FINDINGS_GROUP then run_read_post(buf, name) end
  end
  run_read_post(buf, M.FINDINGS_GROUP)
  return true
end

local function editorconfig_write_hooks(buf)
  local ok, aus = pcall(api.nvim_get_autocmds, { group = "nvim.editorconfig", event = "BufWritePre", buffer = buf })
  local ids = {}
  for _, au in ipairs(ok and aus or {}) do
    if au.once then ids[au.id] = true end
  end
  return ids
end

local function on_first_display(ev)
  local buf = ev.buf
  if vim.fn.win_gettype() == "autocmd" or not vim.b[buf].straps_quiet_load then return end
  vim.b[buf].straps_quiet_load = nil
  local conflict = vim.b[buf].straps_conflict
  local fixeol_off = vim.b[buf].straps_tool_nofixeol
  local hooks = editorconfig_write_hooks(buf)
  fire_read_post(buf)
  if not api.nvim_buf_is_loaded(buf) then return end
  if fixeol_off and vim.bo[buf].fixendofline then
    vim.bo[buf].fixendofline = false
    for id in pairs(editorconfig_write_hooks(buf)) do
      if not hooks[id] then pcall(api.nvim_del_autocmd, id) end
    end
  end
  if conflict and not vim.b[buf].straps_conflict then
    vim.b[buf].straps_conflict = true
    require("straps.registry").call("fn.arm_conflict", buf)
  end
end

api.nvim_create_autocmd("BufWinEnter", { group = group, callback = on_first_display })
api.nvim_create_autocmd("BufReadPost", {
  group = group,
  callback = function(ev)
    vim.b[ev.buf].straps_quiet_load = nil
    vim.b[ev.buf].straps_tool_nofixeol = nil
  end,
})

return M
