# Straps

Straps runs a coding agent inside Neovim; the session is an editable buffer, and you or the agent can redefine any tool.

The agent works in the editor you already use. It reads and edits files through Neovim buffers and undo history, navigates code through LSP and tree-sitter, runs commands, and shows its results in quickfix lists, splits and diffs. Edit an earlier message or tool result in the session, and the next request sends the edited text.

Ask the agent to inspect a local PNG, JPEG or static WebP with `view_image`, or run `:StrapsAddImage ./screen.png` before submitting a prompt. Straps saves a private snapshot for file sessions and sends active images to the selected model on later requests. Run `:StrapsImages` to check the list. See `:help :StrapsAddImage` for provider limits and deletion.

![A Straps session with folded tool calls](https://raw.githubusercontent.com/ducharmemp/straps-eyecandy/main/doc/images/transcript.png)

The screenshot shows a session with folded tool calls. Its statusline buttons come from straps-eyecandy, which [straps-suite](https://github.com/ducharmemp/straps-suite) installs.

Try it without changing your configuration. `trynix` is a flake package that starts Neovim with Straps configured. The first command reads an Anthropic API key without showing it; type the key and press Enter.

```sh
read -rs ANTHROPIC_API_KEY && export ANTHROPIC_API_KEY
nix run github:ducharmemp/straps#trynix
```

To log in instead, skip the first command and run `:StrapsLogin` inside Neovim. Then run `:Straps`.

Straps sends the full session transcript to your provider on every request. API providers also receive your key or login token. Claude Code uses its own login. Approved `fetch_url` calls and shell commands reach the hosts the agent names. With a ChatGPT or Codex login, login and token refresh contact `auth.openai.com`, and a Codex login's requests go to `chatgpt.com`. Usage charges may apply. [Data and privacy](#data-and-privacy) gives the details.

## Why Straps

- **Edit, save and resume the session.** Change its history with ordinary Vim commands, save it, search it, and resume it later.
- **Tools use the editor.** Edits respect unsaved buffers and go through undo. The agent reads diagnostics, definitions and references through LSP and tree-sitter.
- **Tools, hooks and providers are redefinable.** Tools, hooks (functions Straps calls at fixed points such as after a file write), providers and core functions are named entries in a registry that you can change while Neovim runs. You or the agent can inspect and replace any of them, and keep the result in your configuration.
- **You approve what runs.** Permission requests wait in a small floating window in the editor's corner without taking focus. Review each one, or grant whole categories such as `edit` or `exec` to a session.
- **Agents delegate and message each other.** An agent can delegate to subagents, message other agents, and watch their runs, all inside one Neovim. To resume a script after an interruption, use `workflow`. Straps saves each step's result and asks before repeating a step that can write. See `:help straps-workflow`.

## Requirements

- Neovim 0.11 or newer
- `curl` on `PATH` for HTTP providers. Claude Code requires POSIX with `python3` and `claude` on `PATH`.
- An Anthropic or OpenAI API key, a ChatGPT subscription, a llama.cpp `llama-server` or a Claude Code login (experimental)
- Optional: ripgrep, which the search tool uses instead of `grep`
- Optional: a C compiler to build the Straps tree-sitter parser (straps-render.nvim and straps-eyecandy require the parser)
- Optional: Nix with flakes enabled, for `trynix` and the Nixvim module

Codex model discovery sends the pinned `client_version=1.180.0`. Straps does not update this version automatically.

## Install

To install Straps with nineteen extensions, use [straps-suite](https://github.com/ducharmemp/straps-suite). To install Straps alone with lazy.nvim:

```lua
{
  'ducharmemp/straps',
  lazy = false,
  build = 'mkdir -p parser && cc -shared -fPIC -O2 -I tree-sitter-straps/src tree-sitter-straps/src/parser.c -o parser/straps.so',
  config = function()
    require('straps').setup()
  end,
}
```

With vim.pack (requires Neovim 0.12):

```lua
vim.pack.add({ 'https://github.com/ducharmemp/straps' })
require('straps').setup()
```

With Nixvim, add the input `inputs.straps.url = "github:ducharmemp/straps";` and import the module:

```nix
{
  imports = [ inputs.straps.nixvimModules.default ];
  plugins.straps.enable = true;
}
```

Run `:checkhealth straps` to verify the install. `:help straps-config` lists every option and `:help straps-parser` covers the parser build.

### Tree-sitter parser

The optional parser adds Markdown highlighting inside transcripts, and JSON highlighting when a `json` parser is also installed. straps-render.nvim and straps-eyecandy require it. The Nix package includes the parser. With lazy.nvim, the spec's `build` line builds it at install and after each update. Without a C compiler, remove the `build` line; Straps then runs without the parser.

With vim.pack, a manual install, or a lazy.nvim spec without the `build` line, build the parser yourself:

1. Print the Straps plugin directory with `:echo stdpath('data') .. '/lazy/straps'` (lazy.nvim) or `:echo globpath(&packpath, 'pack/*/*/straps')` (vim.pack or a manual install).
2. Run these commands in that directory:

   ```sh
   mkdir -p parser
   cc -shared -fPIC -O2 -I tree-sitter-straps/src tree-sitter-straps/src/parser.c -o parser/straps.so
   ```

3. Restart Neovim and run `:checkhealth straps`, which reports the parser as available.
4. Repeat steps 2 and 3 after each Straps update, because the grammar can change.

## Quick start

1. Set a key: run `:StrapsLogin anthropic`, or, before you start Neovim, run `read -rs ANTHROPIC_API_KEY && export ANTHROPIC_API_KEY`, type the key and press Enter. `read -rs` does not show the key or save it in shell history.
2. Run `:Straps`. A session buffer opens with the cursor in the composer, the draft area at the end of the buffer.
3. Type a request and press `<CR>` in Normal mode to send it. The agent answers below, under `Cinch`, the name Straps gives the agent.
4. Keep editing while the agent works. To steer a run, type in the composer and press `<CR>`; the agent receives the text with its next request to the provider.
5. When the floating window in the corner lists a permission request, press `gy` in the session to review it.

Press `g?` in a session to list its keys and commands.

Start Neovim in a working session from the shell:

```sh
printf 'context for the task' | nvim - +'Straps! edit,exec -- fix the failing test'
```

`edit,exec` lets the session edit files and run shell commands without asking. The text after `--` is the request. Straps appends piped stdin to it. `!` sends the request at once. See `:help :Straps`.

## Providers

- **Anthropic:** `:StrapsLogin anthropic` stores a key, or set `ANTHROPIC_API_KEY`.
- **OpenAI:** `:StrapsLogin openai key` stores an API key, `:StrapsLogin openai` signs in with a ChatGPT subscription, and `:StrapsLogin openai codex` signs in the way the Codex CLI does.
- **llama.cpp:** set `provider = "llamacpp"` and `llamacpp_model` in `setup()`.
- **Claude Code (experimental):** the Nixvim module, `trynix` and the development shell include Python 3 and the unfree Claude Code package from `github:numtide/llm-agents.nix`. For other POSIX installs, put `python3` and `claude` on `PATH`. Run `:terminal claude auth login` to sign in to claude.ai. Check `:terminal claude auth status`, then set `provider = "claudecode"` in `setup()`. The default model is `claude-sonnet-4-6`. See `:help straps-claudecode` for the limits on interactive sessions and the CLI's use of your account.

Switch with `:StrapsProvider` and `:StrapsModel`. `:help straps-providers` covers keys, logins, base URLs and llama.cpp.

## Data and privacy

**The session transcript that Straps sends to your provider on every request includes the file contents and command output that tools return.** A ChatGPT or Codex login draws on that ChatGPT account's quota. Transcripts persist on disk, by default under `stdpath("data")/straps/sessions`. `:help straps-privacy` lists every recipient and every file Straps writes.

## Extensions

Straps runs without extensions. [straps-suite](https://github.com/ducharmemp/straps-suite) installs Straps and nineteen extensions and sets them up from one options table:

| Extension | What it does |
| --- | --- |
| [straps-divergent](https://github.com/ducharmemp/straps-divergent) | Fork a session into a new one that keeps the full transcript, from `:StrapsFork` or the agent's `fork` tool. |
| [straps-org](https://github.com/ducharmemp/straps-org) | Edit Org files and shared notebooks, for you and the agent; headings can be tasks that agents work on. It also runs without Straps. |
| [straps-exoskeleton](https://github.com/ducharmemp/straps-exoskeleton) | Open shared Org-format notebooks that you and the agent both edit, for questions, code changes and evidence. Requires straps-org. |
| [straps-chartifier](https://github.com/ducharmemp/straps-chartifier) | The agent draws numeric results as text charts in a split beside the transcript. |
| [straps-diagrams](https://github.com/ducharmemp/straps-diagrams) | The agent draws flow and sequence diagrams as text; press `gf` on a node to open the file it references. |
| [straps-tables](https://github.com/ducharmemp/straps-tables) | The agent shows results as sortable, filterable tables and foldable trees; `gf` opens referenced files. |
| [straps-buff](https://github.com/ducharmemp/straps-buff) | The agent opens and operates web pages in a Chromium or Chrome browser through buff.nvim. |
| [straps-kagi](https://github.com/ducharmemp/straps-kagi) | The agent searches the web and reads pages through your Kagi account. |
| [straps-renamer](https://github.com/ducharmemp/straps-renamer) | A model titles your sessions, so the resume picker and agent dashboard show what each one is about. |
| [straps-messaging](https://github.com/ducharmemp/straps-messaging) | Send and receive encrypted messages with the Android app through your relay; with `session_sync` on, you read sessions, answer questions and approve or deny permission requests on the phone; with `inbound_sessions` on, the phone can message open sessions, top-level sessions only when `session_sync` is off. straps-suite turns both on. |
| [straps-management](https://github.com/ducharmemp/straps-management) | Checks GitHub for newer commits of Straps and the extensions it knows about, and tells you which to update. |
| [straps-render.nvim](https://github.com/ducharmemp/straps-render.nvim) | Shows headings, bold text, tables and code blocks as formatted Markdown in transcripts, without changing the text you edit. |
| [straps-eyecandy](https://github.com/ducharmemp/straps-eyecandy) | Adds a home screen, menus, statusline buttons and mouse support, so you need less Vim knowledge to use Straps. |
| [straps-everything](https://github.com/ducharmemp/straps-everything) | Opens a remote collection, such as a repository's GitHub issues, as a text buffer; `:w` lists the commands and runs them after you approve. |
| [straps-precedent](https://github.com/ducharmemp/straps-precedent) | The agent finds project conventions, compares implementations and cites exceptions with source locations. |
| [straps-brief](https://github.com/ducharmemp/straps-brief) | The agent prepares a child task from selected transcript excerpts and shows a preview to inspect before `spawn`; it starts no child. |
| [straps-recipes](https://github.com/ducharmemp/straps-recipes) | Adds a note asking the agent to propose a project tool or skill when it uses the same sequence of three different search or read tools across runs. |
| [straps-related](https://github.com/ducharmemp/straps-related) | Lists, under each file the agent reads, the files it read or saved together with that file in earlier turns; optional semantic search finds project files by description. |
| [straps-classifier](https://github.com/ducharmemp/straps-classifier) | Rates agent tool calls with TypeSafe before they run and blocks the ones it rates dangerous; an opt-in mode asks you instead and can add Anthropic or OpenAI as judges (straps-suite turns it on). |

## Extending Straps

Define a tool in `stdpath("config")/straps/init.lua` or a project's `.straps.lua`, and the agent can call it on its next request:

```lua
require("straps.registry").define{
  name = "tool.list_buffers",
  kind = "tool",
  capability = "read",
  doc = "List the names of the loaded buffers.",
  input_schema = { type = "object", properties = {} },
  source = [==[
return function(input, ctx)
  local names = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) then
      table.insert(names, vim.api.nvim_buf_get_name(b))
    end
  end
  return table.concat(names, "\n")
end
]==],
}
```

Give each tool exactly one permission field. `capability` names the permission category the call asks for, such as `read` or `edit`. `capability_resolver` names a rule that picks the category from the call's arguments. Browse entries with `:StrapsRegistry`, edit one as Lua with `:StrapsEdit {name}`, and keep a tool the agent defined in a session with `:StrapsPromote {name}`. See `:help straps-registry`, `:help straps-tool-permissions` and `:help straps-skills`.

## Key commands

| Command | Purpose |
| --- | --- |
| `:Straps` | Open a new session. |
| `:StrapsResume[!]` | Resume the latest saved session, or pick one with `!`. |
| `:StrapsStop` | Stop the active run. |
| `:StrapsPermission` | Review a pending permission request from any window. |
| `:StrapsProvider` | Choose Anthropic, OpenAI, llama.cpp or Claude Code. |
| `:StrapsModel` | Choose a model for the active provider. |
| `:StrapsAgents` | Open the agent dashboard. |
| `:StrapsHelp` | Open the reference documentation. |

`:help straps-commands` lists every command, grouped by task.

## Security

Straps is not a sandbox. Approved commands, Lua, file changes and trusted registry files run with your user privileges. A project's `.straps.lua` runs only after you trust its content. Read [SECURITY.md](SECURITY.md) before you use custom endpoints or trust project configuration.

## Documentation

- `:help straps` is the reference manual, organized by task.
- `:checkhealth straps` checks the install, keys, parser and registry.
- [DESIGN.md](DESIGN.md) describes the architecture and invariants.
- [ROADMAP.md](ROADMAP.md) lists ideas that are not built yet. [DESIGN.md](DESIGN.md)'s "Decision records" section holds the shelved and rejected ideas.

## Development

Read [CONTRIBUTING.md](CONTRIBUTING.md) to work on Straps itself.

## License

MIT. See [LICENSE](LICENSE).
