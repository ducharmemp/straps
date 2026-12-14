# straps.nvim

A fully integrated, Neovim-oriented agent harness with editable conversations and malleable tooling.

Straps puts a coding agent inside the editor instead of beside it. Agents can inspect buffers, navigate through LSP and tree-sitter, edit files through native undo history, run commands, and show results in Neovim's own UI.

- **The conversation is a buffer.** Edit an earlier message or tool result, then continue from the transcript you see.
- **Tools meet the editor.** File edits respect unsaved buffers. Diagnostics, definitions, references, quickfix lists, diffs, terminals, and undo are first-class tools. `run_in_terminal` runs its command in a hidden terminal buffer by default. Use `show=true` to open a split while it runs, or `show_terminal` to see the output later. Opening the split does not move focus. When a reply cites two or more `path:line` locations, straps loads them into the session window's location list (titled `straps: reply refs`), so `:lnext` walks the reply. Locations an on-screen session loads with `set_findings` also show as INFO diagnostics (source `straps`) in signs and `]d`/`[d`, until its next `set_findings`; set `findings_diagnostics = false` to turn them off.
- **Tooling can adapt.** Tools, hooks, providers, and core functions live in a runtime registry. You or the agent can inspect and redefine them.
- **Improvements can persist.** Straps saves tools the agent defines for a top-level, file-backed session beside its transcript in `<transcript>.tools.json`. Resuming the session restores eligible tools before the first model request. Keep tools for other sessions in `.straps.lua` or your Neovim configuration. `:StrapsPromote` appends a session tool or skill there after you review it.
- **Sessions can work together.** Agents can delegate work to subagents, message each other with `send_message`, subscribe to another agent's run start, run end, close, or wait on the user with `watch_agent` (an idle watcher is started when the event fires, except for a wait on the user), and coordinate through shared Neovim buffers. A subagent uses its parent's resolved provider and that provider's model unless `spawn` names others. Spawned children use `config.max_turns`; `spawn` rejects per-child turn limits. The transcript labels harness messages `harness` and agent messages `agent N`. A spawned child's opening task shows the parent's agent number. For many small, exactly specified edits, an agent fills the findings list with one instruction per job and calls `fanout{model=...}`: one subagent per entry, all on that model, with each file's entries in order and different files at once.

Stock `spawn`, `spawn_wait`, and `send_message` skip ordinary confirmation; `fanout` asks once per call. Child grants, recipient restrictions, and custom confirmation vetoes still apply. `spawn` asks once per parent session before sharing a child’s task and metadata with a resolved provider route other than the parent’s current route. A route change invalidates an in-flight call. `spawn` refuses provider routes that it cannot verify, including custom provider definitions.

For example, after registering `tool.check_parser`, spawn the child with `allow=["check_parser"]` and `report_calls=["check_parser"]`. `spawn_wait` reports whether the dispatcher ran that definition, even if the child’s answer says otherwise. Read the check’s result to determine whether the tests passed. `report_calls` alone grants no permission.

## Attach a PNG

In an idle Straps session, leave the composer empty and write your question in the transcript’s trailing user block. Run `:StrapsAttachImage ./screenshots/login.png` and review the filename, image dimensions, and destination before choosing **Share once**. Straps reads the dimensions from the PNG. Use a static PNG up to 4 MiB, 8192 pixels per side, and 16,777,216 pixels total. The provider receives the original file, including embedded metadata.

The transcript keeps a text receipt. Subsequent turns, forks, and reopened sessions do not receive the pixels. A failed upload requires a new submission. See `:help :StrapsAttachImage` for supported routes. For interactive desktop capture on macOS or Wayland, enable the optional `:StrapsCaptureRegion` command as described in `:help straps-desktop-capture.txt`. Desktop capture installs no model tool.

## Requirements

- Neovim >= 0.11
- `curl` on `PATH`
- An Anthropic or OpenAI API key, a ChatGPT subscription for the OpenAI provider, or a llama.cpp `llama-server`

Every provider finds its key the same way: the key stored by `:StrapsLogin <provider> key` first (after a ChatGPT login for OpenAI), then the environment. Store a key with `:StrapsLogin anthropic`, `:StrapsLogin openai key` or `:StrapsLogin llamacpp`; straps prompts for the key without echoing it and writes it to `$XDG_CONFIG_HOME/straps/<provider>_api_key` (mode 600, and the `straps` directory mode 700). A relative `$XDG_CONFIG_HOME` is ignored. Or set it in the environment:

```sh
export ANTHROPIC_API_KEY=...
# or
export OPENAI_API_KEY=...
# or, for llama.cpp
export LLAMACPP_API_KEY=...
```

A key file you write by hand (`~/.config/straps/anthropic_api_key`, `openai_api_key` or `llamacpp_api_key`, first line) must not be accessible by group or other users: straps refuses it, even when the variable is set, until you run `chmod 600` on it. `:StrapsLogout <provider>` deletes the stored key and names any variable that is still set; without a provider argument it asks before deleting the current provider's key.

To use the OpenAI provider with a ChatGPT subscription instead of an API key, sign in with ChatGPT:

1. Run `:StrapsLogin openai`. Straps opens the ChatGPT sign-in page, prints its URL, and listens on `127.0.0.1:1455` for the redirect.
2. Sign in. The browser lands on a straps page that says to return to Neovim, and straps finishes the login.
3. If the page after sign-in fails to load or belongs to another program, copy its full URL from the address bar and run `:StrapsLogin openai <url>`. That happens when straps could not listen on port 1455 (the start message says so), or when the browser runs on another machine than Neovim, for example with Neovim over SSH.

A pending login holds port 1455 for up to 15 minutes of wall-clock time, suspends included, so a `codex login` started in that window finds the port taken. `:StrapsLogout openai` cancels the pending login and frees the port, and it also deletes the stored OpenAI API key and both stored logins. To cancel only the pending login and close its listener, run `:lua require("straps.oauth").cancel_login("pending_login")` (or `"pending_codex_login"` for the Codex login).

Straps stores the login in `$XDG_CONFIG_HOME/straps/openai_oauth.json` (mode 600) and refreshes it automatically. OpenAI keeps one stored credential: a ChatGPT login deletes a stored OpenAI API key (a symlinked key file is left in place, and the login takes precedence over it), and `:StrapsLogin openai key` signs out of ChatGPT. A stored login takes precedence over `$OPENAI_API_KEY`; `:StrapsLogout openai` removes it. `:checkhealth straps` reports which source is in use. The login token is only sent to `https://api.openai.com`, so it does not work with a custom `openai_base_url`.

