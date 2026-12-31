local M = {}
local api = vim.api
local registry = require("straps.registry")
local state = require("straps.state")
local pending = {}

local function warn(reason)
  vim.notify("straps: " .. reason, vim.log.levels.WARN)
end

local function file_capture(path, done)
  local uv = vim.uv
  local fd = uv.fs_open(path, bit.bor(uv.constants.O_RDONLY, uv.constants.O_NONBLOCK), 0)
  if not fd then return done(nil, "cannot open selected PNG") end
  local stat = uv.fs_fstat(fd)
  local max = require("straps.png").MAX_BYTES
  local bytes = stat and stat.type == "file" and stat.size <= max and uv.fs_read(fd, max + 1, 0)
  uv.fs_close(fd)
  if not bytes or #bytes ~= stat.size then return done(nil, "expected a bounded regular PNG file") end
  done(bytes, nil, function() return true end, vim.fn.fnamemodify(path:sub(1, 1) == "~" and "./" .. path or path, ":p"))
end

function M.complete_file(lead, line, pos)
  local ok, cmd = pcall(api.nvim_parse_cmd, line:sub(1, pos), {})
  local path = ok and cmd.args[1] or lead
  local dir, prefix = path:match("^(.*[/])(.*)$")
  dir, prefix = dir or "", prefix or path
  local scan = vim.uv.fs_scandir(dir ~= "" and dir or ".")
  local matches = {}
  while scan do
    local name, kind = vim.uv.fs_scandir_next(scan)
    if not name then break end
    if vim.startswith(name, prefix) and not name:find("[%c]") then
      matches[#matches + 1] = (dir .. name):sub(#path - #lead + 1) .. (kind == "directory" and "/" or "")
    end
  end
  table.sort(matches)
  return matches
end

local function revoke(buf, item)
  if not item or pending[buf] ~= item then return end
  pending[buf], item.bytes = nil, nil
  if item.cancel then pcall(item.cancel); item.cancel = nil end
end

function M.pending(buf)
  return pending[buf] ~= nil
end

function M.cancel(buf)
  revoke(buf, pending[buf])
end

local function destination(buf)
  local last = registry.set_active_scope(buf)
  local ok, dest, reason = pcall(require("straps.provider").image_destination, buf)
  registry.set_active_scope(last)
  if ok and dest then return dest end
  return nil, ok and reason or "unsupported PNG destination"
end

local function display_label(value)
  if type(value) ~= "string" or value == "" or #value > 4096 then return nil end
  return (value:gsub("\\", "\\\\"):gsub("[^ -~]", function(c) return ("\\x%02X"):format(c:byte()) end))
end

local function tail(request)
  local msg = request.messages[#request.messages]
  local part = msg and msg.role == "user" and #msg.content == 1 and msg.content[1]
  return part and part.type == "text" and part.text
end

local function checked_target(item)
  local ok, current = pcall(item.guard)
  return ok and current == true
end

local function current(buf, item)
  return pending[buf] == item and api.nvim_get_current_buf() == buf and api.nvim_buf_is_loaded(buf) and api.nvim_buf_get_name(buf) == item.name
    and api.nvim_buf_get_changedtick(buf) == item.tick and vim.deep_equal(destination(buf), item.dest)
    and (not item.guard or checked_target(item))
end

local function submit(buf, source, capture)
  local loop = require("straps.loop")
  if registry.active_scope() or registry.any_tool_executing() then return warn("PNG selection requires a human command") end
  if buf ~= api.nvim_get_current_buf() or not vim.b[buf].straps_session or loop.running(buf) then return warn("select an idle session buffer") end
  M.cancel(buf)
  local text = state.last_user_text(buf)
  if not text or not text:match("%S") or (state.draft_text(buf) or ""):match("%S") or tail(state.parse(buf)) ~= text then
    return warn("type the exact request in a single trailing user block and leave the composer empty")
  end
  local dest, reason = destination(buf)
  if not dest then return warn(reason or "unsupported PNG destination") end
  local item = { name = api.nvim_buf_get_name(buf), tick = api.nvim_buf_get_changedtick(buf), dest = dest }
  pending[buf] = item
  vim.defer_fn(function() revoke(buf, item) end, 120000)
  local function refuse(message)
    revoke(buf, item)
    warn(message)
  end
  local completed = false
  local function valid()
    return not completed and not registry.active_scope() and not registry.any_tool_executing()
      and current(buf, item) and not loop.running(buf)
  end
  local function done(bytes, err, guard, label)
    if completed or pending[buf] ~= item then return end
    if not valid() then return refuse("PNG selection changed") end
    completed, item.cancel = true, nil
    if type(bytes) ~= "string" then return refuse(err or "PNG capture cancelled") end
    item.guard = guard
    if type(guard) ~= "function" or not current(buf, item) then return refuse("PNG selection changed") end
    local meta, invalid = require("straps.png").inspect(bytes)
    if not meta then return refuse(invalid or "invalid PNG") end
    item.bytes, item.meta = bytes, meta
    local target = display_label(label)
    if not target then return refuse("PNG capture needs a bounded target label") end
    local function review()
      if not current(buf, item) or loop.running(buf) then return refuse("PNG submission changed") end
      local receipt = ("[straps] PNG share approved (%s; %dx%d; %d bytes)"):format(source, meta.width, meta.height, meta.bytes)
      local prompt = ("Share this PNG once?\nSource: %s (%dx%d; %d bytes)\nTarget: %s\nSession: %s (#%d)\nDestination: %s / %s / %s (%s)\nRequest:\n%s")
        :format(source, meta.width, meta.height, meta.bytes, target, display_label(item.name) or "(unnamed)", buf, dest.provider, dest.model, dest.route, dest.endpoint, text)
      local function answer(choice)
        if choice ~= 2 then return revoke(buf, item) end
        if not current(buf, item) or loop.running(buf) then return refuse("PNG submission changed") end
        require("straps.migrations").check(buf)
        item.text = text .. "\n\n" .. receipt
        local submitted = require("straps.provenance").mark(buf, text)
        state.add_to_trailing_user(buf, receipt)
        item.tick = api.nvim_buf_get_changedtick(buf)
        if not current(buf, item) or tail(state.parse(buf)) ~= item.text then return refuse("PNG submission changed") end
        item.ticket = {}
        loop.start(buf, { image_ticket = item.ticket, submitted = submitted })
        if item.ticket then revoke(buf, item) end
      end
      local relay = require("straps.relay")
      if not relay.active() then
        item.cancel = require("straps.attention").when_free(function()
          item.cancel = nil
          answer(vim.fn.confirm(prompt, "&Cancel\n&Share once", 1))
        end)
        return
      end
      local entry = { mode = "deferred", spec = relay.spec("PNG share", prompt, "Cancel", "Share once") }
      local release = require("straps.dock").defer(buf, entry)
      if not release then return revoke(buf, item) end
      local close
      item.cancel = function()
        if close then close() end
        release()
      end
      entry.done = function(choice)
        item.cancel = nil
        release()
        vim.schedule(function() if pending[buf] == item then answer(choice) end end)
      end
      close = relay.permission({ bufnr = buf, cancelled = function() return pending[buf] ~= item end }, entry)
    end
    review()
  end
  local ok, cancel = pcall(capture, buf, done, valid)
  if not ok then return refuse("PNG capture failed") end
  if type(cancel) == "function" and not completed then
    if pending[buf] == item then item.cancel = cancel else pcall(cancel) end
  end
end

function M.attach_file(path)
  submit(api.nvim_get_current_buf(), "file", function(_, done) file_capture(path, done) end)
end

function M.register_command(command, source, capture)
  assert(registry.trusted_setup_allowed(), "PNG commands require trusted setup")
  assert(type(command) == "string" and command:match("^[A-Z][a-zA-Z0-9]*$") and command ~= "StrapsAttachImage", "invalid PNG command")
  assert(type(source) == "string" and #source <= 48 and source:match("^[a-z][a-z0-9_%-]*$") and source ~= "file", "invalid PNG source name")
  assert(type(capture) == "function", "invalid PNG capture")
  api.nvim_create_user_command(command, function() submit(api.nvim_get_current_buf(), source, capture) end,
    { force = false, desc = "straps: capture and confirm a PNG from " .. source })
end
function M.begin(buf, ticket)
  local item = pending[buf]
  if not ticket then M.cancel(buf); return end
  assert(item and item.ticket == ticket and current(buf, item), "PNG submission expired")
  item.ticket = nil
  return {
    check = function(request)
      assert(current(buf, item) and tail(request) == item.text and tail(state.parse(buf)) == item.text, "PNG submission changed")
    end,
    marked = function()
      item.tick = api.nvim_buf_get_changedtick(buf)
    end,
    dispatch = function(request, ctx)
      return require("straps.provider").send_image(request, ctx, item.dest, function()
        assert(not ctx.cancelled() and current(buf, item) and tail(request) == item.text and tail(state.parse(buf)) == item.text, "PNG submission changed")
        local bytes = assert(item.bytes, "PNG already consumed")
        revoke(buf, item)
        return bytes
      end, vim.deepcopy(item.meta))
    end,
    revoke = function() revoke(buf, item) end,
  }
end

api.nvim_create_autocmd("BufUnload", { callback = function(ev) M.cancel(ev.buf) end })
api.nvim_create_autocmd("VimLeavePre", { callback = function()
  for buf in pairs(pending) do M.cancel(buf) end
end })
return M
