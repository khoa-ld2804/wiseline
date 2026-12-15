# wiseline

IDE-style shell autocomplete — a single Go binary, zero Node.js runtime.

```
$ git ch█eckout        ← grey ghost text — press → to accept
```

wiseline is a 1-1 behavioral reimplementation of
[inshellisense](https://github.com/microsoft/inshellisense) built on the same
Fig completion-spec corpus (~1470 command specs), without the Node/V8
runtime: a PTY wrapper around your real shell, an OSC-6973 shell-integration
protocol for prompt tracking, and a headless vt100 parser that always knows
what is on your command line.

## Status

**Alpha 6** (`v0.1.0-alpha.6`) — see `docs/STAGES.md`.

| Capability | State |
|---|---|
| Wrapped `bash` / `zsh` / `fish` sessions (Linux/macOS), `pwsh` / `cmd` / Git Bash (Windows) | working (bash e2e-tested; Windows runtime verification in progress) |
| Ghost text (→ / End / Ctrl-E accept) | working |
| Popup + description pane, icons, active-row highlight | working |
| 1470 embedded Fig specs (WISC corpus: per-spec zlib blobs + binary records) | working |
| Subcommand / option / arg completion, quoting on accept | working |
| Generators (git branches, cargo, rustup, aws profiles, …), filepaths/folders/history templates | working |
| Usage-ranked history (count × recency) | working |
| Windows ConPTY session (`--shell pwsh\|cmd\|bash`, `v0.1.0-alpha.4+`) | compile-verified static PE32+; runtime verification on Windows boxes in progress |
| npm/zoxide/docker curated generators | stage 4 |

Prebuilt binaries (linux/darwin/windows, hermetic container builds):
[releases](https://github.com/khoa-ld2804/wiseline/releases).

## Install

**Linux / macOS — one command.** Downloads the right binary from the latest
release, verifies its checksum, installs it to `~/.local/bin/wis`, and wires
every shell installed on the machine (bash / zsh / fish) so new terminals
wrap themselves automatically:

```sh
curl -fsSL https://raw.githubusercontent.com/khoa-ld2804/wiseline/main/scripts/install.sh | sh
```

Flags: `--version X`, `--bin-dir DIR`, `--no-init` (install only, no rc edits),
`--replace-inshellisense` (comments out inshellisense's `is -s ...` hook with
a backup — only one wrapper can own a shell). Env: `WIS_VERSION`, `WIS_BIN_DIR`.

**Windows (PowerShell).** Installs `wis.exe` to `%LOCALAPPDATA%\Programs\wis`,
adds it to your user PATH, wires PowerShell 7 / Windows PowerShell 5.1
profiles, and Git Bash if present:

```powershell
powershell -ExecutionPolicy Bypass -c "irm https://raw.githubusercontent.com/khoa-ld2804/wiseline/main/scripts/install.ps1 | iex"
```

Flags: `-Version X`, `-BinDir DIR`, `-NoInit`, `-ReplaceInshellisense`.

**Manual / from source:**

```sh
go build -ldflags "-s -w" -o ~/.local/bin/wis ./cmd/wis
wis start --shell bash        # wrap a shell now
wis init bash --install-rc    # auto-wrap every interactive bash
wis init pwsh --install-rc    # auto-wrap every PowerShell window (Windows)
```

Clean build time on the reference box: 3.2 s (`GOCACHE` fresh), 0.12 s
cached. Any binary is a static, self-contained file — grab one from
[releases](https://github.com/khoa-ld2804/wiseline/releases) if you prefer
doing it by hand. See `docs/BENCH.md` for the 200-command differential.

## CLI

```
wis start [--shell bash|zsh|fish|pwsh|cmd] [--ui ghost|popup|hybrid]
wis init <shell> [--install-rc]                     # bash zsh fish pwsh (cmd: no rc — use `wis start --shell cmd`)
wis complete '<line>' [--text] [--cwd DIR]      # offline query (JSON or ghost tail)
wis specs list [--plain]
wis doctor
```

## Configuration

`~/.config/wiseline/rc.toml`:

```toml
ui                = "hybrid"    # "ghost" | "popup" | "hybrid"
max_suggestions   = 5
use_nerd_font     = false
active_suggestion_background_color = "#7D56F4"

[bindings]
next_suggestion     = { key = "down" }
previous_suggestion = { key = "up" }
accept_suggestion   = { key = "tab" }
dismiss_suggestions = { key = "escape" }
```

## Architecture

```
user TTY ──keys──▶ wis session (raw mode)
                    │  key decode · echo prediction gate
                    ├─ unconsumed bytes ──▶ PTY ──▶ real bash/zsh/fish
                    ├─ PTY output ── OSC-6973 scan ──▶ vt100 tracker ──▶ ANSI passthrough
                    └─ suggestion engine (background goroutine)
                          spec registry: WISC corpus, per-spec zlib blobs + binary records, lazy
                          generators: argv exec with timeout, memoized per token
                          history: shell files + ~/.local/share/wiseline/usage.jsonl
                                ▼
                    renderer: grey ghost after cursor, boxed popup + description pane
```

See `docs/DESIGN.md` for the full picture and `docs/LEARN.md` for the
annotated tour of the code (KEY comments mark every load-bearing decision).

## Benchmarks (Linux x86_64, Go 1.27)

Memory column measured with `/usr/bin/time -v` (one-shot peak) and
`/proc/<pid>/status` (live session); upstream and rs numbers are from
their READMEs, so treat cross-machine comparisons as approximate.
The **wiseline-zig** column is the Zig 0.17 port of this architecture
(same corpus, same query) — see its `src/BENCH.md` for the method.

| Metric | wiseline (Go) | wiseline-zig | inshellisense (Node) | inshellisense-rs |
|---|---|---|---|---|
| `complete 'git ch'` one-shot | **3.4 ms med, 6.1 MB peak** (WISC corpus) | **1.8 ms med, 2.6 MB peak** (WISC, ReleaseFast) | ~624 ms, ~75 MB | ~20 ms, ~22 MB |
| `--version` startup | 0.86 ms | **0.12 ms** | ~103 ms, ~69 MB | ~1.5 ms, ~2.6 MB |
| Live wrapped session (`start --shell bash`) | ~10–12 MB RSS, prompt in 0.08 s, keystroke→ghost ~2 ms | **~3–4 MB RSS**, prompt in 0.08 s, keystroke→ghost ~9 ms | ~75 MB | ~21 MB peak |
| Binary | 11.6 MB (WISC corpus embedded, stripped) | 14.6 MB | — | 6.2 MB |
| Keystroke → render | deterministic, no GC pauses under load | deterministic | V8 GC jitter | < 1 ms |

Both repos ship the same WISC corpus (one zlib blob per spec + binary
records — see `docs/BENCH.md` here and `../wiseline-zig/src/BENCH.md`):
decompressing exactly the spec a query needs killed the 8 MiB
zstd-frame window that used to dominate both runtimes (23.9/22.2 ms
before). Figures above: idle machine, median of 21 interleaved cold
runs (2026-12-15); a busy-machine batch earlier the same day read
5.7 vs 3.6 ms — the ratio holds, the absolute numbers scale with
load. Per-spec decode cost is identical in both languages; the only
measurable gap left is the Go runtime's own baseline (~0.9 ms
startup, ~3.5 MB floor).

Live session memory measured via `/proc/<pid>/status` (VmRSS) of the
wrapper process with bash running inside: steady RSS after the
engine settles, and after opening an `aws` popup (~400 service
suggestions): Go 10.4 → 11.7 MB, Zig 2.9 → 4.2 MB.

### Windows 11 — 1000 cold `complete` queries (2026-12-15)

| Engine | median | p95 | peak memory | same list as Go |
|---|---:|---:|---:|---:|
| **wiseline-zig** | **20.8 ms** | **39.7 ms** | **5.7 MB** | 1000/1000 |
| wiseline (Go) | 31.5 ms | 66.4 ms | 12.7 MB | — |
| inshellisense-rs 0.1.0 | 50.5 ms | 79.9 ms | 22.1 MB | 921/1000 |
| inshellisense (Microsoft) 0.1.2 | 152.8 ms | 302.1 ms | 47.0 MB | 810/1000 |

Spawn included (Windows process creation alone is ~18–27 ms), 4 workers,
same box, same queries. Method and why the lists differ: `docs/BENCH.md`.

## Credits

Completion specs: [withfig/autocomplete](https://github.com/withfig/autocomplete)
(400+ contributors, MIT). The shipped corpus is inshellisense-rs's
extraction of those specs, plus curated generator patches aligned to
Microsoft's bundled specs (e.g. node's `mjs`/`js`/`cjs` script extensions)
and, for Cobra CLIs (kubectl, helm, gh, docker, podman), every subcommand and
flag the CLI itself reports via `__complete`. `tools/spec-extractor` in
wiseline-zig rebuilds from withfig source directly but is not at parity yet
(it drops generators whose postProcess is a JS closure). The extractor is
adapted from the MIT-licensed inshellisense-rs extractor (notice in
`tools/spec-extractor/`).
Behavioral reference: [inshellisense](https://github.com/microsoft/inshellisense)
(MIT). This project is not affiliated with Microsoft, Amazon, or Fig.
"IntelliSense" is a registered trademark of Microsoft Corporation.

## License

MIT — see `LICENSE`.
