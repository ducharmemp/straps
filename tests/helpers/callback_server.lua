local M = {}

function M.stub(oauth)
  local state = { servers = {}, err = nil }
  oauth.callback_server = function(spec)
    if state.err then return nil, state.err end
    local s = { spec = spec, closed = 0 }
    s.close = function() s.closed = s.closed + 1 end
    state.servers[#state.servers + 1] = s
    return s
  end
  function state.last() return state.servers[#state.servers] end
  return state
end

function M.connect(host, port)
  local conn = { data = "", done = false, connected = false }
  conn.tcp = vim.uv.new_tcp()
  conn.tcp:connect(host, port, function(err)
    if err then
      conn.err, conn.done = err, true
      if not conn.tcp:is_closing() then conn.tcp:close() end
      return
    end
    conn.connected = true
    conn.tcp:read_start(function(rerr, chunk)
      if rerr or not chunk then
        conn.read_err = rerr
        conn.done = true
        if not conn.tcp:is_closing() then conn.tcp:close() end
        return
      end
      conn.data = conn.data .. chunk
    end)
  end)
  assert(vim.wait(2000, function() return conn.connected or conn.done end, 5), "connect never called back")
  function conn.send(raw) conn.tcp:write(raw) end
  function conn.wait(ms)
    assert(vim.wait(ms or 5000, function() return conn.done end, 5), "response never ended: " .. conn.data)
    conn.status = tonumber(conn.data:match("^HTTP/1%.1 (%d+)"))
    return conn
  end
  function conn.close()
    if not conn.tcp:is_closing() then conn.tcp:close() end
  end
  return conn
end

function M.request(host, port, raw)
  local conn = M.connect(host, port)
  assert(not conn.err, "connect failed: " .. tostring(conn.err))
  conn.send(raw)
  return conn.wait()
end

function M.get(host, port, target, host_header)
  return M.request(host, port, ("GET %s HTTP/1.1\r\nHost: %s\r\nUser-Agent: test\r\n\r\n"):format(target,
    host_header or ((host:find(":", 1, true) and ("[" .. host .. "]") or host) .. ":" .. port)))
end

function M.refused(host, port)
  local conn = M.connect(host, port)
  conn.close()
  return conn.err ~= nil
end

function M.start_real_login(real_server, registry, oauth, fn, opts)
  local holder = {}
  local url = registry.call(fn, vim.tbl_extend("force", { open = function() end }, opts or {}, {
    serve = function(spec)
      holder.srv = assert(real_server(vim.tbl_extend("force", spec, { port = 0 })))
      return holder.srv
    end,
  }))
  return holder.srv, oauth.parse_query(url:match("%?(.*)$"))
end

return M
