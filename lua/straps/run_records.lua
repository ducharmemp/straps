local M = {}
local uv = vim.uv
local registry = require("straps.registry")
local workflow = require("straps.workflow_observe")

local function revision(argv)
  local ok, result = pcall(function() return vim.system(argv, { cwd = vim.fn.getcwd() }):wait(3000) end)
  if ok and result.code == 0 then return vim.trim(result.stdout):match("^%x+$") end
end

function M.start(bufnr, run)
  run.session = bufnr
  local cfg = require("straps").config or {}
  if cfg.run_records ~= true then return end
  run.record = {
    session_file = vim.api.nvim_buf_get_name(bufnr), parent = registry.scope_parent(bufnr) or vim.NIL,
    started_at = os.time(), provider = require("straps.provider").resolve_provider(bufnr, cfg),
    models = {}, tokens = vim.empty_dict(), checks = {}, files = vim.empty_dict(),
  }
  run.record.snapshot_revision = revision({ "jj", "log", "-r", "@", "--no-graph", "--ignore-working-copy", "-T", "commit_id" })
    or revision({ "git", "rev-parse", "HEAD" })
end

function M.dispatch(bufnr, run)
  local record = run.record
  if not record and not workflow.find(bufnr) then return end
  local providers, cfg = require("straps.provider"), require("straps").config or {}
  local provider = providers.resolve_provider(bufnr, cfg)
  local model = providers.resolve_model(provider, bufnr, cfg) or "unknown"
  local dispatch = { session = bufnr, model = model }
  if not record then return dispatch end
  if not record.tokens[model] then
    record.models[#record.models + 1] = model
    record.tokens[model] = { input = 0, output = 0 }
  end
  dispatch.tokens = record.tokens[model]
  return dispatch
end

function M.usage(dispatch, response)
  if not dispatch or type(response) ~= "table" then return end
  local usage = response.usage
  if type(usage) ~= "table" then return end
  local input, output = tonumber(usage.input_tokens) or 0, tonumber(usage.output_tokens) or 0
  local tokens = dispatch.tokens
  if tokens then
    tokens.input = tokens.input + input
    tokens.output = tokens.output + output
  end
  local observer = workflow.find(dispatch.session)
  if observer and observer.usage then observer.usage(input + output, dispatch.model, input, output) end
end

local function hash(path, buf)
  local state = require("straps.state")
  local stat = uv.fs_stat(path)
  buf = buf or state.find_buf(path)
  if buf and vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified then
    return vim.fn.sha256(state.live_bytes(buf))
  end
  if stat and stat.type == "file" then
    local file = io.open(path, "rb")
    if not file then return end
    local bytes = file:read("*a")
    file:close()
    if bytes then return vim.fn.sha256(bytes) end
  end
end

local function digest(path, buf)
  local ok, value = pcall(hash, path, buf)
  return ok and value or vim.NIL
end

function M.observe(target, session)
  local loop = package.loaded["straps.loop"]
  session = session or registry.active_scope()
  local observer = workflow.find(session)
  local record = loop and loop.run_record and loop.run_record(session)
  if not record and not observer then return end
  local buf = type(target) == "number" and target or nil
  local path = buf and vim.api.nvim_buf_get_name(buf) or target
  if path == "" or require("straps.state").has_uri_scheme(path) then return end
  if record and not record.files[path] then record.files[path] = { first = digest(path, buf) } end
  if observer and observer.file then observer.file(path, false) end
end

function M.append(record)
  local line = vim.json.encode(record) .. "\n"
  local dir = vim.fn.stdpath("state") .. "/straps"
  vim.fn.mkdir(dir, "p", 448)
  local path = dir .. "/runs.jsonl"
  local stat = uv.fs_lstat(path)
  assert(not stat or (stat.type == "file" and stat.nlink == 1), "expected a private file: " .. path)
  local fd = assert(uv.fs_open(path, "a", 384))
  local ok, err = pcall(function()
    local opened = assert(uv.fs_fstat(fd))
    local current = assert(uv.fs_lstat(path))
    assert(current.type == 'file' and opened.nlink == 1 and current.dev == opened.dev and current.ino == opened.ino,
      'run record destination changed')
    assert(uv.fs_fchmod(fd, 384))
    local n, why = uv.fs_write(fd, line, -1)
    assert(n == #line, why or "short write")
  end)
  local closed, why = uv.fs_close(fd)
  if not ok then error(err, 0) end
  assert(closed, why)
end

function M.finish(run, reason)
  workflow.stopped(run.session, reason)
  local record = run.record
  if not record then return end
  run.record = nil
  record.ended_at, record.reason, record.turns = os.time(), reason, run.turns
  for path, file in pairs(record.files) do file.last = digest(path) end
  local ok, err = pcall(M.append, record)
  if not ok then pcall(vim.notify, "straps: cannot write run record: " .. tostring(err), vim.log.levels.WARN) end
end

return M
