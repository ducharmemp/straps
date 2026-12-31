local M = {}

local SELF_EXTENSION_SRC = [==[
This skill lists every hook with its signature and whether it fans out, every editor event and harness channel, and says
what persists where. The core prompt covers registry_list, registry_get and registry_define, the tool source contract
(input, ctx), ctx.await, input_schema as a JSON string, and the permission categories. The registry_define doc covers
the read and write scheduling flags, and registry_get on a hook shows its full doc.

Fan-out or single-entry

A fan-out hook runs the entry named hook.NAME and then every hook.NAME.<suffix> entry, in registration order, each
under pcall. To add behavior to a fan-out hook, define a hook.NAME.<suffix> subscriber; the default keeps running.
Redefine the base entry only when the user asks to replace the default.

A single-entry hook ignores subscribers, so a hook.NAME.<suffix> entry for it never runs. To change it, redefine
hook.NAME. To keep the old behavior, capture it when your chunk loads and call it from the new function:

  local prev = require("straps.registry").bind("hook.on_progress")
  return function(ev, ctx)
    if prev then prev(ev, ctx) end
  end

bind returns the entry's function as it is when your chunk loads. registry.call on the same name, from inside the new
entry, calls the new entry and recurses.

Hook catalog

- hook.after_write(path, ctx) -> string|nil. Fan-out. Straps appends a returned string to the tool result. The default
  appends ERROR/WARN pull diagnostics for the saved buffer. registry_get hook.after_write lists which tools call it;
  bulk_replace and undo_edit do not. A subscriber that changes the file on disk, such as a formatter, must reload the
  buffer after the change and return a note such as "reformatted by stylua"; without the reload the next edit of the
  file fails with "changed on disk". Reload it with:

  local buf = require("straps.state").find_buf(path)
  if buf then require("straps.registry").call("fn.reconcile_buf", buf) end

- hook.before_batch(calls, ctx). Fan-out. Runs once before the permission gates of a parallel read batch; straps discards
  its return values and errors. No default.
- hook.before_tool(name, input, ctx). Fan-out. Runs before each allowed tool call, pipeline stages included; straps
  discards its return values. No default.
- hook.after_tool(name, input, result, ok, ctx) -> result|nil. Fan-out fold: each subscriber receives the current
  result, and a non-nil return replaces it for the next subscriber. Does not run for pipeline stages. No default.
  The builtin subscriber hook.after_tool.skill_pointers names a skill on the first tool call that matches a
  fn.skill_pointers rule.
- hook.on_turn_start(ctx, turn). Fan-out. Runs at the top of every turn, before the transcript is parsed, so a block
  it appends belongs to that turn. The default does nothing.
- hook.on_run_start(ctx). Fan-out. The default posts the multiplayer notice when other agents are running, except
  in a spawned session that holds no grants.
- hook.on_run_end(ctx, reason). Fan-out; reason is "ok", "cancelled", "max_turns", "stalled", "blank", "truncated",
  "refused", "unverified" or "error". The default does nothing. The builtin subscriber hook.on_run_end.notify_parent
  tells a parent its subagent finished.
- hook.on_file_result(name, files, ctx). Fan-out. Observes successful read_file and glob results; return values have
  no effect. No default.
- hook.on_progress(ev, ctx). Single-entry. Progress display; ev.type is start, thinking, tool, tool_done, gate,
  rollover, steer_queued or done. The default draws the indicator on the session buffer.
- hook.on_define(entry). Single-entry. Straps calls it after each registry definition except guard definitions. No
  default.
- hook.confirm(name, input, ctx, call_id) -> allowed, reason, source. Single-entry. The permission gate for the model's
  tool calls, pipeline stages included. Lua that calls registry.call("tool.X") directly does not pass through it,
  except for spawn, spawn_wait and send_message. Redefining hook.confirm falls under the define category. Never
  redefine it to allow, or to allow without a prompt, a call the current gate would prompt for or refuse, unless the
  user asks.
- hook.guard.<suffix>. Holds the user's policy chain; you cannot change it. Load skill.guards when the user asks to
  block a kind of call.

Editor events and harness channels

Straps fires these User autocmds; each callback receives the listed fields in args.data:

- StrapsRunStart {bufnr}. A run started.
- StrapsRunEnd {bufnr, reason, turns, cancelled}. A run ended.
- StrapsStatusChanged {bufnr, status}. The session status changed to running or idle.
- StrapsBlocked {bufnr, kind}. The session started waiting on the user; kind is permission or question.
- StrapsUnblocked {bufnr}. The session stopped waiting on the user.
- StrapsSessionClosed {bufnr}. The session buffer was unloaded or wiped and stayed so.
- StrapsCredentialsChanged {provider, action, kind}. :StrapsLogin stored a credential (action "stored", kind "key",
  "chatgpt" or "codex") or :StrapsLogout deleted one ("deleted"). Token refreshes fire nothing.
- StrapsFanout {bufnr, index, status, child}. An agent item changed status. An entry whose worker spawns fires started
  and later its final status; other entries fire only the final status. Final statuses: finished, timed out (stopped),
  error, cancelled, ended: <run reason>, not started, skipped: <reason>, or findings list replaced. bufnr is the calling session, index the item number, child the worker buffer once it exists.
  tool.fanout fires it, so redefining tool.fanout silences it.

Straps fires the run events and StrapsSessionClosed directly, so redefining a hook does not silence them. StrapsBlocked
fires when attention.wait, which the built-in permission and question prompts call, records a wait while none
is open; StrapsUnblocked fires when the last wait is released, or when the run ends or the buffer unloads with a wait
open. A replacement hook.confirm or question UI that skips attention.wait fires neither.

An autocmd outlives the session that created it and does not survive a restart, so create it in a named augroup.
StrapsSessionClosed fires from a scheduled callback and can come before or after that session's last StrapsRunEnd; check
nvim_buf_is_valid in callbacks. Callbacks of StrapsBlocked, StrapsUnblocked and StrapsSessionClosed must vim.schedule
any action: the prompt can be created after StrapsBlocked fires, and StrapsUnblocked at run end fires before the idle
stamp. A synchronous prompt (config.permission_review = "modal", the modal vim.fn.confirm prompt in
layers/permissions.lua) can have ended by the time a scheduled callback runs.

Harness channels: fn.autocmd_bridge delivers any autocmd to a session as a message; fn.session_notify is the delivery
policy every harness-to-agent channel uses, and it starts an idle session unless opts.wake is false;
fn.start_for_unread(bufnr, info) returns true to start one more run for messages that the ended run did not read;
fn.spawn_notice is the subagent completion text. fn.notify_watchers(target,
event, reason, cancelled, snapshot) decides watch_agent delivery and is resolved globally, so a session-scoped
redefinition does not apply; a redefinition must pass each watch's wake value to fn.session_notify, and must use
snapshot.watchers for closed once the target buffer is wiped or deleted.

Async tools

A ctx.on_cancel(fn) handler is dropped when the next ctx.await returns, so register it right before the await it
guards, or call ctx.on_cancel(fn, true) to keep it across awaits. Raise an error for a failure you must see as a tool
error.

What persists where

Session tools of a top-level, file-backed session persist beside the transcript in <transcript>.tools.json and come
back on resume; the user reviews them again only when the file changed outside this Neovim or straps' record of it is
gone. Session hooks, fns and skills do not persist. The core prompt's "# Self-extension" section states which
persistent files you may write and when, and its ask_user rule covers writes to stdpath("config").

When a session tool or skill would serve later sessions in this project, tell the user its name and suggest
:StrapsPromote <name> (or :StrapsPromote! <name> for every project). The command shows the user the rendered
definition, appends it to .straps.lua or the global corpus after their approval, and records the project file's new
trust hash. It is the user's command: do not call require("straps").promote yourself. A confirm option passed to it
replaces the user's review. It refuses a name that already has a global definition, so a redefined builtin or .straps.lua tool stays a
hand edit.
]==]

