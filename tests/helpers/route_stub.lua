local M = {}

local ROUTE = {
  provider = "anthropic",
  base = "https://route-stub.invalid",
  endpoint = "https://route-stub.invalid/v1/messages",
  auth = "none",
  definitions = {},
  transport = { curl = { "/stub/curl", 0, 0, 0, 0, 0 } },
}

function M.install()
  require("straps.delegation").resolve_route = function() return vim.deepcopy(ROUTE) end
end

return M