For accounts or models that login does not serve, sign in the way the Codex CLI does:

1. Run `:StrapsLogin openai codex`. Stop any running `codex login` first; it listens on port 1455 and takes the code.
2. Sign in. Straps listens on `localhost:1455` and finishes the login, as above. If the page after sign-in fails to load or belongs to another program, copy its URL and run `:StrapsLogin openai <url>`.
3. Pick a Codex model with `:StrapsModel`.

Codex model discovery sends the pinned `client_version=1.180.0`, verified against the catalog endpoint. Straps does not update this version automatically.

Straps stores this login in `$XDG_CONFIG_HOME/straps/openai_codex.json` (mode 600) and sends requests to `https://chatgpt.com/backend-api/codex/responses`. It replaces the ChatGPT login and the stored key, and each of those replaces it. Like the ChatGPT login, it does not work with a custom `openai_base_url`.

Each provider has a default base URL: `https://api.anthropic.com`, `https://api.openai.com` and `http://127.0.0.1:8080` for llama.cpp. Set `base_url`, `openai_base_url` or `llamacpp_base_url` in `setup()` to change it. The URL must start with `http://` or `https://` and a host, and have no whitespace, query or fragment; a trailing `/` or `/v1` is dropped, the scheme and host are lowercased, and a default port (`:80` for http, `:443` for https) is dropped.

Ripgrep is optional. Straps has no required Lua dependencies.

### llama.cpp

The `llamacpp` provider sends requests to a llama.cpp `llama-server` through its Anthropic-compatible `/v1/messages` endpoint. Set the server URL and a model in `setup()`:

```lua
require("straps").setup({
  provider = "llamacpp",
  llamacpp_base_url = "http://127.0.0.1:8080",
  llamacpp_model = "qwen-dense",
})
```

A llama.cpp model is required: straps raises an error before sending a request without one. Use the server's `--alias`, or, for a server that loads models on demand (router mode, started without `-m`), one of the names its `/v1/models` lists; router mode rejects a request with no model. Instead of setting it in `setup()`, run `:StrapsProvider`, pick `llamacpp`, then run `:StrapsModel` to pick from the server's `/v1/models`. Requests to `llama-server` are never gzip-compressed, because it rejects compressed bodies with HTTP 415.

A global `:StrapsModel` pick is saved per provider in `~/.config/straps/model_<provider>` and applies to every Neovim on its next request. A model key set in `setup()` (`model`, `openai_model`, `llamacpp_model`) wins over the saved pick. These keys default to `nil`, so code that reads `require("straps").config.model` gets `nil` unless `setup()` set it; call `require("straps.provider").resolve_model(provider, bufnr, config)` for the model a request uses.

Straps sends the whole conversation, and the key if one is set, in plain text when `llamacpp_base_url` starts with `http://`. Anyone on the network path between Neovim and a remote server can read both and can alter the response, including the tool calls the model requests. For a server on another host, put it behind TLS or reach it through an SSH tunnel to `127.0.0.1`.

The server needs no key unless it runs with `--api-key`. In that case, store the key with `:StrapsLogin llamacpp` or export it; straps sends it as `Authorization: Bearer`:

```sh
export LLAMACPP_API_KEY=...
```

Straps falls back to `$LLAMA_API_KEY`, the variable `llama-server` itself reads for `--api-key`, so one variable can serve both.

To verify the setup, run `:checkhealth straps`. The API key section reads `straps: API key (llamacpp)` and names `llamacpp_base_url`, and the model section reads `llamacpp model: <id>  @ <url>`.


## Install

With lazy.nvim:

```lua
{
  "ducharmemp/straps",
  config = function()
    require("straps").setup()
  end,
}
```

Run `:checkhealth straps` after installation.

## Terminal attention

The ratchet appears first in the right-aligned group of the stock Neovim statusline in Straps session windows. It holds still during a run and tightens once after a successful run. Custom statuslines can include `%{v:lua.require'straps.ui'.ratchet_status()}`.

On Neovim 0.12 or later, Straps sends OSC 7501 status reports by default. Supporting terminals and multiplexers, including Zellij, can show working, done, blocked, and error states. Set `terminal_status = false` in `setup()` to disable reporting and clear Straps' existing statuses.

Active sessions have distinct task IDs, which Straps clears when their runs finish. A pane-level report shows blocked while any prompt waits, using the newest wait's kind, or working while any session runs. After all work ends, the latest completed run determines the pane status: done for success, idle for cancellation, or error for other endings. Earlier failures cannot override active work or a later success. Completed outcomes remain in the Straps transcripts; Zellij does not retain separate completed task records.

A permission request reports blocked from the moment it is listed in the corner float or displayed until it is decided or cancelled; a question prompt reports blocked while displayed. API key entry and logout confirmation use temporary task IDs. Closing a standalone prompt recomputes the pane status. Reports contain no conversation content, credentials, error details, or progress percentages. Unloading a session buffer (`:bdelete`, `:bwipeout`, or `:bunload`) removes its task and outcome from the pane calculation. Hiding or renaming a loaded session preserves its task ID. Unloading does not cancel a running agent; later callbacks cannot republish the cleared task. Disabling reports or exiting Neovim clears the active task IDs and pane report. Straps owns the pane-level OSC 7501 record while reporting; other reporters in the same pane can replace that record. Clearing the pane report also clears every named OSC 7501 task in that pane, including tasks from other reporters.

Neovim before 0.12 sends no reports. Headless instances have no terminal recipient. Neovim broadcasts reports to every attached UI advertising `stdout_tty`; Straps cannot select one terminal. Browser authorization intervals, project-trust dialogs, and descendant-stop confirmations do not report blocked. Replacement permission/question implementations must manage their own waiting state; Straps does not infer waiting from tool names or progress hooks.

## Start a session

Session windows show a model/status winbar. Ordinary session windows restore the previous local value when you leave them. Straps preserves the global winbar and user replacements; set `session_winbar = false` to hide model and status.

Set `session_dock = true` in `require('straps').setup()` to open sessions in a shallow, full-width bottom split. The option defaults to `false`. The dock shows the editable transcript. Drag the separator or use `:resize` from the dock to see more history; shrinking the window keeps your draft. Placement modifiers such as `:vertical Straps` override the dock.

The dock's winbar keeps the conversation name visible when you return to the source, including with `session_winbar = false`. It shows the filename, after the title when you set one, before the waiting label.

