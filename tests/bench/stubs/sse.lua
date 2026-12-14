local port_file, deltas = arg[1], tonumber(arg[2]) or 1

local function event(name, data)
  return "event: " .. name .. "\ndata: " .. vim.json.encode(data) .. "\n\n"
end

local function stream()
  local parts = {
    event("message_start", { type = "message_start", message = { usage = { input_tokens = 42 } } }),
    event("content_block_start", { type = "content_block_start", index = 0, content_block = { type = "text", text = "" } }),
  }
  for i = 1, deltas do
    parts[#parts + 1] = event("content_block_delta", { type = "content_block_delta", index = 0,
      delta = { type = "text_delta", text = ("streamed line %d of the bench answer\n"):format(i) } })
  end
  parts[#parts + 1] = event("content_block_stop", { type = "content_block_stop", index = 0 })
  parts[#parts + 1] = event("message_delta", { type = "message_delta", delta = { stop_reason = "end_turn" }, usage = { output_tokens = deltas } })
  parts[#parts + 1] = event("message_stop", { type = "message_stop" })
  local body = table.concat(parts)
  return "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: " .. #body .. "\r\nConnection: close\r\n\r\n" .. body
end

local server = vim.uv.new_tcp()
assert(server:bind("127.0.0.1", 0))
server:listen(16, function(err)
  if err then return end
  local client = vim.uv.new_tcp()
  server:accept(client)
  local buf, header_end, clen, continued = "", nil, nil, false
  client:read_start(function(rerr, chunk)
    if rerr or not chunk then return end
    buf = buf .. chunk
    if not header_end then
      local he = buf:find("\r\n\r\n", 1, true)
      if he then
        header_end = he + 3
        clen = tonumber(buf:match("[Cc]ontent%-[Ll]ength:%s*(%d+)")) or 0
        if not continued and buf:lower():find("expect:%s*100%-continue") then
          continued = true
          client:write("HTTP/1.1 100 Continue\r\n\r\n")
        end
      end
    end
    if header_end and #buf >= header_end + clen then
      client:write(stream(), function() client:shutdown(function() client:close() end) end)
    end
  end)
end)
local f = assert(io.open(port_file, "w"))
f:write(tostring(server:getsockname().port))
f:close()
local parent = vim.uv.os_getppid()
vim.wait(10 * 60 * 1000, function() return vim.uv.os_getppid() ~= parent end, 50)
