-- straps/layers/permissions.lua — the PERMISSIONS layer: the capability
-- classifier, the read-only policy, and the default confirmation gate.
-- tools.lua registers the layer's prompt-fragment slot, fn.system_prompt_layer.permissions, which returns ''.

local M = {}

function M.register()
  local registry = require("straps.registry")
  local define = registry.define_default

  -- ------------------------------------------------------------- fn.capability

  -- Single classifier for "which permission category a tool call falls into".
  -- Both fn.readonly_policy (read == auto-allowed) and the cap: grant checks in
  -- hook.confirm and spawn's child gate consult it, so the categories cannot
  -- drift apart. Called as (name, input) -> category string, or with no args
  -- to get the list of GRANTABLE categories.
  define({
    name = "fn.capability",
    kind = "fn",
    doc = "Classify a tool call (name, input) into a permission category, the"
      .. " single source of truth every permission check consults. Categories:"
      .. " read (view/list, always auto-allowed), edit (file writes), delete"
      .. " (not undo-reversible, its own category), exec (shell), lua (eval_lua and session executable extensions),"
      .. " net (fetch_url), define (global, protected or unclassified definitions; never grantable),"
      .. " spawn (subagents, fanout, send_message, watch_agent and unwatch_agent), and agent_tool"
      .. " (transcript excision changes and global tools an agent defines). Session skills use read."
      .. " With no arguments it returns the categories spawn accepts in allow: { edit, delete, exec, lua, net, spawn }."
      .. " :Straps and :StrapsAuto add agent_tool to that list for session grants, including all."
      .. " registry.add_category(name) adds a category for tools that declare it and keeps read batches parallel."
      .. " Redefine this entry to classify calls by input, which makes them serial — e.g. classify"
      .. " bash inputs matching ^git%s into a \"vcs\" category. Trusted tools declare capability or capability_resolver.",
    source = [==[
return function(name, input)
  local policy = require("straps.extension_policy")
  if name == nil then return policy.grantable() end
  local entry = require("straps.registry").get("tool." .. tostring(name))
  if not entry then return "agent_tool" end
  if entry.scope ~= nil and policy.protected(entry.name) then return "define" end
  if entry.capability then return entry.capability end
  return policy.resolver(entry.capability_resolver)(input)
end
]==],
  })

  -- ---------------------------------------------------------- fn.starts_segment

  define({
    name = "fn.starts_segment",
    kind = "fn",
    doc = "Called as (name, input) for every block after the first of a batch's"
      .. " gate run; true makes that block start a new segment, so every block before it is gated,"
      .. " executed and appended to the transcript before this block is gated. Default: true for a"
      .. " tool entry whose segment_break field is true (settable only via registry.define, like"
      .. " capability), so a tool that copies or reads the transcript (fork) sees the real results"
      .. " of the calls before it.",
    source = [==[
return function(name)
  local e = require("straps.registry").get("tool." .. tostring(name))
  return e ~= nil and e.segment_break == true
end
]==],
  })

  -- -------------------------------------------------------- fn.readonly_policy

  define({
    name = "fn.readonly_policy",
    kind = "fn",
    doc = "Return true if the tool call (name, input) is read-only: it opens"
      .. " views, lists things, or defines a session skill, but changes no files. Classification itself"
      .. " lives in fn.capability (read-only == the \"read\" category); this is"
      .. " the boolean wrapper used by the default hook.confirm. Child gates"
      .. " also allow lifecycle watches and parent-directed messages.",
    source = [==[
return function(name, input)
  return require("straps.registry").try_call("fn.capability", name, input) == "read"
end
]==],
  })

  -- ------------------------------------------------------------- hook.confirm

  define({
    name = "hook.confirm",
    kind = "hook",
    doc = "Confirmation gate called before every tool execution as"
      .. " (name, input, ctx, call_id?) -> allowed, reason, source. source \"hook\" marks a policy veto: the"
      .. " tool result reads \"blocked by hook.confirm: <reason>\"; any other refusal reads"
      .. " \"user denied: <reason>\". Default behavior: auto-allow"
      .. " the read-only tools, i.e. every call fn.capability classifies as read (read_file, glob,"
      .. " tree, path_info, grep, registry_list, registry_get, skill, diagnostics, diagnostic_at,"
      .. " diagnostic_next, lsp_status, declaration, definition, type_definition, implementation,"
      .. " references, symbols, read_symbol, tree_sitter_status, node_at, read_node, read_findings, hover,"
      .. " workspace_symbols, context, show_user, help_search, agents, models, show_diff,"
      .. " show_buffer, show_terminal, set_findings, ask_user, handles, diff, capture, pipe, tee and peek (each of their stages is gated as"
      .. " its own call), code_action/fix_diagnostic in list mode i.e. without"
      .. " index, undo_edit in history mode, and transcript_excise in list mode"
      .. " i.e. without blocks/range); skip ordinary confirmation for stock spawn, spawn_wait,"
      .. " and send_message within their existing permission ceilings. The registry separately"
      .. " checks child provider disclosure. Stock view_image asks for image disclosure approval instead."
      .. " Stock fanout with worker=request asks for batch approval instead. Otherwise ask."
      .. " Inside a run with permission_review = \"deferred\" (the default) the request waits in"
      .. " the corner float until reviewed in the review float (gy / :StrapsPermission; Yes is y and No is n,"
      .. " a file edit adds d (directory), p (project) and a (all edits), another edit-category tool adds a (this tool)"
      .. " and l (all edits), and any other tool except deletes and definitions adds a (this tool)); outside a run, or"
      .. " with \"modal\" outside the dock and session-buffer edits, it prompts via vim.fn.confirm; with \"modal\","
      .. " a request while the dock is visible or a session-buffer edit waits for gy / :StrapsPermission, which then prompts."
      .. " For session file edits (write_file, edit_file, patch_file), the review float shows the grant lines,"
      .. " the path and the proposed unified diff above the field listing (spec.grants and spec.fields);"
      .. " :StrapsInspect or i in the review float opens the diff in a split; i closes the review"
      .. " float and leaves the request pending."
      .. " Inside a batch it uses ctx.batch_preview(path) when available."
      .. " The decision offers"
      .. " Yes / No / 'Always in <parent dir>' / 'Always in this project <root>'"
      .. " (shown only when a project root marker — .jj/.git/.straps.lua/.hg/.svn —"
      .. " is found above the file, and not identical to the parent dir) /"
      .. " 'Always all edits': the directory choice grants every future"
      .. " write_file/edit_file/patch_file whose path falls under that file's PARENT"
      .. " directory (not just that one file), the project choice grants every"
      .. " such edit anywhere under the detected project root (a path and a granted directory are compared after"
      .. " state.path_key resolves symlinks and .., through a missing directory or a dangling symlink too), and 'Always all edits'"
      .. " (key editfiles:*) grants every future call in the edit category regardless of path:"
      .. " write_file, edit_file, patch_file, bulk_replace, rename_symbol, format, move_file(s),"
      .. " undo_edit and code_action/fix_diagnostic with an index."
      .. " Other edit-category tools get Yes / No / 'Always this tool' / 'Always all edits'"
      .. " and a field-per-line preview of their input (a value over 300 bytes is cut there and shows the number of"
      .. " bytes left out; the command of bash, run_in_terminal and run_quickfix, the code of eval_lua and the source of registry_define are shown"
      .. " whole in the review float, and over 600 bytes the modal prompt shows their first and last 300 bytes and"
      .. " the number of bytes hidden between; a browser call starts with the page address, the elements that"
      .. " fn.browser_targets returns, and the action and value of each entry of the steps field (first 100) under the element its ref names, then 'fields of the call:'; bulk_replace shows its pattern,"
      .. " replacement, flags and the findings-list entry and file counts, then the text of a long pattern or replacement"
      .. " (modal: both ends over 600 bytes); short fields come before the command, code or source, and other text fields"
      .. " after it; a later line of a value is indented and a field name that the tool's schema does not declare is quoted). delete_file/delete_files"
      .. " get Yes / No only, with a warning that deletion is not undo-reversible."
      .. " registry_define and define-category calls get Yes / No and ignore tool-name grants."
      .. " Other tools get Yes / No / 'Always this tool', scoped to the tool's current definition"
      .. " (registry.tool_grant_key: <name>@v<version>[@<bufnr>], so a redefinition or session shadow prompts again). All"
      .. " grants persist in the registry's per-session grant set (registry.granted). A cap:<category> key"
      .. " in that allow-set (written by :StrapsAuto or spawn's allow arg) silently"
      .. " permits every call fn.capability puts in that category."
      .. " A protected path is the exception to every grant above. straps.protected_paths.match names a path as protected"
      .. " when, after state.path_key resolves it, or at the location of a symlink on the way (state.path_links), it is under stdpath(\"config\") (the global corpus file included), under the"
      .. " straps credential directory (oauth.config_dir()), the trust store stdpath(\"data\")/straps/trusted.json, the"
      .. " straps-org trust store stdpath(\"state\")/straps-org/trusted.json, the straps-org approval store"
      .. " stdpath(\"state\")/straps-org/approved.json, the Neovim trust store stdpath(\"state\")/trust, or under"
      .. " stdpath(\"state\")/straps-org/schedule,"
      .. " stdpath(\"state\")/straps/session-tools, or stdpath(\"data\")/site, or when the path as given or one of these places has a .git or .jj component or the"
      .. " basename .straps.lua, .nvim.lua, .nvimrc, .exrc or .envrc, and when the path cannot be resolved"
      .. " (more than 40 links, a link loop). The checked arguments are path of write_file, edit_file,"
      .. " patch_file, format, rename_symbol, undo_edit outside history mode, code_action and fix_diagnostic with an index, and"
      .. " delete_file; each entry of delete_files paths; to of move_file; and each to of move_files moves. A call that names a"
      .. " protected path ignores cap:<category>, editfiles:*, editdir: and tool-name grants, prompts every time with Yes / No"
      .. " only, records no grant, and shows 'Protected path <path>: <reason>. Grants do not cover it.' as the first preview"
      .. " line. In a gated child, registry.child_permission refuses the call. Not checked: the files bulk_replace changes, the"
      .. " other files a language server edits for rename_symbol, code_action, fix_diagnostic, move_file, move_files, delete_file and delete_files, and the"
      .. " from side of move_file and move_files. Redefine to"
      .. " change the policy.",
    source = [==[
return function(name, input, ctx, call_id)
  local registry = require("straps.registry")
  local request_batch = name == "fanout" and type(input) == "table" and input.worker == "request"
  if (request_batch or name == "view_image" or require("straps.delegation").includes(name)) and registry.is_default("tool." .. name) then
    return registry.child_permission(name, input, ctx)
  end
  -- Read-only tool calls (the allowlist plus the list-mode exceptions) are
  -- auto-allowed. The policy lives in fn.readonly_policy so this hook and
  -- spawn's readonly-child gate share one definition.
  if require("straps.registry").try_call("fn.readonly_policy", name, input) then
    return true
  end

  local path_scoped = { write_file = true, edit_file = true, patch_file = true }
  local category = require("straps.registry").try_call("fn.capability", name, input)
  local is_edit = category == "edit" and path_scoped[name] and type(input) == "table" and type(input.path) == "string"
  local is_edit_cap = category == "edit" and not is_edit
  local is_delete = category == "delete"
  local entry = registry.get("tool." .. name)
  local is_definition = name == "registry_define" or category == "define" or (entry and entry.capability_resolver == "registry_define")
  local protected_reason, protected_path = require("straps.protected_paths").match_tool_call(name, input)
  local is_protected = protected_reason ~= nil

  local function parent_dir(full)
    local p = vim.fs.dirname(full)
    return vim.uv.fs_realpath(p) or p
  end

  -- Walk up from the file's directory for a project marker so the user can
  -- authorize edits across the WHOLE repo in one grant, not one directory at
  -- a time. Returns nil when no marker is found (so the choice is hidden).
  local function project_root(full)
    local start = vim.fs.dirname(full)
    local markers = { ".jj", ".git", ".straps.lua", ".hg", ".svn" }
    local found = vim.fs.find(markers, { upward = true, path = start })[1]
    if not found then return nil end
    local root = vim.fn.fnamemodify(found, ":h")
    return vim.uv.fs_realpath(root) or root
  end

  local function under_dir(path, dir)
    local path_key = require("straps.state").path_key
    local abspath = path_key(path)
    local absdir = path_key(dir)
    if absdir:sub(-1) ~= "/" then
      absdir = absdir .. "/"
    end
    return abspath:sub(1, #absdir) == absdir
  end

  -- The per-session grant set lives in the registry (not a buffer variable,
  -- which any Lua the agent runs could write).
  local allowed = {}
  pcall(function()
    if ctx and ctx.bufnr then allowed = require("straps.registry").granted(ctx.bufnr) end
  end)
  local have_allowed = next(allowed) ~= nil and not is_protected

  -- Category grants: "cap:<category>" keys in the allow-set (written by
  -- :StrapsAuto or tool.spawn's allow arg) silently permit every call that
  -- fn.capability classifies into that category. Only grantable categories
  -- are ever written as cap: keys, so honoring any present key is safe.
  if have_allowed then
    if category and allowed["cap:" .. tostring(category)] then
      return true
    end
    if is_edit_cap and allowed["editfiles:*"] then
      return true
    end
  end

  if is_edit then
    if have_allowed then
      if allowed["editfiles:*"] then
        return true
      end
      for k, v in pairs(allowed) do
        if v and type(k) == "string" then
          local dir = k:match("^editdir:(.*)$")
          if dir and under_dir(input.path, dir) then
            return true
          end
        end
      end
    end
  else
    if not is_definition and have_allowed and allowed[require("straps.registry").tool_grant_key(name)] then
      return true
    end
  end

  local program_field = ({ bash = "command", run_in_terminal = "command", run_quickfix = "command", eval_lua = "code",
    registry_define = "source" })[name]
  local display, cut = require("straps.ui").display_text, require("straps.state").utf8_cut

  local function plain_text(value)
    return type(value) == "string" and value or vim.inspect(value, { newline = " ", indent = "" })
  end

  local function shown(value, limit, quoted)
    local text = plain_text(value)
    local head = cut(text, limit)
    local out = display(head)
    if quoted and type(value) == "string" then out = '"' .. out:gsub('["\\]', "\\%0") .. '"' end
    if #head < #text then out = out .. (" (%d more bytes)"):format(#text - #head) end
    return out
  end

  local function label(value, pattern, limit)
    return shown(value, limit, not (type(value) == "string" and value:find(pattern)))
  end

  local function indented(text)
    return (text:gsub("\n", "\n  "))
  end

  local function both_ends(text)
    if #text <= 600 then return indented(text) end
    local head = cut(text, 300)
    local first = #text - 299
    while first <= #text and vim.str_utf_start(text, first) ~= 0 do first = first + 1 end
    return ("%s\n... (%d bytes hidden) ...\n  %s"):format(indented(head), first - 1 - #head, indented(text:sub(first)))
  end

  local function field_text(value)
    local text = plain_text(value)
    if category == "browser" then text = display(text) end
    local head = cut(text, 300)
    return indented(head) .. (#head < #text and ("... (%d more bytes)"):format(#text - #head) or "")
  end

  local input_schema = entry and entry.input_schema
  local declared = {}
  local function declare(schema, depth)
    if type(schema) ~= "table" or depth > 8 then return end
    for key in pairs(type(schema.properties) == "table" and schema.properties or {}) do declared[key] = true end
    for _, combinator in ipairs({ "anyOf", "oneOf", "allOf" }) do
      for _, branch in ipairs(type(schema[combinator]) == "table" and schema[combinator] or {}) do declare(branch, depth + 1) end
    end
  end
  declare(input_schema, 1)
  local text_fields = { content = true, doc = true, errorformat = true, hunks = true, input_schema = true, new_string = true,
    old_string = true, title = true }

  local function field_listing(t, short)
    if type(t) ~= "table" then return field_text(vim.inspect(t)) end
    local keys = vim.tbl_keys(t)
    local function rank(key)
      if key == program_field then return 1 end
      if not declared[key] then return 3 end
      return text_fields[key] and 2 or 0
    end
    table.sort(keys, function(a, b)
      if rank(a) ~= rank(b) then return rank(a) < rank(b) end
      return tostring(a) < tostring(b)
    end)
    local rows = {}
    for i = 1, math.min(#keys, 30) do
      local k, v = keys[i], t[keys[i]]
      local s
      if k == program_field and type(v) == "string" then
        s = short and both_ends(v) or indented(v)
      elseif program_field and rank(k) == 0 then
        s = shown(v, 100)
      else
        s = field_text(v)
      end
      rows[i] = (declared[k] and label(k, "^[%a_][%w_]*$", 60) or shown(k, 60, true)) .. ": " .. s
    end
    if #keys > 30 then rows[31] = ("... (%d more fields)"):format(#keys - 30) end
    return table.concat(rows, "\n")
  end

  local function wrap_rows(text)
    local width = math.max(20, vim.o.columns - 1)
    local out = {}
    for _, row in ipairs(vim.split(text, "\n", { plain = true })) do
      local line, used = {}, 0
      for _, char in ipairs(vim.fn.split(display((row:gsub("\t", "    "))), "\\zs")) do
        local cells = vim.fn.strdisplaywidth(char)
        if used + cells > width then
          out[#out + 1] = table.concat(line)
          line, used = { "↪ " }, 2
        end
        line[#line + 1], used = char, used + cells
      end
      out[#out + 1] = table.concat(line)
    end
    return table.concat(out, "\n")
  end

  local preview, modal_preview = field_listing(input), field_listing(input, true)
  local browser_page
  if category == "browser" then
    local registry = require("straps.registry")
    local provider = registry.get("fn.browser_targets")
    local ok, found
    if provider and not provider.scope then
      ok, found = pcall(registry.call, "fn.browser_targets", ctx and ctx.bufnr, vim.deepcopy(input), name)
    end
    found = ok and type(found) == "table" and found or {}
    local rows = {}
    local all_steps = type(input) == "table" and type(input.steps) == "table" and input.steps or {}
    local step_rows, listed = {}, {}
    for i = 1, math.min(#all_steps, 100) do
      local step = all_steps[i]
      if type(step) == "table" then
        local others = 0
        for key in pairs(step) do if key ~= "ref" and key ~= "action" and key ~= "value" then others = others + 1 end end
        local action = step.action == nil and "no action" or label(step.action, "^%l+$", 40)
        step_rows[i] = { ref = step.ref, head = ("  step %d: %s"):format(i, action),
          value = (step.value ~= nil and " " .. shown(step.value, 300, true) or "") .. (others > 0 and (" (%d other fields)"):format(others) or "") }
      else
        step_rows[i] = { head = ("  step %d: "):format(i), value = shown(step, 300, true), malformed = true }
      end
    end
    if type(found.tab) == "table" and type(found.tab.url) == "string" then
      browser_page = shown(found.tab.url, 300)
      rows[1] = "current page: " .. browser_page
    end
    local nodes = type(found.nodes) == "table" and vim.deepcopy(found.nodes) or {}
    if type(found.node) == "table" then table.insert(nodes, 1, found.node) end
    for _, node in ipairs(nodes) do
      rows[#rows + 1] = ("element %s (page text): %s %s"):format(label(node.handle, "^[%w_.:-]+$", 40),
        label(node.role or "unknown role", "^[%a -]+$", 200), shown(tostring(node.name or ""), 200, true))
      for i, step in ipairs(step_rows) do
        if step.ref ~= nil and step.ref == node.handle and not listed[i] then
          listed[i] = true
          rows[#rows + 1] = step.head .. step.value
        end
      end
    end
    local heading = "steps on elements without page text:"
    for i, step in ipairs(step_rows) do
      if not listed[i] then
        if heading then rows[#rows + 1], heading = heading, nil end
        local ref = step.malformed and "" or step.ref == nil and " (no ref)" or " " .. shown(step.ref, 40, true)
        rows[#rows + 1] = step.head .. ref .. step.value
      end
    end
    if #all_steps > #step_rows then rows[#rows + 1] = ("... (%d more steps)"):format(#all_steps - #step_rows) end
    rows[#rows + 1] = "fields of the call:"
    local listing = table.concat(rows, "\n") .. "\n"
    preview, modal_preview = listing .. preview, listing .. modal_preview
  end
  local shown_findings
  if name == "bulk_replace" and type(input) == "table" then
    shown_findings = require("straps.findings").signature(ctx and ctx.bufnr)
    local entries, files = 0, 0
    pcall(function()
      local items = require("straps.findings").get_locations(ctx and ctx.bufnr)
      local seen = {}
      for _, e in ipairs(items) do
        entries = entries + 1
        if type(e.bufnr) == "number" and e.bufnr > 0 and not seen[e.bufnr] then
          seen[e.bufnr] = true
          files = files + 1
        end
      end
    end)
    local function describe(program)
      local first, whole = {}, {}
      for _, field in ipairs({ "pattern", "replacement" }) do
        local text = plain_text(input[field])
        local long = #text > 300 or text:find("\n", 1, true)
        first[#first + 1] = field .. ": " .. shown(text, long and 100 or 300)
        if long then whole[#whole + 1] = ("\n%s text:\n  %s"):format(field, program(text)) end
      end
      return ("%s\nflags: %s\nwould substitute over %d findings-list entr%s across %d file%s%s%s")
        :format(table.concat(first, "\n"), shown(input.flags or "ge", 100),
          entries, entries == 1 and "y" or "ies", files, files == 1 and "" or "s",
          input.dry_run and "\ndry_run: no files will change" or "", table.concat(whole))
    end
    preview, modal_preview = describe(indented), describe(both_ends)
  end
  local warning = ""
  if is_delete then
    warning = "Deletion is NOT undo-reversible: there is no buffer undo for a removed file.\n"
  end
  if is_protected then
    warning = "Protected path " .. shown(protected_path, 4096) .. ": " .. display(protected_reason) .. ". Grants do not cover it.\n" .. warning
  end
  preview, modal_preview = warning .. preview, warning .. modal_preview

  local resolves, full_path = pcall(require("straps.state").file_path, is_edit and input.path or "")
  local edited_file = is_edit and resolves and full_path or nil
  local dir, root
  local root_choice_idx, all_choice_idx
  local options
  if is_protected then
    options = { { "&Yes", "yes", "y" }, { "&No", "no", "n" } }
  elseif is_edit and not edited_file then
    options = { { "&Yes", "yes", "y" }, { "&No", "no", "n" } }
  elseif is_edit then
    dir = parent_dir(edited_file)
    root = project_root(edited_file)
    if root == dir then root = nil end
    local function esc(s) return (s:gsub("&", "&&")) end
    options = { { "&Yes", "yes", "y" }, { "&No", "no", "n" }, { "Always in &dir " .. esc(shown(dir, 4096)), "dir", "d" } }
    if root then
      options[#options + 1] = { "Always in this &project (" .. esc(shown(root, 4096)) .. ")", "project", "p" }
      root_choice_idx = #options
    end
    options[#options + 1] = { "Always &all edits", "all edits", "a" }
    all_choice_idx = #options
  elseif is_delete or is_definition then
    options = { { "&Yes", "yes", "y" }, { "&No", "no", "n" } }
  elseif is_edit_cap then
    options = { { "&Yes", "yes", "y" }, { "&No", "no", "n" }, { "&Always this tool", "always tool", "a" },
      { "Always a&ll edits", "all edits", "l" } }
    all_choice_idx = #options
  else
    options = { { "&Yes", "yes", "y" }, { "&No", "no", "n" }, { "&Always this tool", "always tool", "a" } }
  end
  local modal_choices, spec_choices = {}, {}
  for i, option in ipairs(options) do
    modal_choices[i] = option[1]
    spec_choices[i] = { label = option[2], key = option[3], index = i }
  end
  local choices = table.concat(modal_choices, "\n")

  local shown_name = label(tostring(name), "^[%w_.-]+$", 100)
  local function present()
    return require("straps.attention").prompt(ctx, "permission", vim.fn.confirm,
      wrap_rows("straps: allow " .. shown_name .. "?\n" .. modal_preview), choices, 2)
  end
  local body = preview
  local grants
  if dir then
    grants = { "d: always in " .. shown(dir, 4096) }
    if root then grants[#grants + 1] = "p: always in this project " .. shown(root, 4096) end
    body = table.concat(grants, "\n") .. "\n\n" .. preview
  end
  local target
  for _, field in ipairs({ "path", "command", "pattern", "name", category == "browser" and "url" or nil }) do
    if declared[field] and type(input) == "table" and type(input[field]) == "string" then
      target = input[field]
      break
    end
  end
  local grant_key = registry.tool_grant_key(name)
  local directory, window = vim.fn.getcwd(), vim.api.nvim_get_current_win()
  local spec = {
    relay = true,
    arguments = input,
    name = shown_name,
    target = target or browser_page,
    title = "allow " .. shown_name,
    preview = body,
    grants = grants,
    fields = grants and preview or nil,
    choices = spec_choices,
    inspect = is_edit or nil,
  }
  local choice
  if is_edit then
    choice = require("straps.workbench").confirm(name, input, ctx, call_id, present, spec)
  else
    choice = require("straps.dock").confirm(ctx, present, spec)
  end
  if ctx and ctx.cancelled and ctx.cancelled() then return false, "cancelled" end
  if registry.tool_grant_key(name) ~= grant_key then return false, "tool definition changed" end
  if registry.window_cwd(window) ~= directory or vim.fn.getcwd() ~= directory then return false, "execution directory changed" end
  if shown_findings and (choice == 1 or choice == 3 or choice == 4) then
    require("straps.findings").approve(ctx and ctx.bufnr, input, shown_findings)
  end

  if choice == 1 then
    return true
  end
  if is_protected then
    return false, "denied by the user"
  end

  local function grant(key)
    local ok, err = pcall(function() require("straps.registry").grant(ctx.bufnr, key) end)
    if not ok then
      pcall(vim.notify, "straps: grant not recorded: " .. tostring(err), vim.log.levels.ERROR)
    end
  end

  if dir and choice == 3 then
    grant("editdir:" .. dir)
    return true
  end
  if is_edit and root_choice_idx and choice == root_choice_idx then
    grant("editdir:" .. root)
    return true
  end
  if all_choice_idx and choice == all_choice_idx then
    grant("editfiles:*")
    return true
  end
  if not is_edit and not is_delete and not is_definition and choice == 3 then
    grant(grant_key)
    return true
  end

  return false, "denied by the user"
end
]==],
  })
end

return M