The session winbar shows `◆ waiting` when a permission request needs a decision, even while you read earlier turns. While a file edit is pending it reads `◆ waiting — Permission pending (gy / :StrapsInspect / :StrapsPermission)`, and the dock's winbar reads `◆ waiting — Permission pending (gy / :StrapsPermission)` for any other pending confirmation or consent.

1. Run `:Straps`.
2. Type a request in the session buffer.
3. Press `<CR>` in normal mode to send it.
4. Continue editing while the agent works. Press `<CR>` during a run to steer it.
5. When the corner float lists a permission request, press `gy` in the session to review it (see Permission requests below).

In the draft, `<C-x><C-o>` after `@` completes file paths, and after `@#` it completes workspace symbols from the attached language servers as `@path:line[:col]` (at most 200, waiting at most one second for slow servers).

The transcript is the session state. You can use normal Vim editing to revise history before the next request.

When output arrives while you are away from a transcript or at its composer, `── since you left ──` marks the first affected line. Return to the transcript to keep reading from your previous position, or run `:StrapsJumpUnread` to go to the divider. The divider stays until you move your cursor or scroll the top of a focused reading window past it. Set `render = false` to disable it.

Straps renders the transcript as a conversation and folds tool calls, harness notices, and agent messages by default. Switching buffers or splits configures transcript folds in each window while preserving existing windows' open and closed folds. Setting the transcript's filetype again, which resuming a loaded session and some editor tools do, keeps each window's open and closed folds and its foldlevel. A context rollover keeps each window's open or closed system prompt fold. Reloading the buffer and outline mode's origin window still reset folds to the window's foldlevel. A transcript opened with `:edit` or `:buffer` renders the same way. The underlying text remains visible with `:setlocal conceallevel=0`, which stays set when you switch windows, split, or show the session again; Reloading the buffer (`:edit!`, or `autoread` after another program writes the file) restores the rendered view.

If output arrives while you type in the draft or a picker, Straps refreshes its transcript folds when you leave Insert or Replace mode. The refresh keeps existing fold choices.

Closed tool folds show a muted chevron and tool name, then any status or count recorded on the result marker, then the target when known. A target too wide for the window loses its middle to `…`, and the fold drops it when the name, status and count leave no room. Failures use diagnostic error color. Straps does not infer status or counts from output text.
Open a tool fold with `zo` to see a muted left bracket beside its output. The bracket leaves prose and yanked text unchanged. Set `render = false` to turn it off with the rest of transcript rendering.

Each assistant turn that calls tools shows on its rule the number of calls, its seconds without the time spent waiting for you, and its output tokens when the provider reports them: `Cinch · 3 calls · 12s · 840 out`. A turn without tool calls, such as a run's final answer, shows none of these. The seconds and tokens stay for the current Neovim session; a reopened transcript shows the call count only.

### Transcript decorators

Plugin authors can call `local unsubscribe = require('straps.ui').add_decorator(spec)` to change role and draft headers or fold summaries. **Registration leaves `fn.render` in place.** Call `unsubscribe()` to remove the callbacks. Changes take effect on the next draw.

Supply `spec.header(info, chunks, handle)` or `spec.fold(info, chunks)`, or both. Return a nonempty list of `{text}` or `{text, highlight_group_name}` chunks, or `nil` to keep the previous chunks. Each callback receives copies in registration order. Errors and invalid returns leave the previous chunks intact.

`info` contains `buf`, zero-based `row`, block `kind` (`draft` for the draft), and `attrs`. Headers include `role` with `label`, `hl` and `bar`. Folds include the available `width` in columns. Call `handle:redraw()` outside callbacks to rerun the current decorators on the original chunks for one header. It returns `true` on success or `false` if the handle is stale, the call recurses or the update fails.

### Reading CSV and JSON sources

Extensions that draw data from a file call `require('straps.tabular').read(source)`. `source` holds `format` (`"csv"` or `"json"`), exactly one of `path` and `bufnr`, and optional 1-based inclusive `start_line` and `end_line` on a loaded buffer. A loaded buffer for `path` wins over the file on disk, unsaved edits included. A UTF-8 byte-order mark at the start of the text is dropped. The call returns `rows, origin, columns`, or `nil, reason`. `rows` are objects; CSV values stay strings, and JSON `null` arrives as `vim.NIL`, so test `v == nil or v == vim.NIL` for a missing value. `origin` names the file or buffer and line range with control characters escaped. `columns` lists CSV headers in order, or JSON row keys in first-seen order; it is not escaped and can hold control characters or an empty string, so check a name with `column_name` before you draw it.

A row number in a refusal counts data rows from 1, after the header, the same way the extensions that read through this module count them. The refusals include a file that is not regular or cannot be opened, more than 1 MiB or 10,000 data rows, a NUL byte, CSV with an empty or duplicate header or a ragged row, malformed CSV quoting or line endings, JSON that is not an array of objects, repeats a key or holds a raw control character in a string, and a source with no data rows. Control characters in a refusal reason are escaped like `origin`. `MAX_BYTES` and `MAX_ROWS` hold the two limits. `validate(source)` checks the source fields without reading and returns `true`, or `nil, reason`. `column_name(v)` returns `true` for a non-empty string without control characters. `number(value, is_csv)` returns a finite number or `nil`, parsing decimal text when `is_csv` is true. straps-chartifier, straps-diagrams and straps-tables use this module.

### Permission requests

A permission request from a run does not take focus. Straps lists every pending request, from any session, in the corner float at the top right of the current tab: `◆ allow <tool> <target> · <session>` for a confirmation, or `◆ consent <tool> · expires in Nm · <session>` for contextual consent (`◆ consent <tool> · queued · expires in Nm · <session>` while it waits behind another consent). `<session>` is the transcript filename, or `<title> (<filename>)` when you set a title with `:StrapsRename`; the rows skip titles the renamer generates. A row too wide for the screen shortens the request in the middle to no less than half the row (at least 20 cells), then shortens the title, then drops it, and last shortens the filename. The float cannot receive focus and stays out of `<C-w>w`. It moves one row down when it would cover the winbar of a top-row window it overlaps. The session waiting on the request shows a `◆ waiting: allow <tool> <target> · gy review` line above its draft, with a long request shortened in the middle to fit the window (`◆ gy review` in a window too narrow for the suffix), or `◆ waiting: consent <tool> · expires in Nm · gy review` for consent.