local MANAGING_CONTEXT_SRC = [==[
This skill covers what happens to earlier transcript content and how to get exact output back. The transcript_excise
tool doc covers excising, and the core prompt's "# Tool use" covers small reads and capture, pipe, tee and peek.

Rollover

When estimated input reaches 90% of the usable input allowance for the route and model, a file-backed session
continues in a new .straps file that starts from a "Historical handoff" summary. Straps skips the check when the
allowance is unknown, or when fn.provider, the route's provider function or its request builder is redefined. The
predecessor keeps the full transcript at its original path. The new file names that path in a user block:

  [straps] Predecessor session path: "<path>"

The summary can leave out or misstate facts. Straps asks for a last section, "Not in this handoff", that names the
gaps the previous session knew about. The section can be missing or incomplete. Straps copies the original and the
latest marked user message and the newest ask_user answers. The user block after the summary counts the user messages,
messages from other agents and answers that Straps did not copy, and the tool outputs that it removed before the
summary was written. It does not count Straps notices or data piped into a copied message. The counts cover one
rollover, and the block says when the predecessor continues an earlier file. Treat what the new file does not mention
as unknown. After several rollovers, a fact can be in an earlier session file; each file that continues another one
names it.

The summary does not keep exact tool output. When you need an exact earlier result (a command's output, a file's
former content, a line number), read the predecessor with read_file and offset/limit, or grep it.

Manual compaction

fn.compact replaces old tool blocks in place with shorter versions. It runs only when the user runs :StrapsCompact.
Rollover is the automatic path. Both drop detail that exists only in tool results, so restate findings in reply text
before either happens.

Excising after a side investigation

When a side investigation ends, state its conclusion in reply text, then excise the blocks that produced it with
transcript_excise. Every later request is smaller, which delays rollover.
]==]

