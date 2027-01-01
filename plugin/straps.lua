-- plugin/straps.lua — user commands. No heavy requires at load time;
-- everything is lazy-required inside callbacks.

if vim.g.loaded_straps then
  return
end
vim.g.loaded_straps = true

local function resolve_session()
  return require("straps.ui").require_session(vim.api.nvim_get_current_buf())
end

local function ensure_setup()
  if not require("straps.registry").get("fn.provider") then
    require("straps").setup()
  end
end

local function command(name, fn, opts)
  vim.api.nvim_create_user_command(name, function(o)
    ensure_setup()
    return fn(o)
  end, opts)
end

-- Turn a command's parsed <mods> into a :split command string, so window
-- placement modifiers (`:vertical`, `:botright`, `:leftabove`, …) prefixed to
-- our commands open the session window that way — `:vertical Straps` is a
-- vsplit. smods.split ("", "botright", "topleft", "belowright", "aboveleft")
-- is Neovim's parse of the placement; smods.vertical carries `:vertical`.
-- Anything unset falls through to a plain horizontal "split".
local function split_cmd_of(smods)
  local prefix = smods and smods.split ~= "" and smods.split or ""
  local verb = smods and smods.vertical and "vsplit" or "split"
  return (prefix ~= "" and (prefix .. " ") or "") .. verb
end

-- `nvim - +Straps`: stdin lands in a buffer before -c commands run; remember
-- which one so :Straps can seed the session with it. VimEnter clears the
-- record, so a later interactive :Straps never swallows the user's buffer.
local stdin_group = vim.api.nvim_create_augroup("straps_stdin", { clear = true })
vim.api.nvim_create_autocmd("StdinReadPost", {
  group = stdin_group,
  callback = function(ev) vim.g.straps_stdin_buf = ev.buf end,
})
vim.api.nvim_create_autocmd("VimEnter", {
  group = stdin_group,
  callback = function() vim.g.straps_stdin_buf = nil end,
})

