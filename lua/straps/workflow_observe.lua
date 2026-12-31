local M = {}
local registry = require("straps.registry")
local observers = {}

function M.attach(child, observer)
  observers[child] = observer
end

function M.detach(child)
  observers[child] = nil
end

function M.find(session)
  if not next(observers) then return end
  while session do
    if observers[session] then return observers[session] end
    session = registry.scope_parent(session)
  end
end

function M.written(session, target)
  local observer = M.find(session)
  if not observer or not observer.file then return end
  local path = type(target) == "number" and vim.api.nvim_buf_get_name(target) or target
  if path ~= "" and not require("straps.state").has_uri_scheme(path) then observer.file(path, true) end
end

function M.stopped(child, reason)
  local observer = observers[child]
  if observer and observer.stopped then observer.stopped(child, reason) end
end

return M
