local M = {}

local windows = {
  anthropic = { ["api-key"] = { ["claude-opus-4-8"] = 1000000, ["claude-sonnet-5"] = 1000000, ["claude-sonnet-4-6"] = 1000000,
    ["claude-haiku-4-5-20251001"] = 200000 } },
  openai = { ["api-key"] = { ["gpt-5"] = 400000, ["gpt-5-mini"] = 400000 }, codex = { ["gpt-5"] = 200000 } },
}

function M.supports(provider, route, model)
  return vim.tbl_get(windows, provider, route, model) ~= nil
end

local function integer(n)
  assert(type(n) == "number" and n > 0 and n < math.huge and n == math.floor(n))
  return n
end

local function dimensions(bytes)
  assert(bytes:sub(1, 16) == "\137PNG\r\n\26\n\0\0\0\13IHDR")
  local function word(at)
    local a, b, c, d = bytes:byte(at, at + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  return word(17), word(21)
end

local function check_budget(payload, dest, reserve, ctx, meta)
  local w, h = integer(meta.width), integer(meta.height)
  local png = require("straps.png")
  assert(w <= png.MAX_SIDE and h <= png.MAX_SIDE and w * h <= png.MAX_PIXELS and integer(meta.bytes) <= png.MAX_BYTES)
  local input = #payload + 4096 + 8 * math.ceil(w / 32) * math.ceil(h / 32)
  local config = require("straps").config
  local cfg = vim.tbl_extend("force", {}, config.context_management or {}, vim.b[ctx.bufnr].straps_context_management or {})
  local entry = ctx.model_entry or {}
  local native = windows[dest.provider][dest.route][dest.model]
  local window, allowance = math.huge, math.huge
  if dest.provider == "anthropic" then
    allowance = math.min(native, integer(entry.context or native))
  else
    window = math.min(native, integer(entry.context or native))
  end
  for _, cap in pairs({ cfg.context_limit, entry.context_limit }) do window = math.min(window, integer(cap)) end
  local output = dest.route == "codex" and 128000 or integer(reserve)
  if cfg.output_reserve then output = math.max(output, integer(cfg.output_reserve)) end
  allowance = math.min(allowance, window - output)
  for _, cap in pairs({ cfg.input_limit, entry.input_limit }) do allowance = math.min(allowance, integer(cap)) end
  assert(input + integer(cfg.reserve_tokens or 4096) <= allowance)
end

function M.attach(argv, payload, dest, reserve, ctx, meta, claim)
  check_budget(payload, dest, reserve, ctx, meta)
  local body = vim.json.decode(payload)
  assert(body.model == dest.model)
  local anthropic = dest.provider == "anthropic"
  local msgs = anthropic and body.messages or body.input
  local tail = msgs[#msgs]
  assert(tail and tail.role == "user")
  if type(tail.content) == "string" then
    tail.content = { { type = anthropic and "text" or "input_text", text = tail.content } }
  end
  assert(type(tail.content) == "table" and #tail.content > 0)
  local curl = assert(vim.uv.fs_realpath(vim.fn.exepath("curl")))
  for i, arg in ipairs(argv) do
    if arg == "-H" then assert(type(argv[i + 1]) == "string" and not argv[i + 1]:find("[%c]")) end
  end
  local raw = claim()
  assert(type(raw) == "string" and #raw == meta.bytes)
  local w, h = dimensions(raw)
  assert(w == meta.width and h == meta.height)
  local encoded = vim.base64.encode(raw)
  tail.content[#tail.content + 1] = anthropic and { type = "image", source = { type = "base64", media_type = "image/png", data = encoded } }
    or { type = "input_image", image_url = "data:image/png;base64," .. encoded }
  vim.list_extend(argv, { "--noproxy", "*", "--proxy", "", "--proto", "=https", "--max-redirs", "0", "--retry", "0", "--fail" })
  argv[1] = curl
  table.insert(argv, 2, "-q")
  return { stdin = vim.json.encode(body), clear_env = true, env = {} }
end

return M
