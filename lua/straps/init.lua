-- straps/init.lua — setup(), merged config, wiring.
-- Owns the plugin config table and the setup() entry point that registers
-- the default provider, tools, hooks and UI. Idempotent: registration uses
-- registry.define_default, so re-running setup never clobbers redefinitions.

local M = {}

M.config = {
  -- Which backend fn.provider dispatches to: "anthropic" (the Anthropic
  -- Messages API via fn.provider_anthropic), "openai" (the OpenAI
  -- Responses API via fn.provider_openai) or "llamacpp" (a llama.cpp
  -- llama-server via fn.provider_llamacpp). nil (the default) means "not set
  -- here" — fn.provider then reads the persisted choice written by
  -- :StrapsProvider ($XDG_CONFIG_HOME/straps/provider), falling back to
  -- "anthropic". Setting it here wins over that file.
  -- Overridable per session buffer with vim.b[bufnr].straps_provider, so two
  -- sessions can talk to different backends. Every provider reads the key
  -- stored by :StrapsLogin <provider> key ($XDG_CONFIG_HOME/straps/<provider>_api_key),
  -- else its environment variables ($ANTHROPIC_API_KEY, $OPENAI_API_KEY,
  -- $LLAMACPP_API_KEY then $LLAMA_API_KEY). openai tries a ChatGPT login, then
  -- a Codex login (:StrapsLogin openai codex), first
  -- and stores a key with :StrapsLogin openai key. The llamacpp key is
  -- optional.
  provider = nil,
  -- Base URLs: base_url (Anthropic), openai_base_url and llamacpp_base_url.
  -- nil (the default) means https://api.anthropic.com, https://api.openai.com
  -- and http://127.0.0.1:8080. A value must start with http:// or https://
  -- and have no query or fragment. A trailing "/" or "/v1" is dropped, so
  -- "http://host:8080/v1" works.
  base_url = nil,
  openai_base_url = nil,
  llamacpp_base_url = nil,
  -- Model id sent when provider == "openai". Keep this separate from the
  -- Anthropic `model` so selecting OpenAI never sends a Claude id. nil (the
  -- default) means "not set here": the model is the persisted global
  -- :StrapsModel pick (fn.model_pref), else gpt-5. A value here (or one set at
  -- runtime) wins over the persisted pick.
  openai_model = nil,
  -- Model id sent when provider == "llamacpp": a llama-server --alias or a
  -- router-mode model name. nil until set here or picked with :StrapsModel;
  -- fn.provider_llamacpp raises without one, because router mode rejects a
  -- request with no model.
  llamacpp_model = nil,
  -- Anthropic model id. nil (the default) means "not set here": the model is
  -- the persisted global :StrapsModel pick (fn.model_pref), else
  -- claude-sonnet-5. A value here (or one set at runtime) wins over the
  -- persisted pick.
  model = nil,
  -- Response token cap per provider call. nil (the default) means "not set
  -- here": fn.anthropic_messages then uses the active model's own max output,
  -- the `max_output` field of its entry in `models` or `llamacpp_models`,
  -- else default_max_tokens. :StrapsModel discovery fills `max_output` for
  -- Anthropic models; llama.cpp discovery sets none, so a llamacpp entry needs
  -- it by hand. The OpenAI backend ignores max_output. Setting a number makes
  -- it an explicit hard cap that wins over the per-model value — with one
  -- exception: a budget-thinking request whose budget_tokens meets or exceeds
  -- the cap still bumps above it, because the API rejects max_tokens <=
  -- budget_tokens.
  max_tokens = nil,
  -- Fallback response cap when config.max_tokens is nil AND the active model
  -- has no known max_output (an unlisted/custom model, or before :StrapsModel
  -- has discovered it). Also the OpenAI default (that backend has no per-model
  -- max-output discovery). 8192 was the old fixed default and is tight for
  -- adaptive thinking; output tokens bill only as generated, so a high cap
  -- costs nothing unused.
  default_max_tokens = 32000,
  max_turns = 128,
  -- Soft stop: end a run after this many CONSECUTIVE stalled turns — a turn is
  -- stalled when its every tool call errored, or it repeats a (tool,input)
  -- call already made this run. This is the real spinning-catcher; max_turns
  -- is only the hard backstop, hence generous. 0 disables the detector.
  stall_limit = 6,
  -- :StrapsStop backstop: after cancel handlers fire, a run coroutine still
  -- suspended on the SAME await this long later (a tool that never resolves —
  -- missing/ineffective cancel handler) is forcibly resumed with no values,
  -- so the awaiting tool errors and the run ends with the cancellation note.
  stop_backstop_ms = 4000,
  blank_nudge_limit = 1,
  max_tool_result_bytes = 100000,
  cache = true,
  cache_ttl = nil,
  request_timeout_ms = 300000,
  log_file = nil,
  -- gzip the Anthropic request body (Content-Encoding: gzip). The replayed
  -- transcript is the whole request and is re-uploaded every turn; gzip cuts
  -- it 3-4x. Falls back to the plain body when gzip is not on PATH. false for
  -- a proxy that rejects compressed requests. The llamacpp provider never
  -- compresses: llama-server answers a gzip body with HTTP 415.
  gzip = true,
  compact_keep_turns = 2,
  after_write_diagnostics = true,
  after_write_diagnostics_ms = 800,
  -- Default hook.on_run_end.notify_parent behaviour: when a subagent's run
  -- ends, deliver a one-line notice to its parent session (steering if the
  -- parent is running, an ordinary user block if idle — this notice never
  -- starts the parent's run; tool.watch_agent does), so a parent can spawn, keep working, and collect the answer
  -- when the notice lands instead of blocking in spawn_wait. false silences the
  -- notice; redefining hook.on_run_end.notify_parent or fn.spawn_notice
  -- reshapes it.
  spawn_notify = true,
  -- How many times a watched event (tool.watch_agent) may start an idle
  -- session's run before the user sends to that session again. Past the cap
  -- the notice is appended without starting a run.
  watch_wake_limit = 20,
  -- How deep subagents may nest. 1 (default): a top-level session spawns
  -- children, children cannot spawn. 2 lets children spawn grandchildren;
  -- each further level adds one generation. 0 hides spawn, spawn_wait and
  -- fanout everywhere.
  -- fn.spawn_depth_limit clamps the value to [0, 6] so a spawn tree always
  -- fits the registry's scope-chain walk. A gated child (readonly/allow) can
  -- only grant its own children a subset of its own grants.
  max_spawn_depth = 1,
  max_fanout = 10,
  -- How many straps-launched subprocesses (bash, run_in_terminal,
  -- run_quickfix, grep, fetch_url) may run at once across every session in this Neovim.
  -- nil means 2 * CPU count. fn.subprocess_limit reads it at every admission
  -- and halves it while the 1-minute load average exceeds 2 * CPU count; a
  -- waiter parks in ctx.await until a slot frees.
  max_subprocesses = nil,
  -- Extra instruction files for fn.system_prompt_project, included verbatim
  -- after the auto-discovered AGENTS.md/CLAUDE.md. Paths, absolute or
  -- relative to cwd; unreadable entries are skipped silently.
  instructions_files = {},
  -- SKILL.md discovery (fn.discover_skills, layers/selfext.lua). false turns it off. straps/skills in each
  -- runtimepath directory is scanned first, at the lowest precedence; :help straps-skill-files gives their order.
  -- The runtimepath scan skips stdpath("config")/straps/skills. That directory is a default user root, so a
  -- skill_roots list leaves it unscanned; skill_roots does not remove the runtimepath roots, including
  -- stdpath("config")/after/straps/skills. skill_roots = nil scans the default user roots ~/.agents/skills,
  -- ~/.claude/skills and stdpath("config")/straps/skills; a list replaces them ({} = no user roots). The cwd and
  -- its ancestors are scanned for .agents/skills and .claude/skills, excluding $HOME and above (every ancestor when
  -- the cwd is outside $HOME). skill_paths adds roots scanned last, so they win a name collision. Entries of both
  -- lists expand ~ and resolve relative to the cwd.
  skill_discovery = true,
  skill_roots = nil,
  skill_paths = {},
  -- Directory for durable, file-backed session transcripts (*.straps).
  -- session_dir = nil means the computed default:
  -- stdpath("data")/straps/sessions (created on first use). Set it to an
  -- absolute path to relocate saved sessions. A literal nil stores nothing,
  -- so state.session_dir() falls back to the default — this line documents it.
  session_dir = nil,
  context_management = { enabled = false },

  -- Transcript rendering (fn.render): a display-only layer over the raw
  -- %%[straps:KIND]%% marker buffer — conceal + extmarks + folds give each
  -- block a small categorical colored mark and collapse tool calls to a
  -- one-line summary. Buffer text, `modified`, parse and persist are never
  -- touched. render = false skips conceal and extmarks (raw markers show, folds stay;
  -- also reachable per-window with :setlocal conceallevel=0). tools_expanded =
  -- true folds tool_use/tool_result blocks OPEN by default.
  render = true,
  tools_expanded = false,
  findings_diagnostics = true,
  quiet_tool_loads = true,
  quiet_load_groups = { "nvim.editorconfig" },

  -- Session-window winbar: a window-local status line on each session window
  -- showing the active model (per-buffer override, else the provider's model
  -- key: model, openai_model or llamacpp_model), effort, and run status.
  -- false disables it (e.g. you reserve the winbar for something else); the
  -- ui.session_status() / ui.session_winbar() components stay available for a
  -- manual statusline either way.
  session_winbar = true,
  session_dock = false,
  permission_review = "deferred",
  terminal_status = true,

  -- Agents-buffer winbar (:StrapsAgents): the keymap legend in a window-local
  -- winbar, so it is visible without scrolling past the saved rows. false
  -- moves the legend to the first buffer line instead.
  agents_winbar = true,

  -- :StrapsModel picker choices. Each entry is { id, label?, thinking?,
  -- context?, max_output? }. `max_output` is the model's maximum response
  -- tokens (Anthropic's /v1/models max_tokens); fn.anthropic_messages uses it
  -- as the default max_tokens when config.max_tokens is nil. `context` is the
  -- input window for display and opt-in budgeting. `thinking` tags which extended-thinking
  -- mechanism the model speaks (inferred from Anthropic's /v1/models
  -- capabilities.thinking.types):
  --   "adaptive" — thinking={type="adaptive"} + output_config={effort=...}
  --                (newer models: sonnet-5, opus-4-6..4-8, sonnet-4-6, ...)
  --   "budget"   — thinking={type="enabled", budget_tokens=...}
  --                (older models: opus-4-5, opus-4-1, sonnet-4-5, haiku-4-5)
  -- fn.anthropic_messages reads the entry matching the active model to pick
  -- the right shape; an unlisted/custom model sends no thinking block at all
  -- (safest default — guessing wrong 400s the whole request). This is a SEED,
  -- not an exhaustive menu: :StrapsModel does live discovery (fn.list_models
  -- -> GET /v1/models) and merges the account's real catalog over this list,
  -- keeping these curated labels/tags on top.
  models = {
    { id = "claude-opus-4-8", label = "Opus 4.8 — most capable, slowest", thinking = "adaptive", context = 1000000, default_context = 1000000, max_output = 128000 },
    { id = "claude-sonnet-5-6", label = "Sonnet 5.6", thinking = "adaptive", context = 1000000, default_context = 1000000, max_output = 128000 },
    { id = "claude-sonnet-5", label = "Sonnet 5 — balanced (default)", thinking = "adaptive", context = 1000000, default_context = 1000000, max_output = 128000 },
    { id = "claude-sonnet-4-6", label = "Sonnet 4.6", thinking = "adaptive", context = 1000000, default_context = 1000000, max_output = 128000 },
    { id = "claude-haiku-4-5-20251001", label = "Haiku 4.5 — fastest, cheapest", thinking = "budget", context = 200000, default_context = 200000, max_output = 64000 },
  },
  -- OpenAI model picker seed/cache, kept separate from Anthropic `models` so
  -- switching providers never shows or reuses the other provider's stale ids.
  openai_models = {
    { id = "gpt-5", label = "GPT-5", context = 400000, default_context = 400000 },
    { id = "gpt-5-mini", label = "GPT-5 mini", context = 400000, default_context = 400000 },
  },
  -- llama.cpp model picker cache, filled by :StrapsModel from the server's
  -- /v1/models (`context` comes from a loaded model's n_ctx).
  llamacpp_models = {},
  -- Fallback context window (tokens) for a model not found in the active
  -- provider's model list with a `context` field, for the winbar percentage.
  -- nil disables the fallback.
  -- Not applied to llamacpp models, whose window depends on the server's -c.
  context_window = 200000,

  -- :StrapsEffort picker choices. For a model whose list entry is tagged
  -- `thinking` (Anthropic or llamacpp), `level` feeds output_config.effort on
  -- an "adaptive" model and `budget_tokens` feeds thinking.budget_tokens on a
  -- "budget" model; for an OpenAI model whose entry sets `reasoning`, `level`
  -- feeds reasoning.effort. provider.effort_applies states the rule.
  -- config.effort names the currently active entry (by `name`).
  effort = "off",
  efforts = {
    { name = "off" },
    { name = "low", level = "low", budget_tokens = 4000 },
    { name = "medium", level = "medium", budget_tokens = 10000 },
    { name = "high", level = "high", budget_tokens = 24000 },
  },

  -- Which default registrations setup() performs, at GROUP granularity. true
  -- (the default) registers the group; false skips registering it entirely.
  -- This is a registration gate, not a kill switch: toggling a layer off in a
  -- LATER setup() call does not remove entries a previous setup() already
  -- registered — restart Neovim to actually drop them. editor = false skips
  -- require("straps.editor").register() (the LSP/tree-sitter tool group) and
  -- the fanout tool, which works from that group's findings list;
  -- openai = false skips the OpenAI-only entries inside provider.lua's
  -- register() (fn.openai_api_key, fn.provider_openai and the
  -- fn.openai_oauth_* / fn.openai_codex_* / fn.openai_device_id login entries) —
  -- fn.provider then errors with a clear message if asked to dispatch to
  -- "openai", and fn.list_models returns (nil, err) instead of raising.
  layers = {
    editor = true,
    openai = true,
  },
}

-- (path .. "\n" .. hash) -> true for every .straps.lua content already
-- executed in this Neovim session: the same content runs at most once.
local project_loaded = {}

-- path -> true for the global corpus already executed this Neovim session,
-- so the same file runs at most once even across many opened sessions.
local global_loaded = {}

local function trusted_store_path(opts)
  return (opts and opts.store_path)
    or (vim.fn.stdpath("data") .. "/straps/trusted.json")
end

-- pcall-safe store IO: a missing or corrupt store reads as empty; a failed
-- write is silently dropped (trust just gets asked for again next time).
local function read_trust_store(path)
  local ok, store = pcall(function()
    local f = io.open(path, "r")
    if not f then
      return nil
    end
    local text = f:read("*a")
    f:close()
    return vim.json.decode(text)
  end)
  return (ok and type(store) == "table") and store or {}
end

local function write_trust_store(path, store)
  pcall(function()
    local dir = vim.fn.fnamemodify(path, ":h")
    if dir ~= "" and vim.fn.isdirectory(dir) == 0 then
      vim.fn.mkdir(dir, "p")
    end
    local f = assert(io.open(path, "w"))
    f:write(vim.json.encode(store))
    f:close()
  end)
end

--- Path of the global corpus file: a user-owned .straps.lua-style Lua file
--- (registry.define and add_category calls; registry.dump() output is valid), loaded
--- for EVERY session regardless of cwd. Lives in the user's own config dir,
--- so — like init.lua itself — it is trusted implicitly and needs no
--- hash/confirm dance. opts.path overrides it (tests).
local function global_registry_path(opts)
  return (opts and opts.path)
    or (vim.fn.stdpath("config") .. "/straps/init.lua")
end

local function load_global_registry_body(opts)
  opts = opts or {}
  local path = vim.fn.fnamemodify(global_registry_path(opts), ":p")
  if vim.fn.filereadable(path) == 0 then
    return false, "none"
  end
  if global_loaded[path] then
    return true, "already loaded: " .. path
  end

  local ok_read, content = pcall(function()
    local f = assert(io.open(path, "r"))
    local text = f:read("*a")
    f:close()
    return text
  end)
  if not ok_read or type(content) ~= "string" then
    return false, "unreadable: " .. path
  end

  local chunk, load_err = load(content, "@" .. path)
  if not chunk then
    pcall(vim.notify, "straps: " .. path .. " does not compile: "
      .. tostring(load_err), vim.log.levels.ERROR)
    return false, "load error: " .. tostring(load_err)
  end
  local ok_run, run_err = pcall(chunk)
  if not ok_run then
    pcall(vim.notify, "straps: error executing " .. path .. ": "
      .. tostring(run_err), vim.log.levels.ERROR)
    return false, "error: " .. tostring(run_err)
  end
  -- Mark loaded only after a clean run: a broken file is retried next session.
  global_loaded[path] = true
  return true, "loaded: " .. path
end

--- Load the global corpus (stdpath("config")/straps/init.lua): a personal,
--- cwd-independent library of skills, tools, hooks and fns, defined once and
--- available in every session. Distinct from the PROJECT registry
--- (.straps.lua), which ships with a checkout and so earns direnv-style
--- hash-trust; this file is yours, in your own config dir, so it is executed
--- without a trust prompt — exactly like your init.lua. Missing file: a
--- silent no-op (this is opt-in). The same path executes at most once per
--- Neovim session. Runs BEFORE the project registry, so a project .straps.lua
--- can override a global entry (later define() wins). opts.path overrides the
--- location (tests). Returns loaded(bool), info(string). Never throws.
--- Whatever the outcome, the guard chain (hook.guard.*) is frozen on return:
--- this file is the one place guards install from.
function M.load_global_registry(opts)
  local loaded, info = load_global_registry_body(opts)
  require("straps.registry").freeze_guards()
  return loaded, info
end

--- Load the nearest .straps.lua upward from cwd — the project registry:
--- plain Lua (registry.define and add_category calls; registry.dump() output
--- is valid content). direnv-style trust: content is executed only if its sha256
--- matches the trust store (stdpath("data")/straps/trusted.json), or the
--- user confirms via a prompt defaulting to No (headless: skipped), or
--- opts.trust_all is set (tests/automation). Confirming records the hash,
--- so the same content loads silently from then on; any edit re-prompts.
--- The same (path, hash) executes at most once per Neovim session.
--- opts.store_path overrides the trust store location (tests).
--- Returns loaded(bool), info(string). Never throws. A project file runs
--- against a frozen guard chain: it may not define or remove hook.guard.*.
function M.load_project_registry(opts)
  require("straps.registry").freeze_guards()
  opts = opts or {}
  local found = vim.fs.find(".straps.lua",
    { upward = true, path = vim.fn.getcwd(), type = "file" })[1]
  if not found then
    return false, "none"
  end
  local path = vim.fn.fnamemodify(found, ":p")

  local ok_read, content = pcall(function()
    local f = assert(io.open(path, "r"))
    local text = f:read("*a")
    f:close()
    return text
  end)
  if not ok_read or type(content) ~= "string" then
    return false, "unreadable: " .. path
  end

  local hash = vim.fn.sha256(content)
  local key = path .. "\n" .. hash
  if project_loaded[key] then
    return true, "already loaded: " .. path
  end

  local store_path = trusted_store_path(opts)
  local store = read_trust_store(store_path)
  if not (opts.trust_all == true or store[path] == hash) then
    local choice = 0
    pcall(function()
      choice = vim.fn.confirm(
        ("straps: found %s (not trusted or changed since last trust)."
          .. " Execute it? Review it first."):format(path),
        "&Yes\n&No", 2)
    end)
    if choice ~= 1 then
      pcall(vim.notify,
        "straps: skipped untrusted " .. path
          .. " (review it, then reopen the session and confirm to trust it)",
        vim.log.levels.WARN)
      return false, "untrusted: " .. path
    end
  end

  -- Trusted (stored hash, explicit Yes, or trust_all): execute first, then
  -- record the hash only after this exact content successfully loads.
  local chunk, load_err = load(content, "@" .. path)
  if not chunk then
    pcall(vim.notify, "straps: " .. path .. " does not compile: "
      .. tostring(load_err), vim.log.levels.ERROR)
    return false, "load error: " .. tostring(load_err)
  end
  local ok_run, run_err = pcall(chunk)
  if not ok_run then
    pcall(vim.notify, "straps: error executing " .. path .. ": "
      .. tostring(run_err), vim.log.levels.ERROR)
    return false, "error: " .. tostring(run_err)
  end
  store[path] = hash
  write_trust_store(store_path, store)
  project_loaded[key] = true
  return true, "loaded: " .. path
end

local function read_target(path)
  local st, _, code = vim.uv.fs_lstat(path)
  if not st then
    if code == "ENOENT" then return nil end
    error("cannot inspect " .. path .. ": " .. tostring(code), 0)
  end
  if st.type ~= "file" then error(path .. " is not a regular file (" .. st.type .. "); promote into its target by hand", 0) end
  local f, err = io.open(path, "r")
  if not f then error("cannot read " .. path .. ": " .. tostring(err), 0) end
  local text = f:read("*a")
  f:close()
  return text, st.mode % 512
end

local function write_text(path, text, mode)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local fd, tmp = vim.uv.fs_mkstemp(path .. ".XXXXXX")
  if not fd then error(tmp, 0) end
  local ok, err = pcall(function()
    assert(vim.uv.fs_write(fd, text, 0) == #text, "incomplete write")
    assert(vim.uv.fs_fchmod(fd, mode or 420))
    assert(vim.uv.fs_fsync(fd))
    assert(vim.uv.fs_close(fd))
    fd = nil
    assert(vim.uv.fs_rename(tmp, path))
  end)
  if fd then vim.uv.fs_close(fd) end
  if not ok then
    vim.uv.fs_unlink(tmp)
    error(err, 0)
  end
end

local function review_promotion(target, rendered, global)
  local lines = vim.split(rendered, "\n", { plain = true })
  local height = math.max(1, math.min(#lines, vim.o.lines - 8))
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].filetype = "lua"
  vim.bo[buf].modifiable = false
  local prev = vim.api.nvim_get_current_win()
  vim.cmd("botright " .. height .. "split")
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  vim.api.nvim_set_current_win(prev)
  vim.cmd("redraw")
  local choice = 0
  pcall(function()
    local msg = "straps: append this definition to " .. target .. "?"
    if #lines > height then
      local copy = vim.fn.tempname() .. ".lua"
      vim.fn.writefile(lines, copy)
      msg = msg .. string.format("\nThe split shows %d of %d lines. Answer No and read %s first.", height, #lines, copy)
    end
    if global then msg = msg .. "\nThe global corpus runs before guards freeze." end
    choice = vim.fn.confirm(msg, "&Yes\n&No", 2)
  end)
  pcall(vim.api.nvim_win_close, win, true)
  return choice == 1
end

local function defines_name(content, name)
  local escaped = name:gsub("%p", "%%%0")
  for _, q in ipairs({ '"', "'" }) do
    if content:find("%f[%w_]name%s*=%s*" .. q .. escaped .. q) then return true end
  end
  return false
end

function M.promotable(bufnr)
  local registry = require("straps.registry")
  local saved = registry.set_active_scope(bufnr)
  local out = {}
  for _, name in ipairs(registry.names()) do
    local e = registry.get(name)
    if e and e.scope == bufnr and (e.kind == "tool" or e.kind == "skill") then out[#out + 1] = name end
  end
  registry.set_active_scope(saved)
  return out
end

function M.promote(bufnr, name, opts)
  opts = opts or {}
  local registry = require("straps.registry")
  if type(name) ~= "string" or not (name:match("^tool%.[%w_%-]+$") or name:match("^skill%.[%w_][%w_%.%-]*$")) then
    return false, "give a tool.* or skill.* name defined in this session"
  end
  if require("straps.extension_policy").protected(name) then
    return false, name .. " is protected; define it in your own configuration"
  end
  local saved = registry.set_active_scope(nil)
  local global = registry.get(name)
  registry.set_active_scope(bufnr)
  local ok, entry, rendered = pcall(function()
    local e = registry.get(name)
    return e, e and e.scope == bufnr and registry.render(name) or nil
  end)
  registry.set_active_scope(saved)
  if not ok then return false, tostring(entry) end
  if not rendered then return false, name .. " is not defined in this session" end
  if global then
    return false, name .. " already has a global definition; the session copy shadows it, and promotion would replace it"
  end

  local target
  if opts.global then
    target = vim.fn.fnamemodify(global_registry_path(opts), ":p")
  else
    local found = vim.fs.find(".straps.lua", { upward = true, path = vim.fn.getcwd(), type = "file" })[1]
    local root = vim.fs.root(vim.fn.getcwd(), { ".jj", ".git" }) or vim.fn.getcwd()
    target = vim.fn.fnamemodify(found or (root .. "/.straps.lua"), ":p")
  end
  local okr, content, mode = pcall(read_target, target)
  if not okr then return false, tostring(content) end
  local store_path = trusted_store_path(opts)
  local old_hash = content and vim.fn.sha256(content)
  if not opts.global and content and read_trust_store(store_path)[target] ~= old_hash then
    return false, target .. " is not trusted in its current content; review it and trust it first"
  end
  if content and defines_name(content, name) then
    return false, target .. " already defines " .. name
  end
  if not (opts.confirm or review_promotion)(target, rendered, opts.global) then return false, "cancelled" end

  local okc, current = pcall(read_target, target)
  if not okc or current ~= content then
    return false, target .. " changed during the review; run the command again"
  end
  local prefix = ""
  if content and content ~= "" then prefix = content:sub(-1) == "\n" and content .. "\n" or content .. "\n\n" end
  local new = prefix .. rendered .. "\n"
  local compiled, cerr = load(new, "=" .. target)
  if not compiled then
    return false, target .. " would not compile with the definition appended (" .. tostring(cerr) .. "); add it by hand"
  end
  local chunk, lerr = load(rendered, "=" .. target)
  if not chunk then return false, "rendered definition does not compile: " .. tostring(lerr) end
  local outer = registry.set_active_scope(nil)
  local defined, derr = pcall(chunk)
  registry.set_active_scope(outer)
  if not defined then return false, "defining " .. name .. " failed; nothing written: " .. tostring(derr) end
  local wrote, werr = pcall(write_text, target, new, mode)
  if not wrote then
    registry.remove(name, { scope = "global" })
    return false, "could not write " .. target .. ": " .. tostring(werr)
  end
  if opts.global then
    if content == nil then global_loaded[target] = true end
  else
    local hash = vim.fn.sha256(new)
    local store = read_trust_store(store_path)
    store[target] = hash
    write_trust_store(store_path, store)
    if content == nil or project_loaded[target .. "\n" .. old_hash] then project_loaded[target .. "\n" .. hash] = true end
  end
  return true, "appended " .. name .. " to " .. target
end

require("straps.context_ui").capture()

--- Merge user opts into M.config and register all defaults.
--- Safe to call more than once: define_default skips existing entries,
--- so runtime redefinitions (yours or the agent's) survive.
function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})
  require("straps.attention").setup(M.config.terminal_status)
  require("straps.provider").register()
  require("straps.context_ui").setup()
  require("straps.tools").register()
  -- layers.editor = false skips the LSP/tree-sitter tool group and fanout,
  -- which works from the editor layer's findings list (see the config
  -- comment above); nil-safe so callers that skip setup() and call
  -- register() directly are unaffected.
  if (M.config.layers or {}).editor ~= false then
    require("straps.editor").register()
    require("straps.layers.agents").register_fanout()
  end
  require("straps.ui").setup()
  require("straps.ratchet").setup()
  require("straps.since_you_left").setup(M.config.render)
  require("straps.migrations").schedule()
  return M
end

-- Lazy accessors for user config files: require("straps").registry etc.
setmetatable(M, {
  __index = function(_, key)
    if key == "registry" then
      return require("straps.registry")
    elseif key == "state" then
      return require("straps.state")
    elseif key == "loop" then
      return require("straps.loop")
    end
  end,
})

return M