Press `gy` in a session buffer, or run `:StrapsPermission` from any window, to review a request. Straps picks the session's own request, then one from a subagent of that session, then the oldest. The review float shows the call, and its footer lists the choices with their letters. For a file edit it shows the grant directories, the file path, and the proposed diff against the file as it is when you open the review (inside a batch, against the earlier calls' result), then the call's fields. The diff appears only when the window you review from has the directory the call runs in and the edit changes the file; otherwise the float shows the grant directories and the fields. Control characters show as `^X` text. When the call has more rows than the float, the footer starts with `<n> of <m> rows shown, scroll`; scroll before you decide. A review from another tab moves the float to the current tab. Press a letter to decide: `y` allows once and `n` denies. For a file edit, `d` allows edits in its directory, `p` in its project, and `a` all edits. For another tool, `a` always allows that tool, and an edit-category tool adds `l` for all edits. Press `i` on a file edit to open the same diff in a split beside the window you came from; the review float closes and the request stays pending, so read the diff and press `gy` again to decide. `<Tab>` and `<S-Tab>` move to the next or previous request, `<CR>` does nothing, and `q` or `<Esc>` closes the float with the request still pending. Pressing `gy` again in the float re-resolves from the session you came from. A delete or a definition offers only `y` and `n`. Contextual consent opens its own split on review: there `y` allows once, `s` (when offered) approves the amended boundary it displays, which needs a fresh assessment before the call can run, and `q`, `<Esc>` or closing the split rejects. Unlike the review float, closing the consent split decides the request, and a rejected decision family stays denied until a fresh review (`:StrapsAuthorization! {id}`, with the id from the denial text) reopens it. Use `:StrapsStop` to cancel a waiting run.

Set `permission_review = "modal"` to restore the blocking dialog: each confirmation prompts with `confirm()`, and contextual consent opens its split, as the request arrives, unless a visible session dock or a session-buffer file edit defers it. A request made outside a run (a direct `registry.call("hook.confirm", ...)`) always prompts at once.

In both modes, a custom `hook.confirm` controls its own display. Inside a run, a custom hook can list and defer its request by calling `require("straps.dock").confirm(ctx, present, spec)`, with `spec` optional; in `"modal"` mode it defers only while the session dock is visible; without `spec` the row reads `allow (custom hook.confirm)` and review calls `present`. `:help straps-permission-review` describes `spec`; a custom hook that passes no `grants` and `fields` gets its `preview` shown as given.

When the default confirmation hook is waiting on `write_file`, `edit_file`, or `patch_file`, run `:StrapsInspect` from the transcript to open the proposed unified diff. The adjoining split leaves focus and the cursor in the transcript. Closing the split leaves approval pending.

### Claim evidence

When the assistant attaches a specific original tool-result quote to a claim, the session winbar shows `↳ gE evidence` while the cursor is on the claim. Press `gE` to open any enclosing fold and jump to the quote in the transcript. Press `Ctrl-O` to return to the claim. The reply contains no citation numbers, appended excerpts, or footnotes.

Straps omits links without an explicit declaration and a unique text match. A link identifies the tool output the model cited; it does not certify that the output supports the claim. Links are local to the loaded buffer and do not survive reopening or forking it. Replaced or edited source text can invalidate a link.

### From the shell

Start Neovim in a working session:

```sh
printf 'context for the task' | nvim - +'Straps! edit,exec -- fix the failing test'
```

`edit,exec` grants the session permission to edit files and run shell commands. `:Straps` and `:StrapsAuto` accept and complete the same categories: `edit`, `delete`, `exec`, `lua`, `net`, `spawn` and `agent_tool`. The `:StrapsAuto` picker offers the same choices. `all` grants every session category. `read` needs no grant. No grant covers `define`.

`agent_tool` covers `message_app`, `ask_app`, changes by `transcript_excise` and calls to global tools an agent defines. Listing transcript blocks uses `read`. `spawn` does not accept `agent_tool` as a category in `allow`.

The text after `--` is the request; piped stdin is appended to it. `!` sends the request at once. Each part is optional: `nvim +Straps` opens an empty session in the startup window. A plugin manager that loads straps on first use of the `Straps` command misses the piped text; load it at startup for the stdin form. See `:help :Straps`.

OpenAI and Codex can reuse encrypted reasoning across user turns in the same loaded session. Straps keeps the items in memory while their conversation history and destination still match. Retained items have no size limit; unload the session buffer to release them. Saved transcripts and forks contain no private reasoning. Anthropic thinking replay remains limited to tool calls within a user turn. Image submissions, contextual mode, and context-managed requests omit private reasoning history.

OpenAI and Codex can mark a progress update as `commentary` and a final message as `final_answer`. Straps preserves these labels in the editable transcript and sends them back with their messages after reopening a session. During a run, a completed response containing only commentary can request another step within the turn limit. Opening a saved session does not restart it.

## Malleable tooling

The registry contains four entry types:

- `tool.*` gives the agent a callable capability.
- `hook.*` changes behavior at defined points.
- `fn.*` implements providers, prompts, rendering, and other core behavior.
- `skill.*` stores reusable knowledge that loads when needed.

Ten skills ship built in. The trigger column is each skill's registered doc line, which the agent reads:

| Skill | Load trigger |
|---|---|
| `skill.showing_user` | Before building a hand-off view for the user (findings, diffs, reports, live UI). |
| `skill.multiplayer` | When another agent is running in this Neovim (the run-start notice or the agents tool says so), or after an edit fails with 'modified by another agent'. |
| `skill.self_extension` | Before defining or redefining a hook, before writing code that reacts to straps' User autocmds, or before writing anything that persists past this session. |
| `skill.managing_context` | When a side investigation ends, when the transcript starts from a predecessor session's handoff, or when you need exact tool output from earlier in a long session. |
| `skill.choosing_edit_tools` | Before an edit that edit_file and write_file do not fit (several hunks, a partial revert, moving, renaming or deleting a file, the same text in many files), or before reading one syntax node whose name you do not know. |
| `skill.guards` | When the user asks to block, forbid or always refuse a kind of tool call or command. |
| `skill.writing_skills` | Before defining a skill.* entry or writing a SKILL.md file. |
| `skill.inspecting_editor` | Before using eval_lua to read editor state, or when the answer depends on editor state the context tool does not report: registers, marks, the jumplist, the quickfix list, :messages, or where an option or mapping was set. |
| `skill.editing_neovim_config` | Before editing a file under stdpath("config") or the user's init.lua, or when the user's Neovim configuration raises an error at startup. |
| `skill.running_checks` | Before the first build, test, lint or typecheck run in a session, when run_quickfix reports no entries for a nonzero exit, or before concluding from diagnostics or a write result that the code has no errors. |

