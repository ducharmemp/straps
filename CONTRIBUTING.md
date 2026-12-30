# Contributing

Read [DESIGN.md](DESIGN.md) before you change behavior; it is the specification, and its three invariants at the top bind every change. [AGENTS.md](AGENTS.md) holds the instructions that Straps gives a coding agent working on this repository.

## Requirements

Use Neovim 0.11 or newer. Put `curl` on `PATH`. Ripgrep is optional.

The tests run under [busted](https://github.com/lunarmodules/busted) with the
[nlua](https://github.com/mfussenegger/nlua) interpreter, which runs each spec
inside a headless Neovim. Install both for Lua 5.1 (Neovim's LuaJIT ABI):

```sh
luarocks --lua-version 5.1 install busted
luarocks --lua-version 5.1 install nlua
```

With Nix, `nix develop` provides both.

## Tree-sitter parser

The tree-sitter spec builds its parser when a C compiler is available. CI requires the parser and JSON injection tests. To build the parser into your checkout, run from the repository root:

```sh
mkdir -p parser
cc -shared -fPIC -O2 -I tree-sitter-straps/src tree-sitter-straps/src/parser.c -o parser/straps.so
```

`.gitignore` lists `/parser/`, so Git and jj ignore the built `parser/straps.so`. The repository tracks the generated `tree-sitter-straps/src/parser.c`, so the build needs no tree-sitter CLI. `nix build .#tree-sitter-straps` builds the same parser with Nix.

## Run the tests

Run one focused spec while you work:

```sh
busted tests/provider_spec.lua </dev/null
```

Run every spec before you submit a change, one busted process per file. With busted on `PATH`:

```sh
bash -c 'fail=0; for spec in tests/*_spec.lua; do busted "$spec" </dev/null || fail=1; done; exit "$fail"'
```

With Nix:

```sh
nix develop --no-write-lock-file -c bash -c 'fail=0; for spec in tests/*_spec.lua; do busted "$spec" </dev/null || fail=1; done; exit "$fail"'
```

The command exits 0 when every spec passes and 1 when any spec fails; it runs every spec either way and leaves your shell open.

Redirect stdin from `/dev/null` as shown. With stdin attached to a socket, `tests/provider_spec.lua` ran for 20 minutes without finishing; with the redirect, it passed in 44 seconds. `tests/agent_ux_spec.lua` runs `helptags` on `doc/` and rewrites `doc/tags`. `.gitignore` lists `/doc/tags`, so the run leaves nothing to commit.

Each spec assumes a fresh Neovim (buffers, autocmds, `PATH`, the registry
singleton), so do not run them in one process. The root `.busted` selects
`nlua` and the `tests/` directory. A spec's `step(...)` blocks sequence fixture
code between `it` cases in document order; `--shuffle`, `--sort`, `--lazy` and
`--repeat` break that order and are unsupported.

With Nix, run:

```sh
nix flake check --no-write-lock-file
```

`nix flake check` reads the working-tree contents of the files Git tracks and leaves out files Git does not track, so a new spec runs only after Git tracks it.

The `tests-nightly` check runs the same tests on the Neovim nightly that `flake.lock` pins, on every system except `x86_64-darwin`. A weekly CI run uses the newest nightly.

### Context-quality evaluation

The standalone `tests/context_quality_eval.lua` runner evaluates the legacy archive preview and apply workflow (`:help straps-context-management`), not rollover. Use `--self-test` or `--dry-run --output NEW_DIRECTORY` for offline checks; offline modes do not measure model quality:

```sh
nvim --headless -u NONE -l tests/context_quality_eval.lua --self-test
```

Live evaluation requires `STRAPS_CONTEXT_QUALITY_LIVE=1`, `--live --runfile EXPLICIT.lua --output NEW_DIRECTORY`, and permission to spend provider tokens. Use only synthetic fixtures and trusted runfiles without secrets: the artifacts contain requests, responses and transcripts. Usage charges may apply to failed attempts, which return no usage figures.

## Benchmarks

The benchmark in `tests/bench/` reports tool calls that freeze the editor. It fails when a call breaks; a slow call fails it only in `enforce` mode (see below), because the speed of the CI machines varies. CI runs it after the checks with `nix build .#bench`. `nix flake check` does not run it.

It measures how long the editor takes to handle a keystroke. A driver Neovim starts the editor under test with `--embed`, attaches a UI, and sends `<F12>` every 2 ms while one tool call runs through a full turn (`loop.start` with a scripted `fn.provider`). A mapping records when each key was handled. A key's delay is the time from sending it to handling it; `gap` is the longest delay after the turn starts, which is the longest freeze. The driver keeps sending keys for 300 ms after the turn ends, so a render queued by the turn is measured. Every measurement runs in a fresh Neovim with its own `HOME` and XDG directories.

### Run it

Run one case, or every case. The arguments are case names from `tests/bench/cases.lua`:

```sh
nix develop --no-write-lock-file -c nvim --clean --headless -l tests/bench/run.lua grep
nix develop --no-write-lock-file -c nvim --clean --headless -l tests/bench/run.lua
```

The run prints one line per case (`ok`, `SLOW`, `FAIL` or `ERROR`) with `size=gap/slow` for each point, then a summary line, and exits 1 on a hard failure.

`nix build .#bench` runs the same benchmark in the Nix sandbox, as CI does. It measures when any tracked file has changed since the last build. On an unchanged tree it returns the cached result without measuring. Track a new file with Git first, because the build reads only files Git tracks. `--rebuild` does not help here: it fails when no earlier build exists and reports nondeterminism when one does, because the timings differ on every run.

Each variable takes effect only when set to the value shown:

| Variable | Effect |
|---|---|
| `STRAPS_BENCH_QUICK=1` | Runs each case once at size 1 and applies no timing rule, to check that every case runs. |
| `STRAPS_BENCH_TRACE=1` | Prints each key that took longer than 5 ms, relative to the moment the turn started. |
| `STRAPS_BENCH_REPORT=FILE` | Writes the per-case medians and failures to `FILE` as JSON. |
| `STRAPS_BENCH_PARSERS=DIR` | Adds `DIR` to the runtimepath of the editor under test. `nix develop` and `nix build .#bench` set it to the straps and JSON parsers, so a transcript renders through tree-sitter in both places. |
| `STRAPS_BENCH_INJECT=MS` | Busy-waits `MS * r * r` ms after each measured call. `r` is the point's size divided by `n` (or by `m` on the transcript axis), and `1 / max(n, m)` at size 1. With a large `MS`, every case fails its timing rules; use it to test the rules. Known-slow cases print their failures without failing the run. |
| `STRAPS_BENCH_SKIP_TOOL=1` | Calls a no-op tool in place of the case's tool. Every case except `noop`, `session_create`, `session_create_first` and `provider_stream` must then fail its result check; use it to test the checks. |

### Rules

The runner measures size 1, `n` and `4n`, three times each in alternating order, and compares medians:

| Rule | Fails when |
|---|---|
| `constant` class | `gap(4n) - gap(1) > 2 * max(0, gap(n) - gap(1)) + 10 ms` and `gap(4n)` exceeds 50 ms |
| `linear` class | the same with `4.5 * (4n - 1) / (4 * (n - 1))` in place of 2: linear cost grows by `(4n - 1) / (n - 1)` from size `n` to `4n`, so only worse-than-linear growth fails |
| Slow slices | the count of freezes over 50 ms at `4n` exceeds the count at `n` by more than 1 |
| Ceiling | `gap(4n)` exceeds 150 ms; a case with no `n` and no `m` runs at size 1 only and checks `gap(1)` |

A case with `m` also runs on a transcript of `m` and `4m` prior messages, with the `linear` class unless it sets `transcript_class`. A run whose editor does not go idle before the trigger, or which loses keys, is retried twice before it counts as a hard failure.

### Add a case

Every tool that `setup()` registers needs a case, or an entry in `exempt` in `cases.lua` that maps the tool name without its `tool.` prefix to a reason. The runner checks this only on a run with no case names. A case is a table passed to `case({...})`:

| Field | Meaning |
|---|---|
| `name` | Case name, used on the command line and in `known_slow.lua`. |
| `tool` | The tool the turn calls, without `tool.`. |
| `unit` | What `n` counts, in words. |
| `class` | `constant` (default) or `linear`, the growth allowed in `n`. |
| `n`, `m` | Input size and transcript size. Leave both out for a tool with no size. |
| `fixture(dir, size)` | Builds files in `dir`. It runs in the driver Neovim, once per size, and each run copies the result into its working directory. |
| `config` | Passed to `require("straps").setup()`. |
| `setup(env)` | Runs in the editor under test before the trigger. |
| `input(env)` | Returns the tool input. |
| `check(text, env)` | Returns `true`, or `false` and a reason. `text` is the tool result. The check must fail when the tool did no work; test that with `STRAPS_BENCH_SKIP_TOOL=1`. |
| `direct(env)` | Returns `true`, or `false` and a reason. Asserts on something timing cannot see at CI sizes, such as `read_file` reading more lines than it was asked for. |
| `slack`, `transcript_class` | Override the 10 ms slack and the transcript class. |
| `kind = "custom"`, `run(env, done)` | For work that is not one tool call. `run` does the work and calls `done(err)`; `check(env)` takes only `env`. |

`setup`, `input`, `check`, `direct` and `run` run in the editor under test, a different process from `fixture`, so they share no Lua state with it. `env` holds `dir` (the working directory), `n`, `m`, `buf` (the session buffer), `call(buf, tool, input)` (runs a setup turn and returns the result text), `root`, `state` and `restore_provider()`.

### Modes and known-slow cases

`tests/bench/mode` holds `report` or `enforce`. In `report` mode a timing failure prints and the run exits 0; in `enforce` mode it exits 1. A failing tool call, a denied call, a failed check or direct assertion, a missing case, or an unknown case name fails the run in both modes.

`tests/bench/known_slow.lua` lists cases, by case name, that are slow today, each with a reason. The run prints the reason and the case's rule failures as `(known-slow)` lines, and those failures do not fail the run. An entry may carry `stored` figures, `{ input = { n = { gap = MS, slow = COUNT }, ["4n"] = { ... } }, transcript = { ... } }`; a listed case with stored figures fails when it gets more than 25% slower than them. **No entry has stored figures yet, so a listed case can get slower by any amount without failing.** Take stored figures from CI logs, not from a local run. Once a listed case passes every rule with a 25% margin, the run reports the entry for removal, and in `enforce` mode that report fails the run.

## Changes

Behavior changes go in `doc/straps.txt` in the same change. Record the same change in `DESIGN.md`, the specification. Change `README.md` only when the change alters the pitch, the requirements, the install steps, the quick start, the headline features or a data disclosure; the README holds no full option reference, limits or edge cases. Add focused tests for new behavior and regressions.
