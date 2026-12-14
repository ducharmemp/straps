local M = {}

M.SLOW_MS = 50
M.CEILING_MS = 150
M.DEFAULT_SLACK_MS = 10
M.GROWTH = { constant = 2, linear = 4.5 }

function M.latencies(sent, handled, from)
  local out = {}
  for i = 1, math.min(#sent, #handled) do
    if sent[i] >= from then out[#out + 1] = (handled[i] - sent[i]) / 1e6 end
  end
  return out
end

function M.summarize(lat, slow_ms)
  slow_ms = slow_ms or M.SLOW_MS
  local gap, slow, inside = 0, 0, false
  for _, v in ipairs(lat) do
    if v > gap then gap = v end
    if v > slow_ms then
      if not inside then slow = slow + 1 end
      inside = true
    else
      inside = false
    end
  end
  return { gap = gap, slow = slow }
end

function M.median(values)
  local copy = vim.deepcopy(values)
  table.sort(copy)
  local n = #copy
  if n == 0 then return nil end
  if n % 2 == 1 then return copy[(n + 1) / 2] end
  return (copy[n / 2] + copy[n / 2 + 1]) / 2
end

function M.reduce(samples)
  local gaps, slows = {}, {}
  for i, s in ipairs(samples) do gaps[i], slows[i] = s.gap, s.slow end
  return { gap = M.median(gaps), slow = M.median(slows), gaps = gaps }
end

function M.factor(class, n)
  local factor = assert(M.GROWTH[class], "unknown growth class " .. tostring(class))
  if class == "linear" and n and n > 1 then return factor * (4 * n - 1) / (4 * (n - 1)) end
  return factor
end

local function scaling(class, base, at_n, at_4n, slack, n)
  local factor = M.factor(class, n)
  slack = slack or M.DEFAULT_SLACK_MS
  return at_4n.gap - base.gap, factor * math.max(0, at_n.gap - base.gap) + slack, factor, slack
end

function M.check_axis(class, base, at_n, at_4n, slack, n)
  local failures = {}
  local lhs, rhs, factor
  lhs, rhs, factor, slack = scaling(class, base, at_n, at_4n, slack, n)
  if lhs > rhs and at_4n.gap > M.SLOW_MS then
    failures[#failures + 1] = ("scaling: gap(4n) - base = %.1f ms > %.1f x max(0, gap(n) - base) + %.0f = %.1f ms")
      :format(lhs, factor, slack, rhs)
  end
  if at_4n.slow > at_n.slow + 1 then
    failures[#failures + 1] = ("slow slices: %d at 4n > %d at n + 1"):format(at_4n.slow, at_n.slow)
  end
  if at_4n.gap > M.CEILING_MS then
    failures[#failures + 1] = ("ceiling: gap(4n) = %.1f ms > %d ms"):format(at_4n.gap, M.CEILING_MS)
  end
  return failures
end

function M.check_ceiling(base)
  if base.gap > M.CEILING_MS then
    return { ("ceiling: gap = %.1f ms > %d ms"):format(base.gap, M.CEILING_MS) }
  end
  return {}
end

function M.within_margin(class, base, at_n, at_4n, slack, margin, n)
  local lhs, rhs = scaling(class, base, at_n, at_4n, slack, n)
  return lhs <= rhs * (1 - margin) and at_4n.gap <= M.CEILING_MS * (1 - margin) and at_4n.slow <= at_n.slow
end

function M.ceiling_within_margin(base, margin)
  return base.gap <= M.CEILING_MS * (1 - margin)
end

function M.worse_than(stored, measured, band)
  local out = {}
  for _, key in ipairs({ "n", "4n" }) do
    local s, m = stored[key], measured[key]
    if s and m and m.gap > s.gap * (1 + band) then
      out[#out + 1] = ("known-slow: gap(%s) = %.1f ms is more than %d%% above the stored %.1f ms")
        :format(key, m.gap, band * 100, s.gap)
    end
    if s and m and m.slow > s.slow then
      out[#out + 1] = ("known-slow: slow(%s) = %d is above the stored %d"):format(key, m.slow, s.slow)
    end
  end
  return out
end

return M
