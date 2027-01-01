-- Full-stack integration test: real setup() (provider, tools, hooks, ui),
-- then fn.provider and hook.confirm are REDEFINED at runtime — which is
-- itself the architecture under test — and a scripted 3-turn session runs
-- the canonical self-extension scenario:
--   turn 1: agent redefines hook.after_write (auto-lint) and defines a new
--           tool ("shout") via registry_define
--   turn 2: agent calls write_file (linter hook must fire) and shout
--           (new tool must be callable one turn after its definition)
--   turn 3: agent streams final text
-- Run: busted tests/integration_spec.lua

local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

-- Runs `fn` at test time, in document order with the surrounding `it`s (the
-- old runner executed cases inline; busted collects first, then runs).
local function step(fn)
  local info = debug.getinfo(fn, "S")
  describe("step@" .. info.short_src .. ":" .. info.linedefined, function() setup(fn) end)
end


-- Hermetic: global pickers persist to $XDG_CONFIG_HOME/straps (provider and
-- model_<provider> files), so they write under a throwaway dir.
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
vim.fn.mkdir(vim.env.XDG_CONFIG_HOME, "p")
local straps = require("straps").setup({ max_turns = 8 })
-- Hermetic: durable sessions write under a throwaway dir, never the real data dir.
straps.config.session_dir = vim.fn.tempname()
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
local demo_path = tmp .. "/demo.txt"

it("setup registers provider, tools, hooks", function()
  for _, name in ipairs({
    "fn.provider", "fn.build_tools", "fn.system_prompt", "fn.anthropic_api_key", "fn.api_key_store",
    "tool.write_file", "tool.read_file", "tool.registry_define", "hook.confirm", "hook.after_write",
  }) do
    assert(registry.get(name), "missing " .. name)
  end
end)

-- Runtime redefinitions (no network, no confirm dialogs in headless).
local bufnr
local text
step(function()
  registry.define({
    name = "hook.confirm",
    kind = "hook",
    doc = "test: allow everything",
    source = [[return function() return true end]],
  })

  _G.__it = { turn = 0, tools_seen = {}, last_roles = {} }
  _G.__it_demo_path = demo_path

  registry.define({
    name = "fn.provider",
    kind = "fn",
    doc = "test: scripted 3-turn provider",
    source = [==[
-- Async like the real provider: suspend in ctx.await, emit deltas from a
-- callback context, resolve with the final response.
return function(req, ctx)
  local it = _G.__it
  it.turn = it.turn + 1
  it.tools_seen[it.turn] = vim.tbl_map(function(t) return t.name end, req.tools)
  it.last_roles[it.turn] = #req.messages > 0 and req.messages[#req.messages].role or "?"
  local function respond(resp)
    return ctx.await(function(resolve)
      vim.defer_fn(function()
        if resp.content[1] and resp.content[1].type == "text" then
          ctx.emit({ type = "text_delta", text = resp.content[1].text })
        end
        resolve(resp)
      end, 5)
    end)
  end
  if it.turn == 1 then
    return respond({
      stop_reason = "tool_use",
      content = {
        { type = "tool_use", id = "t1", name = "registry_define", input = {
            name = "hook.after_write", kind = "hook",
            doc = "auto-lint after every write",
            source = 'return function(path, ctx) return "LINT " .. path .. ": ok" end',
        } },
        { type = "tool_use", id = "t2", name = "registry_define", input = {
            name = "tool.shout", kind = "tool",
            doc = "Uppercase some text.",
            input_schema = '{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}',
            source = 'return function(input) return string.upper(input.text) end',
        } },
      },
    })
  elseif it.turn == 2 then
    return respond({
      stop_reason = "tool_use",
      content = {
        { type = "tool_use", id = "t3", name = "write_file",
          input = { path = _G.__it_demo_path, content = "hello from straps\n" } },
        { type = "tool_use", id = "t4", name = "shout", input = { text = "it works" } },
      },
    })
  end
  return respond({ stop_reason = "end_turn", content = { { type = "text", text = "done: linting is now automatic" } } })
end
]==],
  })

  bufnr = state.new_session()
  state.append(bufnr, "user", nil, "from now on, lint every file you write; then write demo.txt")

  loop.start(bufnr)
  vim.wait(10000, function()
    return not loop.running(bufnr)
  end, 10)

  text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
end)

it("run completed", function()
  assert(not loop.running(bufnr), "loop still running")
  assert(_G.__it.turn == 3, "expected 3 provider turns, got " .. _G.__it.turn)
end)

it("hook.after_write redefinition is SESSION-scoped: chain sees v2, global stays v1", function()
  -- The agent's registry_define during the run lands in the session scope.
  local g = assert(registry.get("hook.after_write"))
  assert(g.version == 1, "global entry should be untouched, version = " .. tostring(g.version))
  assert(g.scope == nil, "global entry should have no scope")
  local prev = registry.set_active_scope(bufnr)
  local ok, e = pcall(registry.get, "hook.after_write")
  registry.set_active_scope(prev)
  assert(ok and e, "session-scoped entry missing")
  assert(e.version == 2, "session-scoped version = " .. tostring(e.version))
  assert(e.doc:find("auto%-lint"), "doc not updated")
  assert(e.scope == bufnr, "entry should record its owning scope")
end)

it("new tool is in the tool list on the following turn", function()
  assert(not vim.tbl_contains(_G.__it.tools_seen[1], "shout"), "shout leaked into turn 1")
  assert(vim.tbl_contains(_G.__it.tools_seen[2], "shout"), "shout missing in turn 2")
end)

it("write_file wrote the file and the linter hook fired into its result", function()
  assert(vim.fn.filereadable(demo_path) == 1, "file not written")
  assert(table.concat(vim.fn.readfile(demo_path), "\n") == "hello from straps")
  assert(text:find("LINT " .. demo_path .. ": ok", 1, true), "linter output not in tool_result")
end)

it("agent-defined tool executed", function()
  assert(text:find("IT WORKS", 1, true), "shout result missing")
end)

it("final assistant text streamed into the buffer", function()
  assert(text:find("done: linting is now automatic", 1, true))
end)

