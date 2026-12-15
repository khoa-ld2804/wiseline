# wiseline-zig

IDE-style shell autocomplete in **pure Zig** — the stage-3 port of
[wiseline](https://github.com/khoa-ld2804/wiseline) (Go), itself a native
reimplementation of [inshellisense](https://github.com/microsoft/inshellisense)
over the Fig completion-spec corpus. No Node, no C, no runtime.

## Status

**Alpha 6** (`v0.1.0-alpha.6`) — the posix session loop now runs on **Zig 0.17 `std.Io` async** (`Io.Select` over async reads + wake pipe; zero polling ticks). On top of alpha.5's **generator layer**: script /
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

Prebuilt binaries (linux/windows/darwin, hermetic container builds):
[releases](https://github.com/khoa-ld2804/wiseline-zig/releases).

## Install

**Linux / macOS / Git Bash — one command.** Downloads the release asset for
your OS/CPU (Git Bash / MSYS2 gets `windows-amd64.exe`), verifies its SHA-256
checksum, installs `wis` to `~/.local/bin` (`%LOCALAPPDATA%\Programs\wis\wis.exe`
on Windows), adds that directory to PATH, and wires shells found (bash, zsh,
fish; Windows also PowerShell 7 and the Windows Terminal Command Prompt
profile through `install.ps1`):

```sh
curl -fsSL https://raw.githubusercontent.com/khoa-ld2804/wiseline-zig/main/scripts/install.sh | sh
```

Each wired rc gets a backed-up `# >>> wiseline >>> … # <<< wiseline <<<`
block that runs `WIS_WRAPPED=1 wis start --shell <shell>` only in interactive
terminals; `WIS_OFF=1` skips it. Flags: `--version X`, `--bin-dir DIR`,
`--wire`, `--no-wire`, `--uninstall`. Env: `WIS_VERSION`, `WIS_BIN_DIR`,
`WIS_NO_WIRE=1`, `WIS_UNINSTALL=1`.

Unwire later:

```sh
curl -fsSL https://raw.githubusercontent.com/khoa-ld2804/wiseline-zig/main/scripts/install.sh | sh -s -- --uninstall
```

**Windows (PowerShell).** Installs `wis.exe` to `%LOCALAPPDATA%\Programs\wis`,
adds it to your user PATH, and wires PowerShell 7, Git Bash, and the Windows
Terminal Command Prompt profile (never the cmd AutoRun key):

```powershell
powershell -ExecutionPolicy Bypass -c "irm https://raw.githubusercontent.com/khoa-ld2804/wiseline-zig/main/scripts/install.ps1 | iex"
```

Flags: `-Version X`, `-BinDir DIR`, `-Wire`, `-NoWire`, `-Uninstall`.
`--shell pwsh` requires PowerShell 7 (`pwsh.exe`); Windows PowerShell 5.1 is
not supported — use `--shell pwsh` when installed, or `--shell cmd` / Git Bash.
Prebuilt assets cover `linux-amd64`, `macos-amd64`, `macos-arm64`, and
`windows-amd64`.

## Build & run

```sh
zig build -Drelease=true
./zig-out/bin/wis complete 'git ch' --text   # → eckout
./zig-out/bin/wis complete 'git ch'          # → checkout (top suggestion)
./zig-out/bin/wis specs list --plain
zig build test                               # 93 tests; gen tests need sh
```

Corpus refresh (build-time only; runtime stays Node-free):

```sh
# re-crawl Cobra CLIs' real subcommands + flags (sandboxed: no network,
# no credentials) into corpus/native/<cli>.json
node tools/spec-extractor/crawl-cobra.mjs corpus/native kubectl helm gh docker podman
# rebuild src/spec/corpus/wisc.bin = shipped corpus + corpus/native merges
# (and sync ../wiseline/internal/spec/corpus/wisc.bin)
ZIG=~/.local/lib/zig-0.17.1/zig sh scripts/update-corpus.sh
# FROM=withfig re-extracts from withfig/autocomplete source instead
# (Node/npm; not at parity yet — see the script header)
```

Requires Zig 0.17.1 (zls 0.17.0 pairs with it). Clean release build on the
reference box: ~20 s with a warm Zig global cache (~83 s with a fresh cache);
cached rebuild 0.02 s. See `src/BENCH.md` for the 200-command differential
numbers and method.

## Benchmarks

**Windows 11 — 1000 cold `complete` queries (2026-12-15)**

| Engine | median | p95 | peak memory | same list as Go |
|---|---:|---:|---:|---:|
| **wiseline-zig** | **20.8 ms** | **39.7 ms** | **5.7 MB** | 1000/1000 |
| wiseline (Go) | 31.5 ms | 66.4 ms | 12.7 MB | — |
| inshellisense-rs 0.1.0 | 50.5 ms | 79.9 ms | 22.1 MB | 921/1000 |
| inshellisense (Microsoft) 0.1.2 | 152.8 ms | 302.1 ms | 47.0 MB | 810/1000 |

Spawn included (Windows process creation alone is ~18–27 ms), 4 workers,
same box, same queries. Method and why the lists differ: `src/BENCH.md`.

Linux numbers, the 200-command differential and the corpus design story
are in `src/BENCH.md`.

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

Completion specs: [withfig/autocomplete](https://github.com/withfig/autocomplete)
(400+ contributors, MIT). The shipped corpus is inshellisense-rs's
extraction of those specs, plus curated generator patches aligned to
Microsoft's bundled specs (e.g. node's `mjs`/`js`/`cjs` script extensions)
and, for Cobra CLIs (kubectl, helm, gh, docker, podman), every subcommand and
flag the CLI itself reports via `__complete`. `tools/spec-extractor`
rebuilds from withfig source directly but is not at parity yet
(it drops generators whose postProcess is a JS closure). The extractor is
adapted from the MIT-licensed inshellisense-rs extractor (notice in
`tools/spec-extractor/`).
Behavioral reference: [inshellisense](https://github.com/microsoft/inshellisense)
(MIT). Not affiliated with Microsoft, Amazon, or Fig. "IntelliSense" is a
trademark of Microsoft Corporation.

## License

MIT — see `LICENSE`.
