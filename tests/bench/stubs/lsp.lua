local count = tonumber(vim.env.BENCH_LSP_N) or 1
local stdin, stdout = io.stdin, io.stdout

local function send(msg)
  local body = vim.json.encode(msg)
  stdout:write(("Content-Length: %d\r\n\r\n%s"):format(#body, body))
  stdout:flush()
end

local function read()
  local length
  while true do
    local line = stdin:read("*l")
    if not line then return nil end
    line = line:gsub("\r$", "")
    if line == "" then break end
    local n = line:match("^Content%-Length:%s*(%d+)")
    if n then length = tonumber(n) end
  end
  return vim.json.decode(stdin:read(length))
end

local function function_line(i) return (i - 1) * 5 + 2 end

local function range(line, a, b)
  return { start = { line = line, character = a }, ["end"] = { line = line, character = b } }
end

local function locations(uri)
  local out = {}
  for i = 1, count do out[i] = { uri = uri, range = range(function_line(i), 11, 11 + #tostring(i) + 2) } end
  return out
end

local function diagnostics(uri)
  local out = {}
  for i = 1, count do
    out[i] = { range = range(function_line(i) + 1, 8, 13), severity = 2, source = "bench", message = ("unused total %d"):format(i) }
  end
  return { uri = uri, diagnostics = out }
end

local function edit_for(uri)
  return { changes = { [uri] = { { range = range(0, 0, 0), newText = "-- bench\n" } } } }
end

local handlers = {}

handlers.initialize = function()
  return {
    capabilities = {
      textDocumentSync = 1,
      definitionProvider = true, declarationProvider = true, implementationProvider = true,
      typeDefinitionProvider = true, referencesProvider = true, hoverProvider = true,
      workspaceSymbolProvider = true, documentSymbolProvider = true, renameProvider = true,
      codeActionProvider = true, documentFormattingProvider = true, documentRangeFormattingProvider = true,
    },
    serverInfo = { name = "bench-lsp" },
  }
end

local function locate(params) return locations(params.textDocument.uri) end
handlers["textDocument/definition"] = locate
handlers["textDocument/declaration"] = locate
handlers["textDocument/implementation"] = locate
handlers["textDocument/typeDefinition"] = locate
handlers["textDocument/references"] = locate

handlers["textDocument/hover"] = function()
  return { contents = { kind = "markdown", value = "```lua\nfunction M.fn1(a: number, b: number): number\n```" } }
end

handlers["workspace/symbol"] = function()
  local out = {}
  for i = 1, count do
    out[i] = { name = ("fn%d"):format(i), kind = 12, location = { uri = _G.bench_uri or "file:///bench.lua", range = range(function_line(i), 0, 20) } }
  end
  return out
end

handlers["textDocument/documentSymbol"] = function()
  local out = {}
  for i = 1, count do
    out[i] = { name = ("M.fn%d"):format(i), kind = 12, range = { start = { line = function_line(i), character = 0 }, ["end"] = { line = function_line(i) + 3, character = 3 } },
      selectionRange = range(function_line(i), 11, 15) }
  end
  return out
end

handlers["textDocument/rename"] = function(params)
  local edits = {}
  for i = 1, count do edits[i] = { range = range(function_line(i) + 1, 8, 13), newText = params.newName } end
  for i = 1, count do edits[#edits + 1] = { range = range(function_line(i) + 2, 9, 14), newText = params.newName } end
  return { changes = { [params.textDocument.uri] = edits } }
end

handlers["textDocument/codeAction"] = function(params)
  return { { title = "insert bench header", kind = "quickfix", edit = edit_for(params.textDocument.uri),
    diagnostics = params.context and params.context.diagnostics or nil } }
end

handlers["textDocument/formatting"] = function()
  local edits = {}
  for i = 1, count do edits[i] = { range = range(function_line(i) + 2, 0, 2), newText = "    " } end
  return edits
end
handlers["textDocument/rangeFormatting"] = handlers["textDocument/formatting"]

handlers.shutdown = function() return vim.NIL end

while true do
  local msg = read()
  if not msg then break end
  if msg.method == "exit" then break end
  if msg.method == "textDocument/didOpen" then
    _G.bench_uri = msg.params.textDocument.uri
    send({ jsonrpc = "2.0", method = "textDocument/publishDiagnostics", params = diagnostics(msg.params.textDocument.uri) })
  elseif msg.id and msg.method then
    local handler = handlers[msg.method]
    if handler then
      send({ jsonrpc = "2.0", id = msg.id, result = handler(msg.params or {}) })
    else
      send({ jsonrpc = "2.0", id = msg.id, result = vim.NIL })
    end
  end
end