it("transcript still parses; messages stay API-valid", function()
  local parsed = state.parse(bufnr)
  assert(parsed.system and #parsed.system > 0, "system prompt missing")
  assert(#parsed.messages >= 5, "too few messages: " .. #parsed.messages)
  for i = 2, #parsed.messages do
    assert(parsed.messages[i].role ~= parsed.messages[i - 1].role, "roles not alternating at " .. i)
  end
  for t = 2, 3 do
    assert(_G.__it.last_roles[t] == "user", "provider turn " .. t .. " did not end on a user message")
  end
  assert(state.last_user_text(bufnr) == nil or state.last_user_text(bufnr) == "",
    "trailing user prompt block should be empty")
end)

it("session buffer is buffer-state", function()
  assert(vim.b[bufnr].straps_session == true)
  assert(vim.b[bufnr].straps_status == "idle")
end)

it("config merge applied", function()
  assert(straps.config.max_turns == 8)
  assert(straps.config.model == nil, "config.model should default to nil: " .. tostring(straps.config.model))
  assert(require("straps.provider").resolve_model("anthropic", nil, straps.config) == "claude-sonnet-5",
    "the anthropic slot default should apply")
end)

-- Picker tests: stub ui.pick (the snacks/vim.ui.select seam) so these run
-- headless and deterministically, rather than exercising the real backend.
do
  local ui
  local real_pick
  step(function()
    ui = require("straps.ui")
    real_pick = ui.pick
  end)

  local function with_stub(choice, fn)
    ui.pick = function(items, opts, on_choice)
      on_choice(choice)
    end
    local ok, err = pcall(fn)
    ui.pick = real_pick
    if not ok then
      error(err, 0)
    end
  end

  -- Hermetic model discovery: stub fn.list_models so pick_model never touches
  -- the network. A nil return exercises the graceful fallback to config.models.
  local registry
  step(function()
    registry = require("straps.registry")
  end)
  local function with_list_models(source, fn)
    registry.define({ name = "fn.list_models", kind = "fn",
      doc = "test stub", source = source })
    local ok, err = pcall(fn)
    if not ok then
      error(err, 0)
    end
  end

  it("a global pick_model persists the picked entry and the anthropic model resolves to it", function()
    straps.config.provider = "anthropic"
    straps.config.model = nil
    with_list_models("return function() return nil, 'stubbed offline' end", function()
      with_stub({ id = "claude-opus-4-8", label = "Opus 4.8" }, function()
        ui.pick_model()
      end)
    end)
    local resolved = require("straps.provider").resolve_model("anthropic", nil, straps.config)
    assert(registry.call("fn.model_pref", "anthropic") == "claude-opus-4-8", "the pick was not persisted")
    assert(resolved == "claude-opus-4-8", "resolved " .. tostring(resolved))
  end)

  it("pick_model writes config.openai_model and uses only OpenAI models when OpenAI is active", function()
    straps.config.provider = "openai"
    straps.config.model = "claude-sonnet-5"
    straps.config.openai_model = "gpt-5"
    straps.config.openai_models = { { id = "gpt-5", label = "GPT-5" } }
    local seen
    with_list_models("return function(provider) _G.__last_model_provider = provider; return { { id = 'gpt-5-mini', label = 'gpt-5-mini' } } end", function()
      ui.pick = function(items, opts, on_choice)
        seen = items
        on_choice({ id = "gpt-5-mini", label = "gpt-5-mini" })
      end
      ui.pick_model()
      ui.pick = real_pick
    end)
    local asked = _G.__last_model_provider
    _G.__last_model_provider = nil
    assert(asked == "openai", "pick_model did not request the OpenAI catalog")
    assert(straps.config.openai_model == "gpt-5-mini",
      "openai_model is " .. tostring(straps.config.openai_model))
    assert(straps.config.model == "claude-sonnet-5", "OpenAI pick should not overwrite Anthropic config.model")
    for _, m in ipairs(seen or {}) do
      assert(not tostring(m.id):find("claude", 1, true), "OpenAI picker leaked Claude model: " .. vim.inspect(m))
    end
    straps.config.provider = "anthropic"
  end)

  -- Runs a test body and restores the provider and model config afterwards,
  -- even when an assertion fails, so one failure does not leak
  -- provider = "llamacpp" into the tests after it.
  local function with_restored_config(fn)
    return function()
      local keys = { "provider", "model", "llamacpp_model", "models", "llamacpp_models" }
      local saved = {}
      for _, k in ipairs(keys) do saved[k] = straps.config[k] end
      local ok, err = pcall(fn)
      for _, k in ipairs(keys) do straps.config[k] = saved[k] end
      if not ok then error(err, 0) end
    end
  end

  it("pick_model under llamacpp persists the llamacpp model globally and stores llamacpp_models", with_restored_config(function()
    straps.config.provider = "llamacpp"
    straps.config.model = "claude-sonnet-5"
    straps.config.llamacpp_model = nil
    straps.config.llamacpp_models = {}
    local seen
    with_list_models("return function(provider) _G.__last_model_provider = provider; return { { id = 'qwen-dense', label = 'qwen-dense', context = 131072 } } end", function()
      ui.pick = function(items, opts, on_choice)
        seen = items
        on_choice(items[1])
      end
      local ok, err = pcall(ui.pick_model)
      ui.pick = real_pick
      assert(ok, tostring(err))
    end)
    local asked = _G.__last_model_provider
    _G.__last_model_provider = nil
    assert(asked == "llamacpp", "pick_model did not request the llamacpp catalog")
    local resolved = require("straps.provider").resolve_model("llamacpp", nil, straps.config)
    assert(resolved == "qwen-dense", "the llamacpp model resolves to " .. tostring(resolved))
    assert(straps.config.llamacpp_model == nil, "a persisted global pick should leave config.llamacpp_model unset")
    local stored, stored_entry = registry.call("fn.model_pref", "llamacpp")
    assert(stored == "qwen-dense", "the global pick was not persisted: " .. tostring(stored))
    assert(stored_entry and stored_entry.context == 131072, "the pick's entry was not persisted: " .. vim.inspect(stored_entry))
    assert(registry.call("fn.model_pref", "anthropic") ~= "qwen-dense", "a llamacpp pick persisted as the anthropic model")
    assert(straps.config.model == "claude-sonnet-5", "llamacpp pick should not overwrite config.model")
    assert(#straps.config.llamacpp_models == 1 and straps.config.llamacpp_models[1].context == 131072,
      "llamacpp_models not stored: " .. vim.inspect(straps.config.llamacpp_models))
    for _, m in ipairs(seen or {}) do
      assert(not tostring(m.id):find("claude", 1, true), "llamacpp picker leaked Claude model: " .. vim.inspect(m))
    end
    straps.config.provider = "anthropic"
    straps.config.llamacpp_model = nil
    straps.config.llamacpp_models = {}
  end))

  it("pick_model: a live n_ctx replaces a stored llamacpp context; an Anthropic stored context is kept", with_restored_config(function()
    straps.config.provider = "llamacpp"
    local saved_models = straps.config.models
    straps.config.llamacpp_models = { { id = "qwen-dense", label = "qwen-dense", context = 8192 } }
    straps.config.models = { { id = "claude-x", label = "X", context = 1000 } }
    with_list_models("return function() return { { id = 'qwen-dense', label = 'qwen-dense', context = 32768 } } end", function()
      with_stub(nil, function()
        ui.pick_model()
      end)
    end)
    assert(straps.config.llamacpp_models[1].context == 32768,
      "stale llama context kept: " .. tostring(straps.config.llamacpp_models[1].context))
    straps.config.provider = "anthropic"
    with_list_models("return function() return { { id = 'claude-x', label = 'X', context = 5 } } end", function()
      with_stub(nil, function()
        ui.pick_model()
      end)
    end)
    assert(straps.config.models[1].context == 1000, "an Anthropic stored context should not be replaced")
    straps.config.llamacpp_models = {}
    straps.config.models = saved_models
  end))

  it("pick_model under llamacpp on a session buffer writes straps_llamacpp_model only", with_restored_config(function()
    straps.config.provider = "anthropic"
    local sess = state.new_session()
    vim.b[sess].straps_provider = "llamacpp"
    local prev = vim.api.nvim_get_current_buf()
    vim.api.nvim_set_current_buf(sess)
    with_list_models("return function() return { { id = 'gpt-oss', label = 'gpt-oss' } } end", function()
      with_stub({ id = "gpt-oss", label = "gpt-oss", thinking = "adaptive" }, function()
        ui.pick_model()
      end)
    end)
    vim.api.nvim_set_current_buf(prev)
    assert(vim.b[sess].straps_llamacpp_model == "gpt-oss", tostring(vim.b[sess].straps_llamacpp_model))
    assert(vim.b[sess].straps_model == nil, "Anthropic slot written: " .. tostring(vim.b[sess].straps_model))
    assert(straps.config.llamacpp_model == nil, "global llamacpp_model mutated on a session buffer")
    local saved_provider, saved_model, _, saved_entry = state.session_pin(vim.api.nvim_buf_get_name(sess))
    assert(saved_provider == "llamacpp" and saved_model == "gpt-oss",
      "the session pick was not saved to .meta: " .. tostring(saved_provider) .. "/" .. tostring(saved_model))
    assert(saved_entry and saved_entry.thinking == "adaptive", "the pick's entry was not saved: " .. vim.inspect(saved_entry))
    straps.config.llamacpp_models = {}
  end))

  it("merge_models: a live context replaces a built-in or discovered one and keeps one the user set", function()
    local function merged_context(static, live)
      return ui._merge_models({ static }, { live })[1]
    end
    local builtin = { id = "m", context = 1000, default_context = 1000 }
    local first = merged_context(builtin, { id = "m", context = 2000 })
    assert(first.context == 2000, "a built-in context was kept: " .. tostring(first.context))
    local second = merged_context(first, { id = "m", context = 3000 })
    assert(second.context == 3000, "a discovered context was kept: " .. tostring(second.context))
    assert(merged_context(builtin, { id = "m" }).context == 1000, "a live entry with no context erased the built-in one")
    local edited = vim.tbl_extend("force", builtin, { context = 500 })
    assert(merged_context(edited, { id = "m", context = 2000 }).context == 500, "a context changed at runtime was replaced")
    assert(merged_context({ id = "m", context = 700 }, { id = "m", context = 2000 }).context == 700,
      "a context from setup() was replaced")
    local appended = ui._merge_models({}, { { id = "new", context = 10 } })
    appended = ui._merge_models(appended, { { id = "new", context = 20 } })
    assert(appended[1].context == 20, "a live-only model kept its first context: " .. tostring(appended[1].context))
  end)

  it("merge_models: a live llamacpp entry without n_ctx keeps the stored context", function()
    local merged = ui._merge_models({ { id = "gpt-oss", label = "gpt-oss", context = 8192 } }, { { id = "gpt-oss" } }, true)
    assert(merged[1].context == 8192, "a live entry with no context erased the stored one: " .. tostring(merged[1].context))
  end)

  it("pick_model cancel (nil choice) leaves config.model untouched", function()
    straps.config.model = "claude-sonnet-5"
    with_list_models("return function() return nil, 'stubbed offline' end", function()
      with_stub(nil, function()
        ui.pick_model()
      end)
    end)
    assert(straps.config.model == "claude-sonnet-5",
      "cancel should not change config.model, got " .. tostring(straps.config.model))
  end)

  it("pick_model returns before an async fn.list_models settles, then opens the picker", function()
    straps.config.provider = "anthropic"
    with_list_models([[
return function(provider, on_done)
  _G.__pending_list_done = on_done
end
]], function()
      local seen
      ui.pick = function(items) seen = items end
      local notes, orig = {}, vim.notify
      vim.notify = function(msg) notes[#notes + 1] = msg end
      local ok, err = pcall(ui.pick_model)
      vim.notify = orig
      assert(ok, tostring(err))
      assert(seen == nil, "picker opened before the fetch settled")
      assert(type(_G.__pending_list_done) == "function", "pick_model did not pass an on_done callback")
      assert(notes[1] and notes[1]:find("fetching", 1, true), "no fetching notice: " .. vim.inspect(notes))
      _G.__pending_list_done({ { id = "claude-async-1", label = "Async 1" } })
      _G.__pending_list_done = nil
      ui.pick = real_pick
      local found
      for _, m in ipairs(seen or {}) do
        if m.id == "claude-async-1" then found = true end
      end
      assert(found, "the async catalog was not merged into the picker")
    end)
  end)

  it("pick_model merges live-discovered models into the picker list", function()
    -- A fresh discovery brings a model absent from config.models.
    with_list_models([[
return function()
  return {
    { id = "claude-sonnet-5", label = "API Sonnet 5", thinking = "adaptive" },
    { id = "claude-fable-5", label = "Claude Fable 5", thinking = "adaptive" },
  }
end
]], function()
      local seen
      local saved_pick = ui.pick
      ui.pick = function(items) seen = items end
      pcall(ui.pick_model)
      ui.pick = saved_pick
      assert(type(seen) == "table", "picker never received items")
      local has_fable, sonnet_label
      for _, m in ipairs(seen) do
        if m.id == "claude-fable-5" then has_fable = true end
        if m.id == "claude-sonnet-5" then sonnet_label = m.label end
      end
      assert(has_fable, "live-only model claude-fable-5 not merged into the picker")
      -- Curated static label must win over the API display_name.
      assert(sonnet_label == "Sonnet 5 — balanced (default)",
        "curated label lost in merge, got " .. tostring(sonnet_label))
      -- The merged list is persisted so fn.provider can read the thinking tag.
      local persisted
      for _, m in ipairs(straps.config.models) do
        if m.id == "claude-fable-5" then persisted = m end
      end
      local sonnet
      for _, m in ipairs(straps.config.models) do
        if m.id == "claude-sonnet-5" then sonnet = m end
      end
      assert(persisted and persisted.thinking == "adaptive",
        "discovered model not persisted with its thinking tag")
      assert(sonnet and sonnet.context == 1000000,
        "static context metadata was not preserved through merge")
    end)
    straps.config.models = {
      { id = "claude-opus-4-8", label = "Opus 4.8 — most capable, slowest", thinking = "adaptive", context = 1000000 },
      { id = "claude-sonnet-5", label = "Sonnet 5 — balanced (default)", thinking = "adaptive", context = 1000000 },
      { id = "claude-sonnet-4-6", label = "Sonnet 4.6", thinking = "adaptive", context = 1000000 },
      { id = "claude-haiku-4-5-20251001", label = "Haiku 4.5 — fastest, cheapest", thinking = "budget", context = 200000 },
    }
  end)

  it("pick_effort sets config.effort from a picked entry", function()
    with_stub({ name = "high", level = "high", budget_tokens = 24000 }, function()
      ui.pick_effort()
    end)
    assert(straps.config.effort == "high", "config.effort is " .. tostring(straps.config.effort))
  end)

  it("pick_model on a session buffer sets the provider-specific PER-BUFFER slot", function()
    local sess = state.new_session()
    local prev = vim.api.nvim_get_current_buf()
    vim.api.nvim_set_current_buf(sess)
    straps.config.model = "claude-sonnet-5"
    with_list_models("return function() return nil end", function()
      with_stub({ id = "claude-fable-5", label = "Fable 5" }, function()
        ui.pick_model()
      end)
    end)
    assert(vim.b[sess].straps_model == "claude-fable-5",
      "per-buffer Anthropic model not set: " .. tostring(vim.b[sess].straps_model))
    assert(straps.config.model == "claude-sonnet-5",
      "global config.model was mutated (" .. tostring(straps.config.model)
        .. ") — should stay put when picking on a session buffer")

    vim.b[sess].straps_provider = "openai"
    straps.config.openai_model = "gpt-5"
    with_list_models("return function(provider) _G.__last_session_model_provider = provider; return nil end", function()
      with_stub({ id = "gpt-5-mini", label = "gpt-5-mini" }, function()
        ui.pick_model()
      end)
    end)
    vim.api.nvim_set_current_buf(prev)
    assert(_G.__last_session_model_provider == "openai", "session OpenAI picker did not request OpenAI")
    assert(vim.b[sess].straps_openai_model == "gpt-5-mini",
      "per-buffer OpenAI model not set: " .. tostring(vim.b[sess].straps_openai_model))
    assert(vim.b[sess].straps_model == "claude-fable-5", "OpenAI pick clobbered Anthropic per-buffer model")
    assert(straps.config.openai_model == "gpt-5", "global openai_model was mutated on a session buffer")
  end)

  -- The global pick_model tests above persist their picks (fn.model_pref);
  -- remove them so the persisted models do not override config in later tests.
  step(function()
    for _, name in ipairs(require("straps.provider").provider_names()) do
      vim.fn.delete(vim.env.XDG_CONFIG_HOME .. "/straps/model_" .. name)
    end
  end)

  it("pick_effort on a session buffer sets it PER-BUFFER, not global", function()
    local sess = state.new_session()
    local prev = vim.api.nvim_get_current_buf()
    vim.api.nvim_set_current_buf(sess)
    straps.config.effort = "off"
    with_stub({ name = "high", level = "high" }, function()
      ui.pick_effort()
    end)
    vim.api.nvim_set_current_buf(prev)
    assert(vim.b[sess].straps_effort == "high",
      "per-buffer effort not set: " .. tostring(vim.b[sess].straps_effort))
    assert(straps.config.effort == "off",
      "global config.effort was mutated — should stay put on a session buffer")
  end)

  -- Provider picker: hermetic XDG so fn.provider_pref writes to a throwaway dir.
  do
    local saved_xdg
    local saved_provider
    local pdir
    step(function()
      saved_xdg = vim.env.XDG_CONFIG_HOME
      saved_provider = straps.config.provider
      pdir = vim.fn.tempname()
      vim.fn.mkdir(pdir, "p")
      vim.env.XDG_CONFIG_HOME = pdir
    end)

    it("pick_provider global persists to the file and leaves an unset config.provider unset", function()
      straps.config.provider = nil
      with_stub("openai", function()
        ui.pick_provider()
      end)
      assert(straps.config.provider == nil,
        "config.provider is " .. tostring(straps.config.provider))
      assert((require("straps.provider").resolve_provider(nil, straps.config)) == "openai",
        "the persisted pick does not resolve")
      local line = vim.trim(table.concat(vim.fn.readfile(pdir .. "/straps/provider"), "\n"))
      assert(line == "openai", "persisted file wrong: " .. line)
      -- fn.provider_pref reads it back.
      assert(registry.call("fn.provider_pref") == "openai", "provider_pref read-back wrong")
    end)

    it("pick_provider offers llamacpp and persists it", function()
      straps.config.provider = nil
      local offered
      ui.pick = function(items, opts, on_choice)
        offered = items
        on_choice("llamacpp")
      end
      local ok, err = pcall(ui.pick_provider)
      ui.pick = real_pick
      assert(ok, tostring(err))
      assert(vim.tbl_contains(offered or {}, "llamacpp"), "llamacpp not offered: " .. vim.inspect(offered))
      assert((require("straps.provider").resolve_provider(nil, straps.config)) == "llamacpp",
        "the persisted pick does not resolve")
      assert(registry.call("fn.provider_pref") == "llamacpp", "provider_pref read-back wrong")
      straps.config.provider = nil
    end)

    it("claudecode uses its configured models and resumes a session with its own pick", function()
      straps.config.provider = nil
      local offered, models
      ui.pick = function(items, _, choose)
        if not offered then
          offered = items
          choose("claudecode")
        else
          models = items
          choose(items[2])
        end
      end
      local ok, err = pcall(function()
        with_list_models("return function() _G.__cli_listed = true; return {} end", function()
          ui.pick_provider()
          ui.pick_model()
        end)
      end)
      ui.pick = real_pick
      if not ok then error(err) end
      local listed = _G.__cli_listed
      _G.__cli_listed = nil
      assert(offered[4] == "claudecode")
      assert(not listed)
      assert(models[1].id == "claude-sonnet-4-6")
      assert(registry.call("fn.provider_pref") == "claudecode")
      local providers = require("straps.provider")
      for _, model in ipairs(models) do
        local applies = providers.effort_applies("claudecode", model, "high", straps.config.efforts)
        assert(applies == (model.id ~= "claude-haiku-4-5-20251001"), model.id)
      end
      assert(providers.resolve_model("claudecode", nil, straps.config) == models[2].id)
      local sess = state.new_session()
      local path = vim.api.nvim_buf_get_name(sess)
      vim.api.nvim_buf_call(sess, function()
        with_stub(models[1], ui.pick_model)
      end)
      vim.api.nvim_buf_delete(sess, { force = true })
      straps.config.provider = "anthropic"
      local resumed = state.open_session_file(path)
      local info = ui.session_info(resumed)
      assert(info.provider == "claudecode")
      assert(info.model == models[1].id)
      assert(vim.b[resumed].straps_claudecode_model == models[1].id)
      vim.fn.delete(pdir .. "/straps/model_claudecode")
      vim.fn.delete(pdir .. "/straps/provider")
      straps.config.provider = nil
    end)

    it("pick_model refuses an unknown provider instead of listing anthropic models", function()
      straps.config.provider = "llama.cpp"
      local picked = false
      ui.pick = function() picked = true end
      local ok, err = pcall(function()
        with_list_models("return function() _G.__unknown_listed = true; return {} end", function()
          ui.pick_model()
        end)
      end)
      ui.pick = real_pick
      local listed = _G.__unknown_listed == true
      _G.__unknown_listed = nil
      straps.config.provider = nil
      assert(ok, tostring(err))
      assert(not listed, "pick_model queried a catalog for an unknown provider")
      assert(not picked, "pick_model opened a picker for an unknown provider")
    end)

    it("pick_model refuses an unknown provider read from the pref file", function()
      straps.config.provider = nil
      vim.fn.writefile({ "llama.cpp" }, pdir .. "/straps/provider")
      local picked = false
      ui.pick = function() picked = true end
      local ok, err = pcall(function()
        with_list_models("return function() _G.__unknown_listed = true; return {} end", function()
          ui.pick_model()
        end)
      end)
      ui.pick = real_pick
      vim.fn.delete(pdir .. "/straps/provider")
      local listed = _G.__unknown_listed == true
      _G.__unknown_listed = nil
      assert(ok, tostring(err))
      assert(not listed, "pick_model queried a catalog for an unknown pref-file provider")
      assert(not picked, "pick_model opened a picker for an unknown pref-file provider")
    end)

    it("a persisted llamacpp preference drives session_info when config.provider is nil", function()
      straps.config.provider = nil
      registry.call("fn.provider_pref", "llamacpp")
      local sess = state.new_session()
      vim.b[sess].straps_llamacpp_model = "pref-model"
      local i = ui.session_info(sess)
      vim.fn.delete(pdir .. "/straps/provider")
      assert(i.provider == "llamacpp", "provider: " .. tostring(i.provider))
      assert(i.model == "pref-model", "model: " .. tostring(i.model))
    end)

    it("pick_provider cancel (nil) leaves config.provider untouched", function()
      straps.config.provider = "anthropic"
      with_stub(nil, function()
        ui.pick_provider()
      end)
      assert(straps.config.provider == "anthropic",
        "cancel should not change config.provider, got " .. tostring(straps.config.provider))
    end)

    it("pick_provider on a pinned session buffer switches it PER-BUFFER and saves it to .meta, not the global file", function()
      local sess = state.new_session()
      state.set_session_pin(sess, "llamacpp")
      local prev = vim.api.nvim_get_current_buf()
      vim.api.nvim_set_current_buf(sess)
      straps.config.provider = nil
      vim.fn.delete(pdir .. "/straps/provider")
      with_stub("openai", function()
        ui.pick_provider()
      end)
      vim.api.nvim_set_current_buf(prev)
      assert(vim.b[sess].straps_provider == "openai",
        "per-buffer provider not set: " .. tostring(vim.b[sess].straps_provider))
      local saved, saved_model = state.session_pin(vim.api.nvim_buf_get_name(sess))
      local expected_model = require("straps.provider").resolve_model("openai", nil, straps.config)
      assert(saved == "openai", ".meta holds " .. tostring(saved))
      assert(saved_model == expected_model and vim.b[sess].straps_openai_model == expected_model,
        "the switch did not pin the openai model: " .. tostring(saved_model) .. "/" .. tostring(vim.b[sess].straps_openai_model))
      assert(straps.config.provider == nil,
        "global config.provider was mutated on a session buffer")
      assert(vim.fn.filereadable(pdir .. "/straps/provider") == 0,
        "session pick should not persist to the global file")
    end)

    step(function()
      vim.env.XDG_CONFIG_HOME = saved_xdg
      straps.config.provider = saved_provider
    end)
  end

  step(function()
    straps.config.model = "claude-sonnet-5"
    straps.config.effort = "off"
  end)
end

it("session_status reflects per-buffer override with a divergence marker", function()
  local ui = require("straps.ui")
  local sess = state.new_session()
  local prev = vim.api.nvim_get_current_buf()
  vim.api.nvim_set_current_buf(sess)
  straps.config.model = "claude-sonnet-5"
  straps.config.effort = "off"
  -- No override: shows the global default, no marker.
  local base = ui.session_status()
  assert(base:find("claude-sonnet-5", 1, true) or base:find("Sonnet 5", 1, true),
    "status should show the global model when no override: " .. base)
  assert(not base:find("*", 1, true), "no override should have no divergence marker: " .. base)
  -- With override: shows it, with a trailing marker.
  vim.b[sess].straps_model = "claude-fable-5"
  vim.b[sess].straps_effort = "high"
  local over = ui.session_status()
  vim.api.nvim_set_current_buf(prev)
  assert(over:find("high", 1, true), "effort missing from status: " .. over)
  assert(over:sub(-1) == "*", "override should end with the divergence marker: " .. over)
end)

it("session_status and session_winbar are empty on non-session buffers", function()
  local ui = require("straps.ui")
  local scratch = vim.api.nvim_create_buf(false, true)
  local prev = vim.api.nvim_get_current_buf()
  vim.api.nvim_set_current_buf(scratch)
  local s, w = ui.session_status(), ui.session_winbar()
  vim.api.nvim_set_current_buf(prev)
  assert(s == "", "session_status should be empty off a session buffer: [" .. s .. "]")
  assert(w == "", "session_winbar should be empty off a session buffer: [" .. w .. "]")
end)

it("usage_status: empty with no usage, and off a session buffer", function()
  local ui = require("straps.ui")
  local sess = state.new_session()
  local prev = vim.api.nvim_get_current_buf()
  vim.api.nvim_set_current_buf(sess)
  assert(ui.usage_status() == "", "no usage yet should be empty")
  vim.api.nvim_set_current_buf(prev)
  local scratch = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(scratch)
  assert(ui.usage_status() == "", "usage_status should be empty off a session buffer")
  vim.api.nvim_set_current_buf(prev)
end)

it("usage_status: context fill percent and cache rate from vim.b.straps_usage", function()
  local ui = require("straps.ui")
  local sess = state.new_session()
  local prev = vim.api.nvim_get_current_buf()
  vim.api.nvim_set_current_buf(sess)
  straps.config.model = "claude-sonnet-5"     -- context = 1000000
  -- 50000 input of which 40000 was a cache read.
  vim.b[sess].straps_usage = {
    input = 10000, cache_read = 40000, cache_creation = 0,
    input_billed = 50000, output = 200,
  }
  local out = ui.usage_status()
  vim.api.nvim_set_current_buf(prev)
  assert(out:find("50.0k/1000k", 1, true) or out:find("50k/1000k", 1, true),
    "context fill missing: " .. out)
  assert(out:find("(5%)", 1, true), "context percent wrong (want 5%%): " .. out)
  assert(out:find("cache 80%", 1, true), "cache rate wrong (want 80%%): " .. out)
end)

it("usage_status: unknown model with no context_window shows raw count", function()
  local ui = require("straps.ui")
  local sess = state.new_session()
  local prev = vim.api.nvim_get_current_buf()
  vim.api.nvim_set_current_buf(sess)
  vim.b[sess].straps_model = "some-unlisted-model"
  local saved = straps.config.context_window
  straps.config.context_window = nil
  vim.b[sess].straps_usage = { input_billed = 1234, cache_read = 0 }
  local out = ui.usage_status()
  straps.config.context_window = saved
  vim.api.nvim_set_current_buf(prev)
  assert(out:find("ctx", 1, true), "expected a raw ctx count: " .. out)
end)

it("session_winbar includes the usage segment when usage is present", function()
  local ui = require("straps.ui")
  local sess = state.new_session()
  local prev = vim.api.nvim_get_current_buf()
  vim.api.nvim_set_current_buf(sess)
  straps.config.model = "claude-sonnet-5"
  vim.b[sess].straps_usage = { input_billed = 20000, cache_read = 0 }
  local w = ui.session_winbar()
  vim.api.nvim_set_current_buf(prev)
  assert(w:find("20k/1000k", 1, true) or w:find("20.0k/1000k", 1, true),
    "winbar should embed the usage segment: " .. w)
  assert(w:find("idle", 1, true), "winbar should still show run status: " .. w)
end)

it("grep_sessions reports a transcript deleted during the search and keeps the other hits", function()
  local ui = require("straps.ui")
  local dir = assert(vim.uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h"))) .. "/deleted_during_search"
  vim.fn.mkdir(dir, "p")
  local gone, kept = dir .. "/a.straps", dir .. "/b.straps"
  vim.fn.writefile({ "%%[straps:user]%%", "needle one" }, gone)
  vim.fn.writefile({ "%%[straps:user]%%", "needle two" }, kept)
  local saved_dir, system, exepath, notify = straps.config.session_dir, vim.system, vim.fn.exepath, vim.notify
  local notes, count = {}, nil
  straps.config.session_dir = dir
  vim.fn.exepath = function(name) return name == "rg" and "/bin/rg" or exepath(name) end
  vim.system = function(_, _, on_exit)
    vim.fn.delete(gone)
    on_exit({ code = 0, stderr = "", stdout = gone .. ":2:1:needle one\n" .. gone .. ":2:4:needle one\n" .. kept .. ":2:1:needle two\n" })
  end
  vim.notify = function(message, level) notes[#notes + 1] = { message, level } end
  ui.grep_sessions("needle", function(n) count = n end)
  vim.wait(1000, function() return count ~= nil end, 5)
  straps.config.session_dir, vim.system, vim.fn.exepath, vim.notify = saved_dir, system, exepath, notify
  assert(count == 1, "matches: " .. tostring(count))
  local items = vim.fn.getqflist()
  assert(#items == 1 and vim.api.nvim_buf_get_name(items[1].bufnr) == kept, vim.inspect(items))
  assert(#notes == 1 and notes[1][2] == vim.log.levels.ERROR and notes[1][1]:find(gone, 1, true), vim.inspect(notes))
  vim.cmd("cclose")
end)

it("session_winbar shows `not saved` while b:straps_save_error is set", function()
  local ui = require("straps.ui")
  local sess = state.new_session()
  assert(not ui.session_winbar(sess):find("not saved", 1, true), "shown without a save error")
  vim.b[sess].straps_save_error = "E212: Can't open file for writing"
  assert(ui.session_winbar(sess):find("not saved", 1, true), "missing: " .. ui.session_winbar(sess))
  assert(ui.session_info(sess).save_error == "E212: Can't open file for writing", "session_info lacks the error")
  vim.b[sess].straps_save_error = nil
  assert(not ui.session_winbar(sess):find("not saved", 1, true), "still shown after the error cleared")
end)

it("the built-in Anthropic list has a one-million-token window except for Haiku", function()
  local child = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "--cmd", "set rtp^=" .. root,
    "-c", "lua local out = {} for _, m in ipairs(require('straps').config.models) do out[m.id] = { m.context, m.default_context } end io.write(vim.json.encode(out))",
    "-c", "qa!" }, { text = true }):wait(20000)
  local sizes = vim.json.decode(child.stdout)
  for id, context in pairs({ ["claude-opus-4-8"] = 1000000, ["claude-sonnet-5"] = 1000000, ["claude-sonnet-4-6"] = 1000000,
    ["claude-haiku-4-5-20251001"] = 200000 }) do
    assert(vim.deep_equal(sizes[id], { context, context }), id .. ": " .. vim.inspect(sizes[id]))
  end
end)

-- session_info: the resolved-state accessor the three components are built on.
-- These deliberately do NOT switch the current buffer — passing bufnr
-- explicitly from a foreign buffer is the whole point of the argument.
it("session_info returns nil off a session buffer and for an invalid bufnr", function()
  local ui = require("straps.ui")
  local scratch = vim.api.nvim_create_buf(false, true)
  assert(ui.session_info(scratch) == nil, "scratch buffer should have no session info")
  local dead = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_delete(dead, { force = true })
  -- vim.b on a deleted buffer throws; session_info must guard, not propagate.
  local ok, res = pcall(ui.session_info, dead)
  assert(ok, "session_info threw on an invalid bufnr: " .. tostring(res))
  assert(res == nil, "invalid bufnr should resolve to nil")
end)

it("session_info resolves model/effort/status for a NON-current buffer", function()
  local ui = require("straps.ui")
  local sess = state.new_session()
  straps.config.model = "claude-sonnet-5"
  straps.config.effort = "off"
  straps.config.provider = "anthropic"
  -- Current buffer stays whatever it is; everything comes from the bufnr arg.
  local scratch = vim.api.nvim_create_buf(false, true)
  local prev = vim.api.nvim_get_current_buf()
  vim.api.nvim_set_current_buf(scratch)

  local i = ui.session_info(sess)
  assert(i, "expected session info for a session buffer")
  assert(i.bufnr == sess, "bufnr should echo the argument")
  assert(i.provider == "anthropic", "provider: " .. tostring(i.provider))
  assert(i.model == "claude-sonnet-5", "model: " .. tostring(i.model))
  assert(i.model_label == "Sonnet 5 — balanced (default)",
    "model_label should come from config.models: " .. tostring(i.model_label))
  assert(i.effort == "off", "effort: " .. tostring(i.effort))
  assert(i.overridden == false, "no override should not be flagged as divergent")
  assert(i.status == "idle", "status: " .. tostring(i.status))
  assert(i.usage == nil, "no usage yet")
  assert(i.context == 1000000, "context: " .. tostring(i.context))
  assert(i.context_pct == nil, "no usage means no context percent")

  -- The components must render that same foreign buffer, not the current one.
  local s = ui.session_status(sess)
  assert(s:find("Sonnet 5", 1, true), "session_status(bufnr) should render it: " .. s)
  assert(ui.session_status() == "", "zero-arg on a scratch buffer must stay empty")
  assert(ui.session_winbar(sess):find("Sonnet 5", 1, true),
    "session_winbar(bufnr) should render the foreign buffer")
  assert(ui.session_winbar() == "", "zero-arg winbar on a scratch buffer must stay empty")

  vim.api.nvim_set_current_buf(prev)
end)

it("session_info resolves a llamacpp session's model, label and context", function()
  local ui = require("straps.ui")
  straps.config.provider = "anthropic"
  straps.config.llamacpp_models = { { id = "qwen-dense", label = "Qwen dense", context = 131072 } }
  local sess = state.new_session()
  vim.b[sess].straps_provider = "llamacpp"
  vim.b[sess].straps_llamacpp_model = "qwen-dense"
  vim.b[sess].straps_usage = { input_billed = 13107 }
  local i = ui.session_info(sess)
  straps.config.llamacpp_models = {}
  assert(i.provider == "llamacpp", "provider: " .. tostring(i.provider))
  assert(i.model == "qwen-dense", "model: " .. tostring(i.model))
  assert(i.model_label == "Qwen dense", "label: " .. tostring(i.model_label))
  assert(i.context == 131072, "context: " .. tostring(i.context))
  assert(i.context_pct == 10, "context_pct: " .. tostring(i.context_pct))
end)

it("session_info falls back to gpt-5 for openai with no openai_model set", function()
  local ui = require("straps.ui")
  local saved_provider, saved_model = straps.config.provider, straps.config.openai_model
  straps.config.provider = "openai"
  straps.config.openai_model = nil
  local sess = state.new_session()
  local ok, i = pcall(ui.session_info, sess)
  straps.config.provider, straps.config.openai_model = saved_provider, saved_model
  assert(ok, tostring(i))
  assert(i.model == "gpt-5", "model: " .. tostring(i.model))
end)

it("session_info hides the context fill for a llamacpp model with no known n_ctx", function()
  local ui = require("straps.ui")
  straps.config.llamacpp_models = {}
  local sess = state.new_session()
  vim.b[sess].straps_provider = "llamacpp"
  vim.b[sess].straps_llamacpp_model = "gpt-oss"
  vim.b[sess].straps_usage = { input_billed = 1000 }
  local i = ui.session_info(sess)
  assert(i.context == nil, "config.context_window leaked into a llamacpp session: " .. tostring(i.context))
  assert(i.context_pct == nil, "context_pct: " .. tostring(i.context_pct))
end)

it("session_info does not raise for an unknown provider and labels it instead of showing an anthropic model", function()
  local ui = require("straps.ui")
  straps.config.model = "claude-sonnet-5"
  local sess = state.new_session()
  vim.b[sess].straps_provider = "bogus"
  local ok, i = pcall(ui.session_info, sess)
  assert(ok, "session_info raised: " .. tostring(i))
  assert(i.model == "?", "model: " .. tostring(i.model))
  assert(i.model_label == "unknown provider bogus", "model_label: " .. tostring(i.model_label))
  assert(i.context == nil, "an unknown provider got a context window: " .. tostring(i.context))
  local ok_s, s = pcall(ui.session_status, sess)
  assert(ok_s and type(s) == "string", "session_status raised: " .. tostring(s))
end)

it("session_info shows an unreadable provider pref as the label and as `error`", function()
  local ui = require("straps.ui")
  local saved_provider = straps.config.provider
  straps.config.provider = nil
  local pref = vim.env.XDG_CONFIG_HOME .. "/straps/provider"
  vim.fn.mkdir(vim.env.XDG_CONFIG_HOME .. "/straps", "p")
  vim.fn.writefile({ "llamacpp" }, pref)
  vim.uv.fs_chmod(pref, 0)
  local sess = state.new_session()
  local ok, i = pcall(ui.session_info, sess)
  vim.uv.fs_chmod(pref, 420)
  vim.fn.delete(pref)
  straps.config.provider = saved_provider
  assert(ok, "session_info raised: " .. tostring(i))
  assert(i.error and i.error:find("exists but could not be read", 1, true), "error: " .. tostring(i.error))
  assert(i.model_label == i.error, "label: " .. tostring(i.model_label))
  assert(i.provider == "?", "provider: " .. tostring(i.provider))
end)

it("rename_session names the error when the title cannot be written", function()
  local ui = require("straps.ui")
  local sess = state.new_session()
  local path = vim.api.nvim_buf_get_name(sess)
  state.append(sess, "user", nil, "hello")
  vim.api.nvim_buf_call(sess, function() vim.cmd("silent write") end)
  vim.fn.mkdir(path .. ".meta", "p")
  vim.fn.writefile({ "x" }, path .. ".meta/occupied")
  local said
  local real_notify = vim.notify
  vim.notify = function(msg, level) if level == vim.log.levels.WARN then said = msg end end
  ui.rename_session(sess, "new title")
  vim.notify = real_notify
  vim.fn.delete(path .. ".meta", "rf")
  assert(said and said:find("could not write session title: ", 1, true) and #said > #"straps: could not write session title: ",
    "the notice does not name the error: " .. tostring(said))
end)

it("session_winbar escapes the % in the usage segment, so the bar evaluates and shows the percentage", function()
  local ui = require("straps.ui")
  local saved = straps.config.context_window
  straps.config.context_window = 1000
  local sess = state.new_session()
  vim.b[sess].straps_provider = "anthropic"
  vim.b[sess].straps_model = "claude-unlisted"
  vim.b[sess].straps_usage = { input_billed = 100, cache_read = 50 }
  local ok, res = pcall(vim.api.nvim_eval_statusline, ui.session_winbar(sess), {})
  straps.config.context_window = saved
  assert(ok, "the winbar did not evaluate: " .. tostring(res))
  assert(res.str:find("(10%)", 1, true) and res.str:find("50%", 1, true), "usage percentages missing: " .. res.str)
end)

it("session_winbar escapes % so a model id cannot run a statusline expression", function()
  local ui = require("straps.ui")
  local sess = state.new_session()
  vim.b[sess].straps_provider = "anthropic"
  vim.b[sess].straps_model = [[%{execute('let g:straps_winbar_ran = 1')}]]
  vim.g.straps_winbar_ran = nil
  local out = vim.api.nvim_eval_statusline(ui.session_winbar(sess), {}).str
  local ran = vim.g.straps_winbar_ran
  vim.g.straps_winbar_ran = nil
  assert(ran == nil, "the model id ran as a statusline expression")
  assert(out:find("%{execute(", 1, true), "the model id is not shown literally: " .. out)
end)

it("session_info.overridden means DIVERGENCE, not merely a var being set", function()
  local ui = require("straps.ui")
  local sess = state.new_session()
  straps.config.model = "claude-sonnet-5"
  straps.config.effort = "off"
  -- An override set to exactly the global default is NOT a divergence.
  vim.b[sess].straps_model = "claude-sonnet-5"
  local same = ui.session_info(sess)
  assert(same.overridden == false,
    "an override equal to the global default should not be flagged")
  assert(not ui.session_status(sess):find("*", 1, true),
    "no marker when the override matches the default: " .. ui.session_status(sess))
  -- A different value is.
  vim.b[sess].straps_model = "claude-fable-5"
  local diff = ui.session_info(sess)
  assert(diff.overridden == true, "a differing override should be flagged")
  assert(ui.session_status(sess):sub(-1) == "*", "expected the divergence marker")
  -- Effort alone diverging is enough.
  vim.b[sess].straps_model = "claude-sonnet-5"
  vim.b[sess].straps_effort = "high"
  assert(ui.session_info(sess).overridden == true, "diverging effort should be flagged")
end)

it("session_info percentages are pre-rounded integers", function()
  local ui = require("straps.ui")
  local sess = state.new_session()
  straps.config.model = "claude-sonnet-5"      -- context = 1000000
  -- 245000/1000000 = 24.5% -> must round to 25, not truncate to 24.
  vim.b[sess].straps_usage = {
    input = 45000, cache_read = 195000, cache_creation = 0,
    input_billed = 245000, output = 100,
  }
  local i = ui.session_info(sess)
  assert(i.context_used == 245000, "context_used should be input_billed: " .. tostring(i.context_used))
  assert(i.context_pct == 25, "24.5% must round to 25, got " .. tostring(i.context_pct))
  assert(i.cache_pct == 80, "cache pct should be 80, got " .. tostring(i.cache_pct))
  assert(math.floor(i.context_pct) == i.context_pct, "context_pct must be an integer")
  assert(ui.usage_status(sess):find("(25%)", 1, true),
    "formatter should print the rounded percent: " .. ui.usage_status(sess))
end)

it("usage_status gates on the session buffer, not merely on straps_usage", function()
  local ui = require("straps.ui")
  -- A plain scratch buffer carrying a usage table must still render nothing:
  -- the gate is straps_session, which this buffer lacks.
  local scratch = vim.api.nvim_create_buf(false, true)
  vim.b[scratch].straps_usage = { input_billed = 50000, cache_read = 0 }
  assert(ui.usage_status(scratch) == "",
    "usage on a non-session buffer must not render: " .. ui.usage_status(scratch))
  assert(ui.session_info(scratch) == nil, "non-session buffer has no info")
end)

it("human_tokens formats the counts components share", function()
  local ui = require("straps.ui")
  assert(ui.human_tokens(950) == "950", "sub-1k should be raw: " .. ui.human_tokens(950))
  assert(ui.human_tokens(200000) == "200k", "trailing .0 should collapse: " .. ui.human_tokens(200000))
  assert(ui.human_tokens(138879) == "138.9k", "expected one decimal: " .. ui.human_tokens(138879))
end)

it("default progress hook cleaned up its extmarks", function()
  -- setup() registered the real hook.on_progress default, so the run above
  -- exercised the ui mechanism; done must have torn the indicator down.
  local ns = vim.api.nvim_create_namespace("straps_progress")
  local marks = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {})
  assert(#marks == 0, "leftover progress extmarks: " .. #marks)
end)

local ui
step(function()
  ui = require("straps.ui")
end)

local function press_enter(bufnr)
  local win = assert(vim.fn.win_findbuf(bufnr)[1], "session buffer has no window")
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(bufnr), 0 })
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
end

it("submits the composer and starts a run with <CR>", function()
  local session = ui.open_session()
  assert(vim.b[session].straps_session, "opened buffer isn't a session")

  _G.__it.turn = 0 -- replay the scripted 3-turn provider
  vim.api.nvim_buf_set_lines(session, -2, -1, false, { "line one of the ask", "line two of the ask" })
  press_enter(session)

  assert.are.equal("line one of the ask\nline two of the ask", require("straps.provenance").get(session).original)

  assert(vim.wait(10000, function() return not loop.running(session) end, 10),
    "run did not finish")
  assert(_G.__it.turn == 3, "expected 3 provider turns, got " .. _G.__it.turn)
end)

it("queues the composer into the active run with <CR>", function()
  _G.__steer = { calls = 0, mid_turn = false }
  registry.define({
    name = "fn.provider",
    kind = "fn",
    doc = "test: slow first turn so a mid-run <CR> lands as steering",
    source = [==[
return function(req, ctx)
  local st = _G.__steer
  st.calls = st.calls + 1
  local n = st.calls
  return ctx.await(function(resolve)
    local function reply(text)
      ctx.emit({ type = "text_delta", text = text })
      resolve({ stop_reason = "end_turn", content = { { type = "text", text = text } } })
    end
    if n == 1 then
      st.mid_turn = true
      st.finish_first = function() reply("slow first reply") end
    else
      vim.schedule(function() reply("steered second reply") end)
    end
  end)
end
]==],
  })

  local session = ui.open_session()
  vim.api.nvim_buf_set_lines(session, -2, -1, false, { "first message" })
  press_enter(session)
  assert(loop.running(session), "run did not start from <CR>")

  assert(vim.wait(2000, function() return _G.__steer.mid_turn end, 5),
    "provider never reached mid-turn")
  assert(loop.running(session), "run finished before the steering <CR>")

  local origin = vim.api.nvim_get_current_win()
  vim.api.nvim_set_current_line("second message")
  press_enter(session)
  assert(vim.api.nvim_get_current_win() == origin)
  assert(require("straps.state").draft_text(session) == "", "queued draft was not cleared")
  _G.__steer.finish_first()

  assert(vim.wait(10000, function() return not loop.running(session) end, 10),
    "run did not finish")
  assert(_G.__steer.calls == 2,
    "provider called " .. _G.__steer.calls .. " times, want 2 (steer at end_turn continues)")
  local t = table.concat(vim.api.nvim_buf_get_lines(session, 0, -1, false), "\n")
  assert.are.same({ original = "first message", latest = "second message", distinct = true }, require("straps.provenance").get(session))
  assert(t:find("steered second reply", 1, true), "turn-2 output missing")
end)
