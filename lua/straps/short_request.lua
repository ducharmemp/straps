local M = {}

M.THINKING_TOKENS = 8192

function M.thinking_tokens(entry)
  entry = entry or {}
  if entry.thinking == "budget" then return 0 end
  local context = tonumber(entry.context)
  return context and math.min(M.THINKING_TOKENS, math.floor(context / 4)) or M.THINKING_TOKENS
end

function M.output_tokens(entry, answer_tokens, thinking_tokens)
  local total, most = answer_tokens + (thinking_tokens or M.thinking_tokens(entry)), tonumber(entry and entry.max_output)
  return most and math.min(total, most) or total
end

function M.effort(provider, entry)
  if type(entry) ~= "table" then return nil end
  if provider ~= "openai" then return entry.thinking == "adaptive" and "low" or nil end
  if entry.reasoning ~= true and entry.reasoning_effort ~= true then return nil end
  local levels = require("straps.oauth").flatten_levels(entry.supported_reasoning_levels)
  return (not levels or vim.tbl_contains(levels, "low")) and "low" or nil
end

function M.cut_off(tokens)
  return "the model reached its output limit" .. (tokens and (" of " .. tokens .. " tokens") or "") .. " before it finished"
end

return M
