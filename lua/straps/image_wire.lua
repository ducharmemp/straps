local M = {}

local MiB = 1024 * 1024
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

function M.tokens(images)
  local total = 0
  for _, image in ipairs(images) do
    total = total + 4096 + 8 * math.ceil(integer(image.width) / 32) * math.ceil(integer(image.height) / 32)
  end
  return total
end

local function check_budget(payload, dest, reserve, ctx, images)
  assert(vim.islist(images) and #images >= 1 and #images <= 8)
  local png = require("straps.png")
  local bytes = 0
  for _, image in ipairs(images) do
    local w, h = integer(image.width), integer(image.height)
    assert(w <= png.MAX_SIDE and h <= png.MAX_SIDE and w * h <= png.MAX_PIXELS and integer(image.bytes) <= png.MAX_BYTES)
    bytes = bytes + image.bytes
  end
  assert(bytes <= 16 * MiB and #payload + math.ceil(bytes * 4 / 3) <= 28 * MiB)
  local input = #payload + M.tokens(images)
  local config = require("straps").config
  local cfg = vim.tbl_extend("force", {}, config.context_management or {}, vim.b[ctx.bufnr].straps_context_management or {})
  local entry = ctx.model_entry or {}
  local window, allowance = math.huge, math.huge
  if entry.context then
    if dest.provider == "anthropic" then allowance = integer(entry.context) else window = integer(entry.context) end
  end
  for _, cap in pairs({ cfg.context_limit, entry.context_limit }) do window = math.min(window, integer(cap)) end
  local output = dest.route == "codex" and 128000 or integer(reserve)
  if cfg.output_reserve then output = math.max(output, integer(cfg.output_reserve)) end
  allowance = math.min(allowance, window - output)
  for _, cap in pairs({ cfg.input_limit, entry.input_limit }) do allowance = math.min(allowance, integer(cap)) end
  assert(allowance < math.huge and input + integer(cfg.reserve_tokens or 4096) <= allowance)
end

local function prepare(argv)
  local curl = assert(vim.uv.fs_realpath(vim.fn.exepath("curl")))
  for i, arg in ipairs(argv) do
    if arg == "-H" then assert(type(argv[i + 1]) == "string" and not argv[i + 1]:find("[%c]")) end
  end
  vim.list_extend(argv, { "--noproxy", "*", "--proxy", "", "--proto", "=https", "--max-redirs", "0", "--retry", "0", "--fail" })
  argv[1] = curl
  table.insert(argv, 2, "-q")
end

local function options(body)
  local payload = vim.json.encode(body)
  assert(#payload <= 28 * MiB)
  return { stdin = payload, clear_env = true, env = {} }
end

local function part(anthropic, media, encoded)
  if anthropic then return { type = "image", source = { type = "base64", media_type = media, data = encoded } } end
  return { type = "input_image", image_url = "data:" .. media .. ";base64," .. encoded }
end

function M.attach(argv, payload, dest, reserve, ctx, meta, claim)
  check_budget(payload, dest, reserve, ctx, { meta })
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
  prepare(argv)
  local raw = claim()
  assert(type(raw) == "string" and #raw == meta.bytes)
  local w, h = dimensions(raw)
  assert(w == meta.width and h == meta.height)
  tail.content[#tail.content + 1] = part(anthropic, "image/png", vim.base64.encode(raw))
  return options(body)
end

local function insert_images(body, anthropic, images)
  local found = {}
  local text_type = anthropic and "text" or "input_text"
  local function split(block, call_id, out)
    local matches = {}
    for i, image in ipairs(images) do
      if image.call_id == call_id then
        local first, last = block.text:find(image.receipt, 1, true)
        if first then
          assert(not found[i] and not block.text:find(image.receipt, first + 1, true))
          found[i] = true
          matches[#matches + 1] = { last = last, first = first, image = image }
        end
      end
    end
    if #matches == 0 then out[#out + 1] = block; return end
    table.sort(matches, function(a, b) return a.first < b.first end)
    local from = 1
    for _, match in ipairs(matches) do
      assert(match.first >= from)
      out[#out + 1] = { type = text_type, text = block.text:sub(from, match.last) }
      local image = match.image
      local attachment = part(anthropic, image.media_type, image.encoded)
      if not anthropic then attachment.detail = "high" end
      out[#out + 1] = attachment
      from = match.last + 1
    end
    if from <= #block.text then out[#out + 1] = { type = text_type, text = block.text:sub(from) } end
    out[#out].cache_control = block.cache_control
  end
  local function expand(content, call_id)
    local out = {}
    if type(content) == "string" then
      split({ type = text_type, text = content }, call_id, out)
      if #out == 1 then return content end
    else
      for _, block in ipairs(content) do
        if block.type == text_type then
          split(block, call_id, out)
        else
          if block.type == "tool_result" then block.content = expand(block.content, assert(block.tool_use_id)) end
          out[#out + 1] = block
        end
      end
    end
    return out
  end
  for _, msg in ipairs(anthropic and body.messages or body.input) do
    if msg.role == "user" then msg.content = expand(msg.content)
    elseif msg.type == "function_call_output" then msg.output = expand(msg.output, assert(msg.call_id)) end
  end
  for i in ipairs(images) do assert(found[i]) end
end

function M.attach_all(argv, payload, dest, reserve, ctx, claim)
  prepare(argv)
  local body = vim.json.decode(payload)
  assert(body.model == dest.model)
  local images = claim()
  check_budget(payload, dest, reserve, ctx, images)
  for _, image in ipairs(images) do
    assert(image.media_type == "image/png" or image.media_type == "image/jpeg" or image.media_type == "image/webp")
    assert(type(image.receipt) == "string" and image.receipt ~= "")
    assert(type(image.encoded) == "string" and #image.encoded == 4 * math.ceil(image.bytes / 3))
  end
  insert_images(body, dest.provider == "anthropic", images)
  return options(body)
end

return M