Straps also finds Agent Skills on disk, in `SKILL.md` directories under these roots: `straps/skills` in each runtimepath directory, so a Neovim plugin can ship skills; `~/.agents/skills`; `~/.claude/skills`; `stdpath("config")/straps/skills`; and `.agents/skills` or `.claude/skills` in the working directory and its ancestors, stopping below `$HOME` when the working directory is inside it. `:help straps-skill-files` gives the precedence rules. Their names and descriptions appear under `# Skills` in the system prompt and the `skill` tool's listing without file paths. Load them by name through the `skill` tool.

Use `:StrapsRegistry` to browse entries. Use `:StrapsEdit {name}` to edit one as Lua. Writing that buffer redefines the entry immediately. Use `:StrapsPromote {name}` to keep a tool or skill the agent defined in this session for every later session in the project.

**If you define a tool in Lua, give `registry.define` exactly one permission field.** Add `capability = "edit"` for a tool that edits files, for example. Use a core category or a custom category that `fn.capability()` lists in the target scope. For calls whose permissions depend on their arguments, use `capability_resolver` instead. See `:help straps-tool-permissions` for the four resolver names. Update existing plugin and `.straps.lua` tool definitions that omit both fields.

An agent cannot choose either field through `registry_define`. Straps assigns `lua` to session tools, including tools it restores on resume, and `agent_tool` to global tools the agent defines. Replacing a tool does not preserve its permissions. For example, a session replacement for `edit_file` uses `lua`, so directory grants for `edit` do not cover it.

The `lua` grant covers valid session tool, hook and function definitions and calls to those tools, including later revisions. Session skill definitions use `read` even though they change the session registry. To keep a session tool or skill in future sessions, run `:StrapsPromote {name}`; ask the agent to write a hook or fn to `.straps.lua`.

Direct global definitions, malformed or unclassified definition requests, and definitions of `hook.confirm`, `fn.capability`, `fn.readonly_policy`, `tool.registry_define`, `hook.guard`, and `hook.guard.*` use `define` and require confirmation. `registry_define` has no blanket “Always this tool” approval or tool-name grant bypass; invoking its session shadow also remains `define`. Approved Lua runs with Neovim process privileges. A `lua`-enabled restricted child may use ordinary session extensions, and a readonly child may define session skills; bare `allow={"registry_define"}` is denied. Contextual dispatch retains ancestor ceiling checks and definition identities. Combined manual approval for defining and using an extension is deferred.

To let a session tool run alongside other reads, set `read = true` on its definition and use `ctx.await` when it waits. Omit `write` or set it to `false`. A tool with `write = true` keeps the batch serial, even if it also reads. Custom tools without flags stay serial. These flags affect scheduling; they grant no permission to define or call a tool.

### Capture and pipe tool output

Use `capture` to run a command, read a file through its live buffer (unsaved edits included), or call a tool once and reuse its output. Supply exactly one of `command`, `buffer`, or `tool`. For a tool source, pass its arguments in `args`. A successful command capture returns `handle`, `exit: 0`, `stdout_bytes`, and `stderr_bytes`; a buffer capture returns `content_bytes` and a tool capture `result_bytes`. The bytes stay in session memory; the capture result contains only the receipt.

Use `pipe` to send output to a tool named by `to`. Supply a capture handle as `from` (`capture:N` selects the first of stdout, content and result that the capture holds; `capture:N/stderr` selects stderr), or supply a live file `buffer` or a source `command`. With `field`, `pipe` assigns the selected bytes to that top-level sink argument and takes the remaining sink arguments from `args`. Without `field`, the bytes must be a JSON object that supplies the whole sink argument object; omit `args`. To run a shell transform on bytes from `from` or `buffer`, add `command` to that pipe call. The transform reads those bytes on stdin and supplies its stdout to the sink. `pipe` validates the sink arguments against the sink's input schema and refuses a schema keyword it cannot check in the parts of the schema the arguments reach. The receipt carries no source bytes; a sink that writes its input into a transcript, such as `transcript_excise`, `send_message`, `spawn` or `fork`, puts the bytes there.

**Each stage keeps its own permission checks.** Commands pass the gate as `bash` with any stdin bytes in a `stdin` field, buffers as `read_file`, and sinks and tool sources as themselves, with guards applied. `capture` and `pipe` reach only the tools the session is offered: a subagent's `tools` list, the spawn depth limit and the hidden `ask_user` apply. `hook.after_tool` does not run on pipeline stages, so presentation hooks never change captured bytes. After-guards see a command's raw stdout and stderr separately and a buffer's raw content, not the formatted results of direct `bash` and `read_file` calls. `command` and `buffer` refuse when the session resolves a redefined `bash` or `read_file`, because pipeline runs its own process and buffer reader. Permission to capture output does not authorize the transform or the sink, and the pipeline is unavailable on contextual authorization routes. When a sink confirmation would clip its arguments, or a confirmed command reads bytes on stdin, the full input opens in a split while the confirmation waits. A nonzero command exit skips the sink and keeps no capture unless `allow_failure = true`. Straps does not retry a failed or uncertain execution. A pipe receipt with `delivered: true` means the sink returned; it does not certify semantic success. Its `result` is `pipe:N/result`, holding the sink's own result, or null when that result does not fit the limits. A failed stage keeps its diagnostics in a `pipe:N` handle instead of the transcript. A session holds one `pipe:N` handle at a time; the next pipe result or diagnostic replaces it.

Handles are private to the current live session. Straps limits each capture to 16 MiB including stderr and each session to 64 MiB and 32 handles. In-flight captures reserve byte capacity against the session limit. Straps rejects over-limit output instead of truncating it. `capture { release = "<handle>" }` or `release = "all"` frees memory.

### Persistent entries

Straps loads personal entries from:

```text
$XDG_CONFIG_HOME/nvim/straps/init.lua
```

This file is part of your Neovim configuration. Straps trusts and executes it without a prompt.

Straps then finds the nearest `.straps.lua` above the working directory. It asks for confirmation before it executes new or changed content. Trust is tied to the file's content hash. Project entries load after personal entries, so they can override them.

Both files contain Lua and run with your Neovim process's privileges. Review them before execution.

A personal entries file saved with `registry.dump()` pins the entry sources it had when dumped, defaults included. After upgrading straps, keep only the entries you changed and delete the dumped defaults; dumping again from a session that loaded the file writes the old sources back.

## Commands

