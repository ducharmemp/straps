local SECONDS = 6
local has_limit, missing = pcall(function()
  local ffi = require("ffi")
  ffi.cdef("unsigned int alarm(unsigned int seconds);")
  ffi.C.alarm(SECONDS)
end)
if not has_limit then return io.stdout:write("no the system call alarm is missing: ", tostring(missing)) end

local own = {}
for _, address in ipairs(arg) do own[address] = true end
for _, address in ipairs(vim.fn.serverlist()) do own[address] = true end

local RUNNING = "vim.tbl_map(vim.api.nvim_buf_get_name, "
  .. "(vim.tbl_get(package.loaded, 'straps.loop', 'running_sessions') or function() return {} end)())"
local QUERY = ([[filter(map(getbufinfo({'bufloaded': 1}), {_, b -> b.name}) + luaeval("%s"), {_, n -> n =~# '\.straps$'})]]):format(RUNNING)

local function is_gone(address)
  local pipe, answered, problem = assert(vim.uv.new_pipe()), false, nil
  pipe:connect(address, function(err) answered, problem = true, err end)
  while not answered do vim.uv.run("once") end
  pipe:close()
  assert(not problem or problem == "ECONNREFUSED" or problem == "ENOENT", problem)
  return problem ~= nil
end

local function sessions_of(address)
  local channel = vim.fn.sockconnect("pipe", address, { rpc = true })
  local names = vim.rpcrequest(channel, "nvim_eval", QUERY)
  vim.fn.chanclose(channel)
  return names
end

local found, current = {}, "the list of servers"
local ok, problem = pcall(function()
  local root = vim.fs.normalize(vim.fn.stdpath("run") .. "/..")
  local function is_server(name) return name:match("nvim.*") end
  for _, address in ipairs(vim.fs.find(is_server, { path = root, type = "socket", limit = math.huge })) do
    if not own[address] then
      current = address
      if not is_gone(address) then
        io.stderr:write("asking ", address, "\n")
        vim.list_extend(found, sessions_of(address))
      end
    end
  end
end)
io.stdout:write(ok and "ok " .. vim.base64.encode(vim.mpack.encode(found)) or "no " .. current .. ": " .. tostring(problem))