-- `:Straps [categories] [-- instruction]`: the text before the first
-- whitespace-delimited `--` is permission categories (comma/space separated,
-- `all` = every grantable one); the text after it is the instruction, kept
-- verbatim apart from trimming. Returns cats (list), instruction (string|nil).
local function parse_straps_args(args)
  local padded = " " .. args .. " "
  local s, e = padded:find("%s%-%-%s")
  local cats_text, instruction
  if s then
    cats_text = padded:sub(1, s)
    instruction = vim.trim(padded:sub(e))
    if instruction == "" then instruction = nil end
  else
    cats_text = padded
  end
  local cats, all = {}, false
  for tok in cats_text:gmatch("[^%s,]+") do
    if tok == "all" then all = true else cats[#cats + 1] = tok end
  end
  if all then
    for _, c in ipairs(require("straps.ui").grantable_categories()) do
      cats[#cats + 1] = c
    end
  end
  return cats, instruction
end

-- A session argument is an explicit path or the basename of a saved session.
local function saved_session(arg, name)
  if vim.fn.filereadable(arg) == 1 then return vim.fn.fnamemodify(arg, ":p") end
  for _, s in ipairs(require("straps.state").list_sessions()) do
    if s.name == arg then return s.path end
  end
  vim.notify(("straps: no such session: %s (try :%s<Tab>)"):format(arg, name), vim.log.levels.WARN)
end

local function complete_session(arglead)
  local ok, state = pcall(require, "straps.state")
  if not ok then
    return {}
  end
  local names = {}
  for _, s in ipairs(state.list_sessions()) do
    if s.name:find(arglead, 1, true) == 1 then
      names[#names + 1] = s.name
    end
  end
  return names
end

command("Straps", function(opts)
  local cats, instruction = parse_straps_args(opts.args)
  require("straps.ui").open_session(split_cmd_of(opts.smods), {
    grants = cats,
    instruction = instruction,
    send = opts.bang,
    explicit_split = opts.smods.split ~= "" or opts.smods.vertical,
  })
end, {
  nargs = "*",
  bang = true,
  complete = function(arglead)
    ensure_setup()
    local items = require("straps.ui").grantable_categories()
    items = vim.list_extend({ "all", "--" }, items)
    return vim.tbl_filter(function(it) return it:find(arglead, 1, true) == 1 end, items)
  end,
  desc = "straps: open a new session (:vertical for a vsplit);"
    .. " [categories] pre-grant permissions, `-- text` seeds the request, ! sends it",
})

command("StrapsAsk", function(opts)
  require("straps.ask").run(opts, split_cmd_of(opts.smods), opts.smods.split ~= "" or opts.smods.vertical)
end, {
  nargs = "*",
  range = true,
  bang = true,
  desc = "straps: quote the range (default: current line) with path:lines for a session, with text; ! sends",
})

command("StrapsPermission", function()
  require("straps.permission_review").review_or_notify(require("straps.ui").resolve_session(vim.api.nvim_get_current_buf()))
end, { desc = "straps: review the pending permission request (this session's, a subagent's, or the oldest)" })

command("StrapsInspect", function()
  local ok, reason = require("straps.workbench").inspect()
  if not ok then vim.notify("straps: " .. reason, vim.log.levels.INFO) end
end, { desc = "straps: inspect the pending edit from its transcript" })

command("StrapsExport", function(opts)
  local buf = resolve_session()
  if not buf then return end
  local ok, path = pcall(require("straps.transcript").export, buf, opts.args)
  if not ok then return vim.notify("straps: " .. path, vim.log.levels.ERROR) end
  vim.notify("straps: exported " .. path .. ". Check the saved transcript for secrets before sharing.")
end, { nargs = "?", complete = "file", desc = "straps: export the saved session to a ZIP" })

command("StrapsImport", function(opts)
  local ok, path = pcall(require("straps.transcript").import, opts.args)
  if not ok then return vim.notify("straps: " .. path, vim.log.levels.ERROR) end
  return require("straps.ui").resume_session(path, split_cmd_of(opts.smods), { imported = true })
end, { nargs = 1, complete = "file", desc = "straps: import a session ZIP" })

command("StrapsResume", function(opts)
  local ui = require("straps.ui")
  local arg = opts.args
  local split = split_cmd_of(opts.smods)
  if opts.bang then
    return ui.pick_session(split) -- picker over all saved sessions
  end
  if arg == "" then
    return ui.resume_session(nil, split) -- most recent
  end
  local path = saved_session(arg, "StrapsResume")
  if path then return ui.resume_session(path, split) end
end, {
  nargs = "?",
  complete = complete_session,
  bang = true,
  desc = "straps: resume a saved session (no arg = most recent; ! = pick via picker)",
})

command("StrapsRename", function(opts)
  local ui = require("straps.ui")
  local target = resolve_session()
  if not target then
    return
  end
  -- No arg: prompt (pre-filled with current title). Arg: set it directly.
  ui.rename_session(target, opts.args ~= "" and opts.args or nil)
end, { nargs = "?", desc = "straps: give this session a durable title (no arg = prompt)" })

command("StrapsRestoreTranscripts", function(opts)
  require("straps.migrations").restore_command(opts.args)
end, {
  nargs = "?",
  complete = function(lead)
    local names = vim.tbl_map(function(one) return one.name end, require("straps.migrations").backups())
    return vim.tbl_filter(function(name) return vim.startswith(name, lead) end, names)
  end,
  desc = "straps: put back the transcripts that a tool migration changed (no arg = pick a backup)",
})

command("StrapsMigrateTranscripts", function(opts)
  local migrations = require("straps.migrations")
  if opts.bang then
    if opts.args == "" then return migrations.migrate_restored_command() end
    return vim.notify("straps: :StrapsMigrateTranscripts takes a session or !, not both", vim.log.levels.WARN)
  end
  if opts.args == "" then
    local bufnr = resolve_session()
    return bufnr and migrations.migrate_command({ bufnr = bufnr })
  end
  local path = saved_session(opts.args, "StrapsMigrateTranscripts")
  if not path then return end
  if not path:find("%.straps$") then return vim.notify("straps: not a .straps file: " .. path, vim.log.levels.WARN) end
  migrations.migrate_command({ path = path })
end, {
  nargs = "?",
  bang = true,
  complete = complete_session,
  desc = "straps: give a session the new tool names of a migration, also after a restore (no arg = this session; ! = all restored)",
})

command("StrapsSearch", function(opts)
  require("straps.ui").grep_sessions(opts.args)
end, { nargs = "+", desc = "straps: full-text search across all saved session transcripts" })

command("StrapsOutline", function()
  require("straps.outline").toggle()
end, { desc = "straps: toggle the session outline reading view" })

command("StrapsAttachImage", function(opts)
  require("straps.images").attach_file(opts.args)
end, { nargs = 1, complete = function(...) return require("straps.images").complete_file(...) end,
  desc = "straps: confirm a PNG file for one request" })

local function image_command(action)
  return function(opts)
    local buf = resolve_session()
    if buf then require("straps.image_commands")[action](buf, opts.args) end
  end
end

command("StrapsAddImage", image_command("add"), {
  nargs = 1, complete = function(...) return require("straps.images").complete_file(...) end,
  desc = "straps: add a PNG, JPEG or static WebP to the draft without sending it",
})
command("StrapsImages", image_command("list"), { desc = "straps: list the session's images" })
command("StrapsRemoveImage", image_command("remove"), { nargs = 1, desc = "straps: stop sending an image by ID" })
command("StrapsClearImages", image_command("clear"), { desc = "straps: stop sending all session images" })
command("StrapsPurgeImages", image_command("purge"), { desc = "straps: delete the session's saved images after confirmation" })

command("StrapsSend", function()
  local bufnr = resolve_session()
  if not bufnr then
    return
  end
  require("straps.steering").send(bufnr)
end, { desc = "straps: send the trailing user block (or steer if a run is active)" })

command("StrapsSendNow", function()
  local bufnr = resolve_session()
  if bufnr then require("straps.steering").send(bufnr, true) end
end, { desc = "straps: stop the active run, then send the draft as a new turn" })
command("StrapsSteer", function(opts)
  local bufnr = resolve_session()
  if not bufnr then
    return
  end
  local text = opts.args
  if text == "" then return require("straps.steering").open(bufnr) end
  if not require("straps.loop").steer(bufnr, text) then
    require("straps.state").add_to_trailing_user(bufnr, text)
    vim.notify("straps: no active run; added the text to the trailing user block (send it with :StrapsSend)",
      vim.log.levels.WARN)
  end
end, { nargs = "*", desc = "straps: go to the draft or queue supplied text" })

command("StrapsJumpUnread", function()
  local bufnr = resolve_session()
  if bufnr then require("straps.since_you_left").jump(bufnr) end
end, { desc = "straps: jump to the first unread output in the transcript" })

command("StrapsContextPreview", function(opts)
  local bufnr = resolve_session()
  if bufnr then require("straps.context_ui").preview(bufnr, opts) end
end, { nargs = "?", bang = true, complete = function() return { "summary" } end,
  desc = "straps: preview configured context reduction (! permits bounded summary generation)" })

command("StrapsContextApply", function()
  local bufnr = resolve_session()
  if bufnr then require("straps.context_ui").apply(bufnr) end
end, { desc = "straps: apply the exact prepared context preview" })

command("StrapsContextPin", function(opts)
  local bufnr = resolve_session()
  if bufnr then
    if bufnr ~= vim.api.nvim_get_current_buf() then
      vim.notify("straps: select the transcript range in the session buffer", vim.log.levels.WARN)
      return
    end
    require("straps.context_ui").pin(bufnr, opts.line1, opts.line2)
  end
end, { range = true, desc = "straps: pin transcript blocks intersecting this line range" })

command("StrapsContextUnpin", function()
  local bufnr = resolve_session()
  if bufnr then require("straps.context_ui").unpin(bufnr) end
end, { desc = "straps: clear this session's context pins" })

command("StrapsStop", function()
  local bufnr = resolve_session()
  if not bufnr then
    return
  end
  require("straps.steering").cancel(bufnr)
  require("straps.loop").user_stop(bufnr)
end, { desc = "straps: cancel the active run in this session" })

command("StrapsContinue", function(opts)
  local bufnr = resolve_session()
  if not bufnr then
    return
  end
  local loop = require("straps.loop")
  if loop.running(bufnr) then
    vim.notify("straps: a run is already active — :StrapsStop it first, or :StrapsSteer it",
      vim.log.levels.WARN)
    return
  end
  if opts.args ~= "" then require("straps.provenance").append(bufnr, opts.args)
  else require("straps.state").append(bufnr, "user", nil, "[straps] Continue where you left off.") end
  loop.start(bufnr)
end, { nargs = "?", desc = "straps: continue a stopped/interrupted run (optional instruction)" })

command("StrapsCompact", function()
  local bufnr = resolve_session()
  if not bufnr then
    return
  end
  local ok, summary = pcall(require("straps.registry").call, "fn.compact", bufnr)
  if ok then
    vim.notify("straps: " .. tostring(summary), vim.log.levels.INFO)
  else
    vim.notify("straps: compact failed: " .. tostring(summary), vim.log.levels.ERROR)
  end
end, { desc = "straps: compact old tool blocks in this session" })

command("StrapsEdit", function(opts)
  require("straps.ui").open_entry(opts.args, split_cmd_of(opts.smods))
end, {
  nargs = 1,
  complete = function(arglead)
    local ok, registry = pcall(require, "straps.registry")
    if not ok then
      return {}
    end
    return vim.tbl_filter(function(name)
      return name:find(arglead, 1, true) == 1
    end, registry.names())
  end,
  desc = "straps: edit a registry entry (:w to redefine)",
})

command("StrapsPromote", function(opts)
  local bufnr = resolve_session()
  if not bufnr then
    return
  end
  local ok, msg = require("straps").promote(bufnr, opts.args, { global = opts.bang })
  vim.notify("straps: " .. msg, ok and vim.log.levels.INFO or vim.log.levels.WARN)
end, {
  nargs = 1,
  bang = true,
  complete = function(arglead)
    local bufnr = vim.api.nvim_get_current_buf()
    if not vim.b[bufnr].straps_session then
      return {}
    end
    return vim.tbl_filter(function(name)
      return name:find(arglead, 1, true) == 1
    end, require("straps").promotable(bufnr))
  end,
  desc = "straps: append a session tool or skill to .straps.lua (! = the global corpus)",
})

command("StrapsRegistry", function(opts)
  require("straps.ui").registry_list(split_cmd_of(opts.smods))
end, { desc = "straps: list registry entries" })

command("StrapsHelp", function(opts)
  local tag = opts.args ~= "" and opts.args or "straps"
  vim.cmd("help " .. vim.fn.escape(tag, "\\ |\""))
end, {
  nargs = "?",
  complete = function(arglead)
    local tags = {}
    for _, path in ipairs(vim.api.nvim_get_runtime_file("doc/tags", true)) do
      local ok, lines = pcall(vim.fn.readfile, path)
      for _, line in ipairs(ok and lines or {}) do
        local tag = line:match("^([^\t]+)\t")
        if tag and tag:match("^straps") and vim.startswith(tag, arglead) then
          tags[#tags + 1] = tag
        end
      end
    end
    table.sort(tags)
    return vim.fn.uniq(tags)
  end,
  desc = "straps: open :help straps (or a straps help tag)",
})

command("StrapsAgents", function(opts)
  require("straps.ui").open_agents(split_cmd_of(opts.smods))
end, { desc = "straps: open the agents buffer (running/loaded/saved sessions; :vertical for a vsplit)" })

vim.api.nvim_create_user_command("StrapsEgg", function(opts)
  local err = require("straps.eggs").play(opts.fargs[1])
  if err then vim.notify("straps: " .. err, vim.log.levels.WARN) end
end, {
  nargs = 1,
  complete = function(lead)
    return vim.tbl_filter(function(name) return vim.startswith(name, lead) end, require("straps.eggs").names())
  end,
  desc = "straps: play a session easter egg",
})

command("StrapsEval", function()
  require("straps.ui").eval_buffer()
end, { desc = "straps: execute the current buffer as Lua" })

command("StrapsModel", function()
  require("straps.ui").pick_model()
end, { desc = "straps: pick the provider-specific model (per session on a session buffer; else global, persisted to ~/.config/straps/model_<provider>)" })

command("StrapsEffort", function()
  require("straps.ui").pick_effort()
end, { desc = "straps: pick config.effort (extended-thinking budget) via a picker" })

command("StrapsProvider", function()
  require("straps.ui").pick_provider()
end, { desc = "straps: pick the provider (anthropic/openai/llamacpp/claudecode); persists the global choice to ~/.config/straps/provider" })

local function provider_complete(arglead)
  local out = {}
  for _, name in ipairs(require("straps.provider").key_provider_names()) do
    if vim.startswith(name, arglead) then out[#out + 1] = name end
  end
  return out
end

command("StrapsLogin", function(opts)
  require("straps.ui").login(opts.fargs)
end, { nargs = "*", bang = true, complete = function(arglead, line)
  local after = line:match("StrapsLog%a*!?%s+(.*)$") or ""
  if not after:find("%s") then return provider_complete(arglead) end
  local first = after:match("^(%S+)%s+%S*$")
  if first and vim.tbl_contains(require("straps.provider").key_provider_names(), first) then
    local forms = first == "openai" and { "codex", "key" } or { "key" }
    return vim.tbl_filter(function(f) return vim.startswith(f, arglead) end, forms)
  end
  return {}
end, desc = "straps: store a provider credential (:StrapsLogin [provider [key]]; openai signs in with ChatGPT, openai codex signs in the way the Codex CLI does; straps receives the redirect on port 1455, or :StrapsLogin openai <redirect-url> completes it; key stores an API key)" })

command("StrapsLogout", function(opts)
  require("straps.ui").logout(opts.fargs)
end, { nargs = "*", bang = true, complete = function(arglead, line)
  local after = line:match("StrapsLog%a*!?%s+(.*)$") or ""
  return after:find("%s") and {} or provider_complete(arglead)
end,
  desc = "straps: delete a provider's stored credentials (:StrapsLogout [provider])" })

command("StrapsAuto", function(opts)
  require("straps.ui").auto(opts.args)
end, { nargs = "?", complete = function(arglead)
  ensure_setup()
  local items = vim.list_extend({ "off", "all" }, require("straps.ui").grantable_categories())
  return vim.tbl_filter(function(it) return it:find(arglead, 1, true) == 1 end, items)
end, desc = "straps: grant permission categories to this session (auto mode; off, all, or a list)" })