| Command | Purpose |
| --- | --- |
| `:Straps[!] [{cats}] [-- {instruction}]` | Open a new session. `{cats}` pre-grants permission categories (`edit,exec`, `all`), `-- {instruction}` seeds the request, `!` sends it. |
| `:StrapsAsk[!] [text]` | Quote the given Ex line range (`:[range]StrapsAsk`; default: the current line) under a `path:first-last` header in a fenced block, with `text` after it, for the current or sole visible session, else the most recently focused session, else a new session. An existing session gets it in its draft; a new session starts with it as its request. `!` sends. Split modifiers such as `:vertical` place a new window. In contextual mode the quote is data and `text` is the instruction, so the request reads `text`, a blank line, then the quote: an existing session must be idle with no unsent request, `text` is required, and the request submits at once. |
| `:StrapsAttachImage {path}` | Read a PNG file and approve one submission of the trailing user block. |
| `:StrapsSend` | Submit the draft. Queue it as steering during a run, or start a turn when idle. |
| `:StrapsSendNow` | Stop the active run and submit the draft as the next turn after it ends. Does not undo tools that ran. |
| `:StrapsSteer [text]` | Without text, move to the composer. With text, queue it for the active run or add it to the trailing user block if idle. |
| `:StrapsJumpUnread` | Jump to the first unread line in a transcript reading window. Leaves the divider in place until you move past it. |
| `:StrapsStop` | Stop the active run. |
| `:StrapsPermission` | Review a pending permission request: the current or sole visible session's, then a subagent's, then the oldest. Works from any window. |
| `:StrapsInspect` | Open the pending edit diff from its transcript without deciding. |
| `:StrapsAuto [off\|all\|{cats}]` | With no argument, choose category grants in a Snacks multi-select picker, or report grants without Snacks. Tab toggles; Enter applies the selection; Esc cancels. Explicit categories (or `all`) add grants; `off` clears category grants. |
| `:StrapsContinue [instruction]` | Continue a stopped run. |
| `:StrapsAdopt [text]` | In contextual mode, review and adopt exact task text and standing instructions. Without text, use the trailing request or retained events. |
| `:StrapsAuthorization[!] {id}` | In contextual mode, inspect a session decision; `!` requests a fresh authorization review. |
| `:StrapsTaskReset` | In contextual mode, invalidate the current authorization task and pending decisions. |
| `:StrapsCompact` | Shrink old tool blocks in the current transcript. |
| `:StrapsContextPreview[!] [summary]` | Preview context reduction in the configured mode. `!` permits bounded summary generation; `summary` requires configured summary mode. Context management must be enabled. |
| `:StrapsContextApply` | Apply the exact prepared context preview after checking current transcript and request inputs. |
| `:StrapsContextPin` | Protect transcript blocks intersecting the given Ex line range (`:[range]StrapsContextPin`). |
| `:StrapsContextUnpin` | Clear every context pin in the session. |
| `:StrapsResume[!] [session]` | Resume a saved session. `!` opens a picker. A transcript that was not modified stays unmodified after the draft line is added. |
| `:StrapsRename [title]` | Give the current session a durable title for the resume picker, the permission rows and the dock winbar. |
| `:StrapsSearch {pattern}` | Search every saved transcript and load the matches into the quickfix list. |
| `:StrapsOutline` | Open or close an outline reading tab for the current transcript. |
| `:StrapsAgents` | Open the agent dashboard: session trees, status, details, and management actions. |
| `:StrapsEgg firefly` | Play a firefly animation in the current session’s upper-right corner. |
| `:StrapsEgg exoskeleton` | Play a fitting animation in the current session’s upper-right corner without resizing the window. |
| `:StrapsProvider` | Choose Anthropic, OpenAI or llama.cpp. In a session buffer or from another buffer with exactly one visible session in the tab, the choice affects that session. Elsewhere, it persists globally and applies to new sessions; a session keeps the provider and model of its first successful request, including after a restart. |
| `:StrapsModel` | Choose a model for the active provider. In a session buffer or from another buffer with exactly one visible session in the tab, the choice affects that session and is kept after a restart. Elsewhere, it persists per provider and applies to new sessions; a model set in `setup()` wins over it. |
| `:StrapsEffort` | Choose the extended-thinking effort for the resolved session, or globally when no session resolves. |
| `:StrapsLogin [provider [key]]` | Store a key for a provider (default: the current one); straps prompts for it. For OpenAI, `:StrapsLogin openai` signs in with ChatGPT, `:StrapsLogin openai codex` signs in the way the Codex CLI does (straps receives the browser's redirect on port 1455 to finish either; when the page after sign-in fails to load or belongs to another program, run `:StrapsLogin openai <url>` with that page's URL), and `:StrapsLogin openai key` stores an API key. |
| `:StrapsLogout [provider]` | Delete a provider's stored key; for OpenAI also the ChatGPT and Codex logins and a pending login. Without a provider it asks first. |
| `:StrapsRegistry` | List registry entries. |
| `:StrapsEdit {name}` | Edit and redefine a registry entry. |
| `:StrapsPromote[!] {name}` | Append the current session's own tool or skill to `.straps.lua` after you review it, and trust the new content. `!` appends to `stdpath("config")/straps/init.lua`. |
| `:StrapsEval` | Execute the current buffer as Lua. |
| `:StrapsHelp [tag]` | Open the reference documentation. |

Commands that act on a session (`:StrapsSend`, `:StrapsSendNow`, `:StrapsSteer`, `:StrapsStop`, `:StrapsContinue`, `:StrapsCompact`, `:StrapsRename`, `:StrapsAuto`) also work from another window when exactly one session is visible in the tab. The model, effort and provider pickers use that session too; with no visible session or multiple visible sessions, they change global defaults. `:StrapsResume`, `:StrapsEdit`, `:StrapsRegistry` and `:StrapsAgents` accept window modifiers (`:vertical StrapsRegistry`).

In a session buffer (or any `*.straps` file), normal-mode `<CR>` sends or steers and `<S-CR>` stops and sends. Use `:StrapsSendNow` if your terminal does not distinguish Shift-Enter. `gf` opens the `path:line` reference under the cursor, `]]` and `[[` move between conversation turns, `][` and `[]` move to the last text line of the next or previous turn, before its tool calls, and `gO` lists the turns in the location list. `gy` reviews the pending permission request (see Permission requests above), and `g?` lists the session keys and the `:Straps*` commands, grouped by task, in a float. Contextual-authorization and context-management commands appear only while those features are enabled.