local CHOOSING_EDIT_TOOLS_SRC = [==[
This skill maps each kind of edit to a tool. The core prompt covers edit_file versus write_file, rename_symbol,
code_action, format and the undo_edit modes. The tool docs cover each tool's parameters.

Case to tool

- You know the line ranges, or one file needs several hunks: patch_file, one call for all hunks.
- One identifier, renamed everywhere: rename_symbol. The same plain text in many files: grep, then bulk_replace in
  the same run.
- A diagnostic with a known fix: fix_diagnostic (list, then apply by index). A refactor the server offers at a
  position: code_action.
- Revert one of several edits to a file and keep the later ones: undo_edit with path and revert_seq. Revert the last
  N edits to one file: undo_edit with path and steps=N.
- Move or rename a file: move_file. The language server rewrites references only when it supports file renames, so
  afterwards grep for the old path or module name and fix what remains.
- Delete a file: delete_file. undo_edit cannot restore the deleted file; it reverts only the reference edits.
- Read one syntax node (a function body, a class, a table literal) without knowing its name: node_at or read_node at
  a position. Check tree_sitter_status first when the file may have no parser.
- Read the code around every grep match: read_findings. It prints each match's enclosing function once, or a window of
  lines when the match is outside a function, in a function over 200 lines, or in a file without a parser.

Order that matters

bulk_replace acts on this session's findings list. grep, set_findings, run_quickfix and the tools called with
quickfix=true replace that list, and hook.on_run_end.reply_refs can replace it at the end of a run. Run grep in the
same run as bulk_replace, right before it.
]==]

