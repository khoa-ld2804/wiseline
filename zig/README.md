# wiseline — Zig build

IDE-style shell autocomplete in **pure Zig** — the Zig build of
[wiseline](../README.md), same corpus, shell scripts, flags and config as the
Go build at the repo root. Faster and leaner; the Go build is the stable
default. No Node, no C, no runtime.

## Status

**Alpha 15** (`v0.1.0-alpha.15`) — the popup shows the argument's description (e.g. "Branch, file, tag or commit to switch to") when the suggestions carry none, as the Go build does. Alpha 14: same Zig code as alpha 13, released with the Go build's `wis init pwsh` fix. Alpha 13: the popup's list starts at the cursor, its description narrows to fit beside it, a dark grey fill sets it off the screen and the typed part of each suggestion is highlighted; the installers ask which shells to wire. Alpha 12: on Windows the popup shows with the echo of the key that opened it (~17 ms, was 77), and a session commits ~7 MB instead of ~54. Alpha 11: the popup no longer flashes as you type and stays at the word being completed; the description sits left of the list behind one divider; on Windows, Git Bash gets branch and file suggestions and switching windows no longer closes the popup. Alpha 10: your scrollback survives start and exit; on Windows, bash completion survives scrolling. Alpha 9: the popup restores exactly what it covered and Up stays shell history. Alpha 8: generators run on Windows too (Job Object per run, so a timeout kills the whole tree). Alpha 7 merged this port into the wiseline repo; the posix session loop now runs on **Zig 0.17 `std.Io` async** (`Io.Select` over async reads + wake pipe; zero polling ticks). On top of alpha.5's **generator layer**: script /
template / glob / project-file generators with the token-context memo
(`aws --profile`, filepaths/folders, git branches, npm scripts, cargo
workspace…), and keystroke→ghost is now **~1 ms** (self-wakeup pipe; was
8 ms waiting out the poll tick). On top of alpha.4's Windows ConPTY
session port: the interactive wrapped session works on Linux (posix PTY,
smoke-verified live; 73 tests) and the Windows ConPTY loop is ported and
cross-compile-verified — runtime verification on real Windows boxes is
the remaining step.

| Capability | State |
|---|---|
| 1470 embedded Fig specs (WISC corpus: per-spec zlib blobs + binary records) | working — 1.8 ms / 2.6 MB cold `complete` |
| Tokenizer (upstream 4-state machine, 63-case parity suite) | parity-tested |
| Resolver (3-transition loop, persistent options, load_spec) | working |
| Suggestion engine (static) | parity with the Go binary on all probes; placeholder names (`--flag=ARG`) and node script extensions match Microsoft inshellisense |
| **Generators & templates** (script shell/argv, filepaths/folders/history/help, glob, file_exists_then, project files, post-processors, token memo) | **working** — byte-identical lists vs Go alpha.6 on aws profiles / git branches / npm / cargo / filepaths probes |
| `complete '<line>' [--cwd DIR] [--shell SHELL] [--text]`, `specs list`, `--version` CLI | working |
| posix platform layer (forkpty/raw/SIGWINCH) | e2e-tested on Linux |
| **Interactive wrapped session** (`start --shell bash\|zsh\|fish`) | **working on posix** — vt tracker + renderer + `std.Io` async loop (`Io.Select`, `Io.Threaded`; Uring backend doesn't compile in std 0.17.1), 74 tests + live ghost-render smoke, keystroke→ghost ~1 ms |
| **Windows ConPTY session** (`start --shell pwsh\|cmd\|bash`) | ported per `WINDOWS-PLAN.md` — ConPTY reader-thread loop, console VT+UTF-8 setup with restore, cmd.exe prompt markers via `PROMPT`; cross-compile-verified, runtime verification on Windows boxes in progress |

Prebuilt binaries (`wiseline-zig_*` assets, linux/windows/macos, hermetic
container builds): [releases](https://github.com/khoa-ld2804/wiseline/releases).

## Install

The repo installer with `--impl zig` (details in the [root README](../README.md#install)):

```sh
curl -fsSL https://raw.githubusercontent.com/khoa-ld2804/wiseline/main/scripts/install.sh | sh -s -- --impl zig
```

```powershell
powershell -ExecutionPolicy Bypass -c "$env:WIS_IMPL='zig'; irm https://raw.githubusercontent.com/khoa-ld2804/wiseline/main/scripts/install.ps1 | iex"
```

On Windows `--shell pwsh` needs PowerShell 7 (`pwsh.exe`); Windows
PowerShell 5.1 is not wrapped (the Go build wraps it).

## Build & run

```sh
cd zig
zig build -Drelease=true
./zig-out/bin/wis complete 'git ch' --text   # → eckout
./zig-out/bin/wis complete 'git ch'          # → checkout (top suggestion)
./zig-out/bin/wis specs list --plain
zig build test                               # 93 tests; gen tests need sh
```

The corpus (`../internal/spec/corpus/wisc.bin`) and the shell-integration
scripts (`../internal/session/scripts/`) are shared with the Go build:
`build.zig` copies them into a generated `assets` module.

Corpus refresh (from the repo root; build-time only, runtime stays Node-free):

```sh
# re-crawl kubectl helm gh docker podman + aws from the pinned official
# releases in corpus/tools.json (sha256-checked, sandboxed: no network,
# no credentials) into corpus/native/
sh scripts/crawl-native.sh
# rebuild internal/spec/corpus/wisc.bin = shipped corpus + corpus/native merges
ZIG=~/.local/lib/zig-0.17.1/zig sh scripts/update-corpus.sh
# FROM=withfig re-extracts from withfig/autocomplete source instead
# (Node/npm; not at parity yet — see the script header)
```

Requires Zig 0.17.1 (zls 0.17.0 pairs with it). Clean release build on the
reference box: ~20 s with a warm Zig global cache (~83 s with a fresh cache);
cached rebuild 0.02 s. See `src/BENCH.md` for the 200-command differential
numbers and method.

## Benchmarks

Windows, 1000 cold `complete` queries: Zig 20.8 ms / 5.7 MB median vs Go
31.5 ms / 12.7 MB, identical lists — full table in the
[root README](../README.md#benchmarks-linux-x86_64-go-127); method, Linux
numbers and the corpus design story in `src/BENCH.md`.

## Layout

```
src/spec/     model · wisc (compact corpus, encoder+decoder co-located) · parser · resolver · filter
src/suggest.zig   offline engine (first-word, subcommand/option/arg, ranking)
src/platform/ posix forkpty backend + Windows ConPTY backend, comptime-dispatched
src/BENCH.md  cross-language measurements — the corpus design dominates; decompose before blaming the language
```

## Why a second language

The Go implementation is the reference; this port is the systems-learning
exercise: hand-rolled termios/PTY handling, C-ABI interop, comptime platform
dispatch, explicit allocators, and a hand-decoded binary corpus format over
the same spec data. Parity is verified against the Go binary, not against
vibes.

## Credits

See the [root README](../README.md#credits).

## License

MIT — see [`LICENSE`](../LICENSE).