Run `:StrapsOutline` from a transcript to open a reading tab showing the same buffer. Earlier turns fold under numbered first lines of their prompts. Use `zo` on a heading to reveal its prompt, response and tool output in place. The latest turn and any draft stay open. New turns stay unfolded until you reopen the reader. Run `:StrapsOutline` again or use `:close` to return to the prior view.

Edit below the `you · draft` header at the end of the transcript whether a run is active or idle. The muted `draft` label is display-only. Streaming writes above the composer. The draft stays out of requests until submitted. If you delete the separator line, Straps keeps the remaining text in the draft and restores the separator when you reopen the composer, when Straps writes to the transcript, or when you save the whole buffer with `:write`. Shift-Enter captures the text at the keypress; edits made while waiting for the run to stop stay in the composer.

## Automatic transcript rollover

**Straps keeps the full transcript at its original path and continues in a new `.straps` file when a file-backed session approaches the model's input limit.** Before a request, Straps checks estimated input against 80% of the usable input allowance for the active route and model. If the allowance is unknown, Straps skips the check. Rollover needs no setup and has no threshold option.

Straps defers rollover while the composer holds an unsubmitted draft and the ordinary request still fits. If it no longer fits, submit or clear the draft before continuing. Rollover needs a recorded original human submission; Straps stops rather than guessing who wrote a message in an older transcript. Each summary request covers the whole transcript without tools and can incur provider charges. If the summary fails, Straps stops without switching files.

If you steer the agent or a subagent sends a notice during summarization, Straps discards the stale summary and retries with the new messages. Straps stops instead if the saved transcript changed or the composer contains a new draft. Each turn allows three retries without repeating completed tool calls. A fourth interruption stops the run and leaves the new messages queued.

The same buffer and run continue in the successor. It contains the original system text, a link to the predecessor, the first and latest submitted human messages (once for a single submission), an assistant summary of actions, results and open work, and a cue to continue. Follow the predecessor link for exact tool output or wording.

### Manual compaction and existing archives

`:StrapsCompact` still calls `fn.compact` to edit the current transcript. The optional `:StrapsContextPreview` and `:StrapsContextApply` commands also operate on the current transcript. Their `context_management` settings control legacy archive operations; they do not change the rollover threshold. See `:help straps-context-management`.

The `context_retrieve` read tool lists an authorized archive's sources and child IDs when called with `{id}`. Add `source_index` to retrieve original text; `offset` is 1-based and `limit` counts entries for listing or bytes for text. Pages expose `next_offset`. The tool caps listings at 100 entries and text at 16384 bytes, then reduces both to the continuation allowance. Only one page is permitted until a successful continuation consumes the protected result. Originals expose exact roles, allowlisted tool attributes (`name`, `id`, `is_error`), and source block coordinates when recorded, and are labeled untrusted evidence. Tool identity strings are limited to 256 bytes each; oversized metadata refuses retrieval rather than truncating identity. Unrelated archive attributes are omitted. Metadata and evidence labels count toward the byte allowance. Listings paginate sources before child IDs. Pasting a receipt ID grants no access.

Successful retrieval results carry `context_pending = true` in their transcript tool-result attributes. The loop captures the final continuation request and clears only unchanged captured results after a complete, noncancelled `end_turn` or `tool_use` response. Provider errors and incomplete responses retain protection. Reopening or copying a transcript reconstructs protection from those attributes; pending results remain protected when context management is disabled and during manual compaction or excision. Editing away the attribute releases protection without proving consumption. Pending markers confer no archive access or instruction authority.

Archives and trusted retrieval grants persist under `.context-archive` in the session directory. Retain the original session path: copying a receipt does not transfer its grant. If a retrieval transaction reports an uncertain write, preserve both live and disk versions before reconciling them and reopening the transcript.

The standalone `tests/context_quality_eval.lua` runner evaluates the legacy archive preview/apply workflow, not rollover. Use `--self-test` or `--dry-run --output NEW_DIRECTORY` for offline checks. Live evaluation requires `STRAPS_CONTEXT_QUALITY_LIVE=1`, `--live --runfile EXPLICIT.lua --output NEW_DIRECTORY`, and permission to spend provider tokens. Use only synthetic fixtures and trusted runfiles without secrets; artifacts contain requests, responses and transcripts. Failed attempts can incur charges without returning usage.

## Contextual authorization

Contextual authorization is experimental and disabled by default. Enable it through an explicit `require("straps_classifier").setup({ contextual = { enabled = true, ... } })` configuration after core setup and before opening sessions. See the classifier README for the actual disclosure, route, limits, synthesis-defect threshold, and authorization-threshold fields. Restart to change mode. Contextual setup bypasses only the legacy classifier chain; ordinary confirmation, other guards, and child readonly/allow ceilings remain in force. Auto grants do not establish task authority.

Core keeps private human instruction events outside the editable transcript. Trusted submission, steering, and bound question answers revise authority before work queues run. Standing-file snapshots and private prompt construction receipts bind adoption to the displayed sources and stored system prompt. Transcript edits, pasted roles, notices, summaries, and copied conversations do not grant permission. Legacy/resumed sessions, piped data, and copied fork prompts require human adoption; adoption can regenerate the prompt. Continue without text retains the task; new text revises it. Stop cancels the run without resetting the task or clearing rejected-family suppression. Question answers record selected-option identity or free-text origin; typing an option label remains free text.

Use `:StrapsAdopt [text]` to review and adopt task text and standing instructions. `:StrapsTaskReset` invalidates the task and pending decisions without deleting conversation. Inspect a known decision with `:StrapsAuthorization {id}`; append `!` to request a fresh review. Exact-call consent binds arguments, tool definition, task revisions, and target assumptions and is consumed once at execution. Rejected decision families stay suppressed until human reopening. Reopening uses a fresh gate and cannot retry an unknown execution outcome. Execution-started receipts retain metadata only; retained denied decisions support exact-call inspection and fresh reopening. Child delegation is an explicit validated subset; copied prompts and archive references confer no authority. In contextual mode, generic human `:StrapsFork`/`fn.fork` calls are unavailable because they lack a trusted exact invocation. An agent `fork` without delegation creates an inactive copy that requires human adoption before starting. Explicit fork delegation is rejected because the copied prompt has no valid private construction receipt.

An adopted session can remain pending without a synthesized task specification. Automatic authorization stays denied when disclosure, synthesis, assessment, or integration is unavailable. Human reopening can approve the displayed exact call despite that unavailability or displayed classifier objections. The approval does not synthesize or activate a task. Independent guards, ordinary confirmation, readonly/allow ceilings, fresh call and target checks, and consumption once at execution still apply.

