local M = {}
local adapter

function M.set(value)
  adapter = value
end

function M.active()
  if not adapter then return false end
  local ok, active = pcall(adapter.active)
  return ok and active == true
end

function M.message(bufnr, role, text)
  if M.active() then pcall(adapter.message, bufnr, role, text) end
end

function M.prompt(ctx, spec, accept)
  local owner, close, result = adapter
  local buf = ctx.bufnr
  local function finish(value)
    if result then return end
    result = value or "cancelled"
    if close then pcall(close, result) end
  end
  local function live()
    return not result and owner == adapter and vim.api.nvim_buf_is_loaded(buf) and not (ctx.cancelled and ctx.cancelled())
  end
  local function answer(index, text)
    if not live() or not M.active() then return false end
    if index ~= nil then
      if type(index) ~= "number" or not spec.choices[index] or text ~= nil then return false end
    elseif not spec.free or type(text) ~= "string" or text == "" then
      return false
    end
    if not live() then return false end
    return accept(index, text) == true
  end
  if M.active() and live() then
    local ok, callback = pcall(owner.prompt, buf, vim.deepcopy(spec), answer)
    if ok and type(callback) == "function" then
      close = callback
      if result then pcall(close, result) end
    else
      finish()
    end
  end
  return finish
end

function M.spec(name, preview, first, second)
  return { relay = true, name = name, title = name, preview = preview, choices = {
    { index = 1, key = first:sub(1, 1):lower(), label = first },
    { index = 2, key = second:sub(1, 1):lower(), label = second },
  } }
end

function M.confirm(ctx, present, name, preview, first, second, check)
  if not M.active() then return present() end
  local spec = M.spec(name, preview, first, second)
  spec.check = check
  return require("straps.dock").confirm(ctx, present, spec)
end

function M.permission(ctx, entry)
  local spec = entry.spec
  if not spec or not spec.relay or not spec.choices or not M.active() then return end
  local labels = {}
  for i, choice in ipairs(spec.choices) do labels[i] = choice.label end
  local text = spec.title .. "\n" .. (spec.preview or "")
  if spec.arguments then
    local ok, encoded = pcall(vim.json.encode, spec.arguments)
    if not ok then return end
    text = text .. "\nFull arguments:\n" .. encoded
  end
  local done, close, settled, result = entry.done
  entry.mode = "deferred"
  entry.done = function(index)
    if settled then return false end
    settled = true
    result = labels[index] or "cancelled"
    if close then close(result) end
    done(index)
    return true
  end
  close = M.prompt(ctx, { kind = "permission", text = text, choices = labels, free = false }, function(index)
    if entry.decided then return false end
    return entry.done(spec.choices[index].index)
  end)
  if settled then close(result) end
  return function()
    settled = true
    close(result)
  end
end

return M
