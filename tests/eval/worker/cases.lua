local cases = {}
local dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h")
local function add(id, task, expected)
  local input = table.concat(vim.fn.readfile(dir .. "/" .. id .. ".txt"), "\n")
  cases[#cases + 1] = {
    id = id, task = task .. " Call finish with only the answer in the answer field.\n\nInput:\n" .. input,
    tools = { "finish" }, expected = expected,
    timeout_ms = 180000, max_turns = 12,
  }
end

add("imports", "List the distinct external packages in lexical order, comma separated. Use the first path segment for bare imports. Ignore relative paths.", "axios,lodash,react")
add("release", "Select the highest stable version below 2.0.0. Compare numeric components. Ignore prereleases and yanked rows.", "1.12.10")
add("routes", "Resolve each path by first matching rule. A colon consumes one segment and * consumes any suffix. Join handlers with commas.", "profile,settings,user,fallback,settings")
add("ledger", "Sum the last signed amount for each transaction ID, excluding IDs whose final action is void. Report integer cents.", "1275")
add("build", "Each line names a target then its prerequisites. Starting from app, list its build order. At each step pick the alphabetically first ready target in the closure. Separate with commas.", "base,codec,io,net,ui,app")
add("cache", "Simulate a capacity-three least recently used cache. Reads of missing keys do nothing. Puts insert or refresh keys. Report keys from least to most recent, comma separated.", "c,f,b")
add("schedule", "Jobs give start, end and reward. Pick a maximum reward non-overlapping set. Jobs may touch. Report total reward as an integer.", "29")
add("replicas", "Each row gives key, revision, replica and value. Choose highest revision per key, breaking ties by lexically greatest replica. Omit tombstones (-). Sort keys and join key=value pairs with commas.", "a=5,d=7,f=8")
add("ranges", "Union the inclusive integer ranges, then remove all excluded ranges. Return maximal consecutive intervals as a-b separated by commas, even for singletons.", "1-2,6-6,8-12,17-18,21-21,27-28")
add("matrix", "Count paths from S to E moving right or down. Avoid # and visit exactly one + cell. Report the count as a decimal integer.", "53")
add("locks", "Events give a thread then +lock or -lock. Add a directed edge from every held lock to each lock acquired by that thread. List all locks in directed cycles alphabetically with commas.", "a,b,c,d")
add("packing", "Each row gives item, weight, value. Maximize value within weight 19 with each item available once. Report the maximum as an integer.", "63")
add("queue", "One server processes nonpreemptive jobs. Rows give id, arrival, duration, priority. When free choose the highest priority ready job then earliest arrival. Include arrivals at completion time. Report sum of waiting times before service.", "131")
add("patches", "Apply each splice in order to the initial string. Each row gives zero-based start, number of characters to delete and replacement (- means empty). Use current coordinates. Report the final string.", "zZzfoQRjwrrnYKpuvWXyz")
add("paging", "Simulate four initially empty page frames. On a miss evict the page whose next use is farthest away, preferring pages never used again. Count all misses, including initial fills.", "23")
return cases