Missing disclosure, failed synthesis/assessment, or unavailable integration denies automatic authorization as unassessed. Denials do not automatically become repeated consent dialogs. The current bootstrap marks call inputs and observed evidence with unknown sensitivity; validation refuses them even if an allowed-class map names `unknown`. Production per-call provider assessment remains blocked pending an approved sensitivity/disclosure policy and implementation. There is no blanket guarantee that arbitrary content contains no secrets.

Contextual ceilings trust private classification of exact shipped definition identities. Public `capability` metadata and replacement `fn.capability` entries do not grant trusted categories to custom tools; exact-definition assessment and independent ceilings remain required.

Target revalidation cannot eliminate post-check filesystem races or enforce shell/executable behavior. Same-process Lua is no operating-system boundary. The contextual adapter supports the default OpenAI route with API-key or existing OAuth credentials; other providers, custom routes, and Codex remain unavailable. Provider disclosure, numeric calibration and acceptance, default enablement, and locked-core compatibility remain parked. Offline tests do not establish completed integration or live calibration. See `:help straps-contextual-authorization`.

## Agent dashboard

**`:StrapsAgents` keeps loaded agents in a parent/child tree, including children whose runs have finished.** Native folds collapse trees and the saved-transcript archive. Titles and tasks fit the dashboard window, with metadata omitted before titles in narrow splits. Refresh retains selection, scroll position, and folds; highlights use your colorscheme's linked groups.

Press `p` for a read-only detail split, or `P` to toggle follow-selection. Details show the assigned task, model, context, parent, status, and a bounded assistant-text preview. The preview searches the last 256 transcript lines and shows up to 12 assistant-text lines; open the transcript for older or longer text. `<CR>` opens the transcript; `<C-o>` returns to the dashboard. Use native window splits before `<CR>` when you want both views.

Send a targeted message with `i`; messaging an idle agent does not start it. Gated agents may use `send_message` with a grant to reach their parent, their own children, or immediate siblings sharing a valid session parent. Sending `to="parent"` needs no grant. Readonly agents may watch any agent with `watch_agent`, including with automatic wakes, and remove their own watches with `unwatch_agent`. Use `g<CR>` to start or continue, `x` to stop, `r` to rename its durable title, and `R` to force a summary rescan. `<F1>` opens the full key reference. Native search, Visual mode, and window commands remain available.

## Session events

Each session buffer carries `b:straps_status` ("running" or "idle"). `b:straps_run_reason` records the last observed run ending and clears when a new run starts. The loop fires the `User` autocmds `StrapsRunStart`, `StrapsRunEnd` and `StrapsStatusChanged` for every run it admits, so a statusline or bufferline can show when an agent finishes; a run ended by a transaction fault fires no idle `StrapsStatusChanged` and no `StrapsRunEnd`. `StrapsBlocked` and `StrapsUnblocked` fire when a session starts and stops waiting on you for a permission, consent or question answer, `StrapsSessionClosed` fires after a session buffer is unloaded or wiped, and `StrapsFanout` reports each `fanout` entry's progress. `require('straps.ui').agents_status()` returns `🤖 <n>` for running top-level sessions with `+<n>` for running subagents and ` ◆<n>` for running sessions that wait for you (`🤖 2+1 ◆1`). See `:help straps-events` for the `data` fields and an example.

## Security

Straps is not a sandbox. Approved commands, Lua, file changes, and trusted registry files run with your user privileges.

Every tool call enters the registry gate. Restricted-child permissions run before the guard chain and again before execution; for a gated child, `hook.confirm` applies the same `registry.child_permission` check, replaces the stock prompt with its result, and still runs a custom confirmation veto. The `spawn:gated` marker survives every `clear_grants` prefix until session disposal. Install guards in `stdpath("config")/straps/init.lua`; the agent cannot modify the frozen chain (`:help straps-guards`). No guard ships by default.

Ordinary gates bind the session, cancellation function, original context, working directory, tool definition, and resolution scope. Nested calls inherit a private per-coroutine binding throughout the gate and tool body. A nested coroutine, including `coroutine.wrap`, can inherit an unambiguous in-flight binding matching the active session; conflicting bindings or supplied context mismatches reject the call. Direct `registry.call("tool.*")` calls do not add ordinary manual confirmation. Trusted context-free calls remain available outside gated scopes. Arbitrary Lua manipulation of `set_active_scope` and independent asynchronous escapes remain deferred; these checks do not sandbox approved Lua or shell commands.

Batches of selected read-only tools can overlap. The run continues when the last tool reports completion or the user stops the run. Results appear in the original call order.

After saving a file, Straps asks attached language servers that support pull diagnostics for errors and warnings. The requests share one `after_write_diagnostics_ms` deadline (800 ms by default). Push-only servers and external linters can still update Neovim's diagnostics without delaying the write result. Set `after_write_diagnostics = false` to turn off the requests.

Subprocesses the tools `bash`, `run_in_terminal`, `run_quickfix`, `grep` and `fetch_url` start share one semaphore across every session in the Neovim, default 2 × CPU count (`max_subprocesses`), halved while the load average exceeds 2 × CPU count, so N sessions together do not start N times one session's processes. The limit, the counter and the admission mechanism are each a redefinable `fn` (`:help straps-subprocesses`). Outside the gate: the provider's `curl` and `gzip`, and whatever a gated command starts on its own (`xargs -P`, `parallel`, `for … & done`).

Provider subprocesses receive authentication through mode-600 temporary header files, removed on process exit, cancellation, or spawn failure. Their arguments contain no authentication header values, and their environments exclude `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `LLAMACPP_API_KEY`, and `LLAMA_API_KEY`. Curl's default config is disabled. These measures do not protect against root, processes with the same user's file access, process-memory inspection, or abrupt Neovim termination leaving temporary files.

Providers receive API credentials and full conversation payloads. Session transcripts persist under Neovim's data directory and can contain prompts, source code, and tool output.

Read [SECURITY.md](SECURITY.md) before you use custom endpoints or trust project configuration.

## Reference

The complete reference lives in `:help straps`:

- `:help straps-commands`
- `:help straps-config`
- `:help straps-session`
- `:help straps-registry`
- `:help straps-tools`
- `:help straps-hooks` (including `hook.on_file_result` for file results after output guards)
- `:help straps-skills`
- `:help straps-subagents`
- `:help straps-auto`
- `:help straps-health`

Read [DESIGN.md](DESIGN.md) for the architecture and invariants. Read [CONTRIBUTING.md](CONTRIBUTING.md) to work on straps itself.