local GUARDS_SRC = [==[
The user asked to block, forbid or always refuse a kind of tool call or command. A guard is the durable answer.
registry_define cannot install one in a running session; you write it into the user's configuration with their
approval, and it takes effect after they restart Neovim.

What you cannot do

Straps freezes the guard chain when the first straps session opens and at every run start. After that, registry_define
of hook.guard.* raises until Neovim restarts, and a .straps.lua cannot hold a guard. You are inside a session, so the
chain is frozen: a guard you write takes effect at the next Neovim start.

Where the guard goes

Write it into the user's stdpath("config")/straps/init.lua, or into their Neovim init.lua after
require("straps").setup(). Either file runs without a trust prompt, so follow the core prompt's ask_user rule for
stdpath("config"): show the full resulting file text with ask_user (content=, options yes and no) and write only after
the user picks yes; in a session without ask_user, put the text in your final reply and do not write the file. Tell
the user the guard takes effect after a restart.

Guard shape

Every guard runs for every op, in registration order:
  ("before", name, input, ctx, info)
  ("after",  name, input, result, ok, ctx, info)
  ("define", spec, opts, info)
  ("remove", name, opts, info)
info is { active = bufnr|nil, executing = tool|nil, frozen = bool }.
To block, return false and a reason string. The tool does not run, and you see "blocked by <guard>: <reason>"; for
define and remove, the call raises. For "after", a returned string replaces the result the model sees. Any other return
lets the call through. Returning true does not skip the confirm prompt. A guard that raises blocks. Scope guards by op
and name: a guard that blocks every define also blocks registry_define and session skills.

Example in pseudocode

This outline shows the shape of a guard that refuses force pushes. It is pseudocode, not Lua to paste, and not a
complete filter:

  define hook.guard.no_force_push as function(op, name, input):
    if op is "before"
        and name is bash, run_in_terminal or run_quickfix
        and input.command is a git push with --force, -f or a +refspec:
      return false, "force push is blocked by the user's guard"

Commands reach the gate as bash (capture, pipe, tee and peek commands too), run_in_terminal and run_quickfix, all with
input.command; a session tool that runs a shell command reaches the gate under its own name. Write the real guard with
require("straps.registry").define({ name = "hook.guard.<name>", kind = "hook", doc = ..., source = <Lua returning the
function> }). Matching shell text misses commands that quoting, aliases, scripts or subshells hide: tell the user so,
and test the predicate on the commands the user cares about before you write the file.

Verify

Before reporting done, check that the file compiles: run nvim --headless -l with a chunk that calls load() on the
file's text and prints the error, if any. Straps loads stdpath("config")/straps/init.lua at the first session open: a
file that does not compile installs nothing, a file that raises partway installs the definitions above the error, and
straps shows an ERROR notification for both. A Neovim init.lua runs at Neovim start, and Neovim reports its errors.
After the restart, :checkhealth straps lists installed guards.

Limits

A granted lua or exec category, or a trusted .straps.lua, runs full-privilege Lua in the same process, which can
bypass the guard chain. Tell the user that a guard blocks ordinary tool calls, and that an agent holding those grants
can bypass it.

Immediate alternative

For the current session only, a session-scoped hook.confirm wrapper can veto matching calls without a restart. Its
source captures the current gate with local prev = require("straps.registry").bind("hook.confirm") and returns a
function(name, input, ctx, call_id). For a matching call, that function returns false, a reason and "hook"; without
"hook", the model sees the refusal as "user denied". For every other call, it returns prev(name, input, ctx, call_id).
Match the same tool names as the guard. The wrapper does not see Lua that calls registry.call directly, except for
spawn, spawn_wait and send_message, and redefining it wraps the previous wrapper. Redefining hook.confirm falls under
the define category, so the user confirms it. Offer it in addition to the guard. ]==]

local WRITING_SKILLS_SRC = [==[
This skill covers how to write a skill that a later session finds and uses. The core prompt's "# Self-extension"
section says when knowledge belongs in a skill and when capability belongs in an extension.

The trigger

The doc line of a skill.* entry, or the description of a SKILL.md, is the load trigger: it is the only part listed
under "# Skills" and in the skill tool's listing. Name the situation in which the agent must load the skill, in terms
the agent can recognize at that moment ("Before running the integration tests", "When a build fails with missing
OPENSSL_DIR"). A summary of the contents does not trigger a load.

The body

Write the procedure and the facts that took effort to learn: exact commands, file paths, the order of steps, and the
error each wrong step produces. Leave out what the prompt or the tool docs already say.

Where a skill lives

The core prompt's "# Self-extension" section says which of these you may write without being asked.

- Project skill: .agents/skills/<name>/SKILL.md at the project root.
- User skill, for every project: ~/.agents/skills/<name>/SKILL.md.
- Session skill: registry_define with kind "skill", source = the prose, doc = the trigger. It uses the read category,
  does not prompt, and expires with the session. A skill defined mid-session appears in the skill tool's listing and
  not under "# Skills", which straps composes at session start.

A SKILL.md has YAML frontmatter holding name and description, then a markdown body. Files beside SKILL.md are listed,
not read, when the skill loads. When two roots hold a skill of the same name, project roots override user roots, and
user roots override skills that plugins ship on the runtimepath; :help straps-skill-files gives the full order.

The name must match [A-Za-z0-9_-], must not start with "-", and must be at most 256 characters; straps skips other
names. The Agent Skills specification recommends lowercase letters, digits and "-", at most 64 characters, and a
description of at most 1024 characters; straps truncates a longer description. A skill.<name> registry entry hides a
SKILL.md whose name equals <name> exactly, so a SKILL.md named guards is hidden by the built-in skill.guards; a
SKILL.md named self-extension is not hidden by skill.self_extension.

Verify

The skill tool runs discovery on every call, so a SKILL.md written now loads at once; it appears under "# Skills" only
from the next session. Call the skill tool with no name, confirm the new name and description are listed, then load
it by name. If it is missing, check that no skill.<name> registry entry has the same name, then run eval_lua with code
'return require("straps.registry").call("fn.discover_skills").diagnostics'; the diagnostics name any other reason.
]==]

local INSPECTING_EDITOR_SRC = [==[
This skill covers reading live editor state with eval_lua.

How eval_lua runs

eval_lua runs your chunk synchronously inside the tool call, so the core prompt's rule against vim.system():wait(),
vim.fn.system and vim.wait in tool sources applies to eval_lua chunks. Run subprocesses with bash.

eval_lua is in the lua category. Without a lua grant or an "Always this tool" answer, each call asks the user, so put
every query into one chunk that returns a table. Straps refuses eval_lua in a child spawned with readonly, or with an
allow list that names neither lua nor eval_lua.

Straps truncates any tool result longer than max_tool_result_bytes (default 100000). Slice long lists inside the chunk
before returning them.

Every value a query returns enters the transcript and goes to the provider. Read only the registers and messages the
question needs.

The user's window

When the context tool reports the straps session buffer in the focused window, the current window is the session
window, and its jumplist and window-local options describe that window. The context tool lists windows from every tab
page and prints a buffer without a name as "buffer N", where N is the buffer number. vim.fn.win_findbuf(bufnr) returns
every window that shows the buffer. Each of those windows has its own cursor, jumplist and window-local options; when
there is more than one, say which window you read. Read a window's jumplist with vim.fn.getjumplist(winid, tabnr),
where tabnr is vim.api.nvim_tabpage_get_number(vim.api.nvim_win_get_tabpage(winid)). Run option and mapping queries
inside vim.api.nvim_win_call(winid, fn).

Read-only queries

- Registers: vim.fn.getreginfo('"'), or another register name.
- Marks: vim.fn.getmarklist() for global marks, vim.fn.getmarklist(bufnr) for a buffer's marks.
- Jumplist: vim.fn.getjumplist(winid, tabnr).
- The quickfix list: vim.fn.getqflist({ title = 1, items = 1 }). Inside a session, the grep, run_quickfix and
  set_findings tools leave the global quickfix list unchanged and write to the session's location list or a private
  store. :StrapsSearch writes to the global quickfix list.
- Messages: vim.api.nvim_exec2("messages", { output = true }).output.
- An option's value and where it was set: vim.api.nvim_exec2("verbose set number?", { output = true }).output.
- A mapping and where it was set: vim.api.nvim_exec2("verbose nmap <lhs>", { output = true }).output. For a table,
  call vim.fn.maparg(lhs, mode, false, true).
- A highlight group: vim.api.nvim_get_hl(0, { name = "Normal" }).

"Last set from" names the script Neovim was sourcing when the value was set:

- For a value set in a Lua module loaded with require, it names the sourced script that started the chain of
  requires, such as init.lua or a file under plugin/.
- For a value set in an autocmd callback, it names the sourced script that was running when the autocmd was created,
  by the rule above.
- For a value set in a scheduled callback, it says "Lua".


vim.fn.has returns 1 or 0, and 0 is true in Lua. Before calling an API that depends on the Neovim version, test
vim.fn.has("nvim-0.12") == 1.

Leave the user's state as it was

Do not move the cursor, change the current window outside nvim_win_call, or write registers or options while
inspecting. Run a command that needs a
buffer context in a scratch buffer: create it with vim.api.nvim_create_buf(false, true), run the command inside
vim.api.nvim_buf_call, read the result, and delete the buffer with vim.api.nvim_buf_delete(buf, { force = true }).
Creating and deleting the scratch buffer fires BufNew, BufUnload and BufWipeout, and runs the user's autocmds for
those events. Its local options hold the global values, so a query there reports no buffer-local value of the user's.
]==]

local EDITING_NEOVIM_CONFIG_SRC = [==[
This skill covers finding, changing and checking the user's Neovim configuration. Change the configuration only when
the user asks, as the core prompt's "What persists" rule says. When the configuration raises an error and the user
has not asked for a change, report the error and the change that fixes it.

Find the file

- The config directory: vim.fn.stdpath("config"). The init file Neovim loaded: vim.env.MYVIMRC. MYVIMRC is nil when
  Neovim started with -u <file>, took its init commands from $VIMINIT, or found no init file. Look for -u <file> in
  vim.v.argv and read vim.env.VIMINIT to tell the cases apart. The startup check below runs without that -u file, so
  after a start with -u, ask the user to restart Neovim instead.
- Generated files: resolve each path with vim.fn.resolve(path) before writing it. When the path resolves into
  /nix/store, or a tool such as home-manager or chezmoi generates the file, edit the source file the generating tool
  reads, leave the generated file as it is, and tell the user the command that applies the change.
- Sourced scripts: vim.api.nvim_exec2("scriptnames", { output = true }).output. scriptnames omits Lua modules loaded
  with require; grep the config's lua directory for them.
- The file that set an option or mapping: the verbose queries in skill.inspecting_editor name the script Neovim was
  sourcing, which for a Lua module is the sourced script that started the chain of requires. Grep the config directory
  for the option or mapping.
- A plugin's configuration: grep the config directory for the plugin's repository name.

Write

1. Check the proposed Lua text before asking. Put the text in a Lua long string whose closing bracket does not occur
   in the text, such as local text = [=[ ... ]=], and return select(2, load(text, "@" .. path)) or "ok" from eval_lua.
   It returns "ok" or the syntax error without running the text.
2. Follow the core prompt's ask_user rule for stdpath("config") writes, including its rule for a session without
   ask_user. Apply the same rule to an init file outside stdpath("config") (the -u file, or the target of a symlinked
   init.lua) and to a generating tool's source file.

Check

1. Syntax, after the write: return select(2, loadfile(path)) or "ok" from eval_lua, with path absolute. It returns
   "ok" or the syntax error without running the file. A Vimscript file has no syntax step; use the startup check.
2. Startup, through bash. The check runs the user's whole startup and exit, plugin managers and exit handlers included.
   Read the config first. When it uses a plugin manager, writes files on exit, or you cannot tell, do not run the
   check. In those cases, ask the user to restart Neovim and paste any error it prints.

   env -u NVIM timeout 30 nvim --headless -i NONE "+lua vim.defer_fn(function() vim.cmd('qa!') end, 1000)" 2>&1

   Read the output. Neovim exits 0 even when init.lua raises, and prints each error to stderr. The quit waits one
   second, so VimEnter handlers and callbacks scheduled inside that second run first.

   The check misses errors raised after that second. It also misses errors from events a headless run never fires:
   UIEnter, and the file-open and InsertEnter events that plugin managers use to load lazy plugins. A clean startup
   can print output, such as a print or a deprecation warning. -i NONE keeps the run from writing the user's shada
   file.
3. stdpath("config")/straps/init.lua runs once per Neovim process, when the first straps session opens. The startup
   check does not run it, and this session has already run it. Tell the user that a Neovim restart applies the change.

Apply

Do not source init.lua inside this Neovim. Sourcing reruns its top-level code, including any setup() call written
there, while the modules it loaded with require keep their old state. Tell the user that a restart applies the change.
When the user asks to apply a Lua module change now, run package.loaded[name] = nil and then require(name) in
eval_lua. Only that module reruns; the modules it requires stay loaded. Each autocmd the module creates then exists
twice, unless the module creates it in a group that clears on creation: one made with nvim_create_augroup, whose clear
option defaults to true, or a Vimscript augroup that starts with autocmd!. The rerun also repeats any setup() call in
the module, so do not reload a module that calls require("straps").setup().
]==]

local RUNNING_CHECKS_SRC = [==[
A check passes when it returns and fails when it raises. Straps does not interpret the text. Read the combined status:
a guard can withhold results and concurrent writes can make them inconclusive. If you cannot define tools,
use the supplied check or report the command you would run. Otherwise register the project's build, test or lint command
on first use unless registry_list shows an existing tool for it. Call the stock command tool directly with ctx:

  return function(input, ctx)
    return require("straps.registry").call("tool.run_quickfix",
      { command = [=[<command>]=], errorformat = [=[<errorformat>]=] }, ctx)
  end

Replace <command> and <errorformat>, and keep the long-string brackets: an errorformat holds backslash sequences such
as %\d that a quoted Lua string rejects. That call keeps the parsed locations in the session's findings. run_quickfix
opens the findings window when there are entries; add open = false to leave the window layout unchanged. Pick the
command and errorformat as the sections below describe.

A check can raise its own error instead:

  return function(input, ctx)
    if vim.fn.filereadable("dist/index.html") == 0 then error("missing dist/index.html", 0) end
    return "found dist/index.html"
  end

Try the check before assigning writers. Give spawn and spawn_wait its bare name as check. Only the parent checks the
combined result. A wrapper around the command tool cannot borrow permission. Treat child-editable tests and shell code
from a child's input as granting exec.
errorformat

run_quickfix reads the global errorformat when you pass none. A buffer-local errorformat has no effect on it.
Filetype plugins and :compiler without ! set only the buffer-local errorformat. Neovim's default matches gcc and make
output.

Neovim ships compiler plugins, including cargo, go, gcc, pytest, mypy, ruff, eslint, tsc, jest, rspec and
shellcheck; list the rest with vim.api.nvim_get_runtime_file("compiler/*.vim", true). A compiler's errorformat parses
the output of the command in its makeprg. Read both from eval_lua:

  local b = vim.api.nvim_create_buf(false, true)
  local ok, err = pcall(vim.api.nvim_buf_call, b, function() vim.cmd("compiler cargo") end)
  local got = { errorformat = vim.bo[b].errorformat, makeprg = vim.bo[b].makeprg }
  vim.api.nvim_buf_delete(b, { force = true })
  return ok and got or err

Pass the errorformat to run_quickfix. Add the makeprg's output-format flags to the project's own command:
shellcheck -f gcc, eslint --format stylish, mypy --show-column-numbers, ruff --output-format=concise. Leave out the
makeprg's other flags, such as mypy --strict or ruff --preview, because they change what the tool checks. An empty
makeprg leaves the command to you.

The snippet runs the plugin in an unnamed buffer with no filetype. An empty errorformat means the plugin set none for
that buffer; spotbugs, for example, sets none for an unnamed buffer. run_quickfix then uses the global errorformat.
The snippet changes no global option, but it fires the user's OptionSet autocmds for cpoptions, errorformat and
makeprg. Use :compiler without !, because :compiler! sets the global errorformat and makeprg. The snippet runs the
plugin's Vimscript in the user's Neovim. cargo and decada add autocmds. decada also changes v:this_session and adds a
VimLeavePre autocmd that runs mksession! when the user quits, so do not run the snippet for decada. A few plugins
raise, and the snippet returns the error.

Reading the result

bash, run_in_terminal and run_quickfix raise the full result text on a nonzero exit, signal, timeout or failed start.
bash raises on refusal or an output cap kill. The wrapper above propagates the error. If you expect a nonzero exit,
use pcall to receive false and the full text. Check the exit code and raise any unexpected failure with error(text, 0).
run_quickfix never returns the raw output. It lists at most 100 entries, and it adds a note about an unmatched
errorformat only when you passed none.

- In bash and run_quickfix, a run killed by its timeout ends its first line with "(killed: exceeded timeout of N ms)",
  and a run killed by a signal ends it with "(killed by signal N)". Either failure can show exit code 0. When the
  shell survives a child that a signal killed, the result shows exit 128+N without a note.
- run_in_terminal marks a timeout with "(stopped: exceeded timeout of N ms)". A signal gives exit 128+N without a note.
- Exit 0 and no entries: the command printed nothing the errorformat matched. When you passed a compiler's
  errorformat, confirm the command has the makeprg's output flags before telling the user the check passed.
- A nonzero exit and no entries: the errorformat did not match, or the command failed without printing locations,
  for example because the command does not exist.

When the result does not show why a run failed, rerun the command with bash and 2>&1 | tail -n 200, read the
output, and fix the
errorformat or the command. bash's timeout defaults to 120000 ms and run_quickfix's to 300000 ms; pass the same
timeout_ms to both.

run_quickfix parses all of stdout, then all of stderr, so it parses a message split across the two streams out of
order. Add 2>&1 to the command. Each stream is parsed up to 262144 bytes; when the result says the output was
truncated, narrow the run to fewer files or tests.

The command runs in Neovim's global working directory, and relative paths to existing files in its output resolve
against that directory. A relative path to a missing file resolves against the current window's directory. A command
that changes directory can print paths relative to that directory. run_quickfix then resolves them against the global
working directory and lists the wrong files, unless the errorformat reads a directory line with %D.

Diagnostics

The default hook.after_write appends ERROR and WARN diagnostics only from language servers that support pull
diagnostics and answer within after_write_diagnostics_ms (default 800). A write result without a diagnostics note
does not show the file is clean: after_write_diagnostics may be false, no server may be attached, the server may push
diagnostics, or it may answer late. The diagnostics tool reports what Neovim holds at the moment you call it. Before
telling the user the code has no errors, run the build or the typecheck.
]==]

function M.register()
  local define = require("straps.registry").define_default
  define({
    name = "skill.self_extension",
    kind = "skill",
    doc = "Before defining or redefining a hook, before writing code that reacts to straps' User autocmds, or before"
      .. " writing anything that persists past this session.",
    source = SELF_EXTENSION_SRC,
  })
  define({
    name = "skill.managing_context",
    kind = "skill",
    doc = "When a side investigation ends, when the transcript starts from a predecessor session's handoff, or when"
      .. " you need exact tool output from earlier in a long session.",
    source = MANAGING_CONTEXT_SRC,
  })
  define({
    name = "skill.choosing_edit_tools",
    kind = "skill",
    doc = "Before an edit that edit_file and write_file do not fit (several hunks, a partial revert, moving, renaming"
      .. " or deleting a file, the same text in many files), or before reading one syntax node whose name you do not"
      .. " know.",
    source = CHOOSING_EDIT_TOOLS_SRC,
  })
  define({
    name = "skill.guards",
    kind = "skill",
    doc = "When the user asks to block, forbid or always refuse a kind of tool call or command.",
    source = GUARDS_SRC,
  })
  define({
    name = "skill.writing_skills",
    kind = "skill",
    doc = "Before defining a skill.* entry or writing a SKILL.md file.",
    source = WRITING_SKILLS_SRC,
  })
  define({
    name = "skill.inspecting_editor",
    kind = "skill",
    doc = "Before using eval_lua to read editor state, or when the answer depends on editor state the context tool does"
      .. " not report: registers, marks, the jumplist, the quickfix list, :messages, or where an option or mapping was"
      .. " set.",
    source = INSPECTING_EDITOR_SRC,
  })
  define({
    name = "skill.editing_neovim_config",
    kind = "skill",
    doc = "Before editing a file under stdpath(\"config\") or the user's init.lua, or when the user's Neovim"
      .. " configuration raises an error at startup.",
    source = EDITING_NEOVIM_CONFIG_SRC,
  })
  define({
    name = "skill.running_checks",
    kind = "skill",
    doc = "Before the first build, test, lint or typecheck run in a session, when run_quickfix reports no entries for"
      .. " a nonzero exit, or before concluding from diagnostics or a write result that the code has no errors.",
    source = RUNNING_CHECKS_SRC,
  })
end

return M
