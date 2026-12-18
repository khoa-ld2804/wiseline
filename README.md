# wiseline

IDE-style shell autocomplete — a single native binary, zero Node.js runtime.

```
$ git ch█eckout        ← grey ghost text — press → to accept
```

![wis in Windows Terminal: type a few letters, pick with Tab or ↓, long commands from a few keystrokes](docs/demo.gif)

The full run, seekable (72 s): the one-line installer and its shell
checklist, then wis starting by itself in PowerShell and Git Bash. The
header shows each key's popup latency, CPU and memory.

https://github.com/user-attachments/assets/fc25d101-82a7-4903-8196-46174f6d0298

wiseline is a 1-1 behavioral reimplementation of
[inshellisense](https://github.com/microsoft/inshellisense) built on the same
Fig completion-spec corpus (~1470 command specs), without the Node/V8
runtime: a PTY wrapper around your real shell, an OSC-6973 shell-integration
protocol for prompt tracking, and a headless vt100 parser that always knows
what is on your command line.

## Two builds — pick one

Same corpus, same shell scripts, same flags and config; the installer takes
`--impl`:

| Build | Pick it when | Code |
|---|---|---|
| **Go** (default) | you want the **stable** one — longest-tested, every shell incl. Windows PowerShell 5.1 | repo root (`cmd/`, `internal/`) |
| **Zig** | you want it leaner (~3 vs ~7 MB in a live session on Windows, Task Manager) and faster on one-off queries (~21 vs ~32 ms), and can live with newer code; typing feels the same (~17 ms key → popup on both); PowerShell 7 only on Windows | [`zig/`](zig/README.md) |

## Status

**Alpha 15** (`v0.1.0-alpha.15`) — one repo, two builds; see `docs/STAGES.md`.

| Capability | State |
|---|---|
| Wrapped `bash` / `zsh` / `fish` sessions (Linux/macOS), `pwsh` / `cmd` / Git Bash (Windows) | working (bash e2e-tested; Windows checked in Windows Terminal and the classic console with bash, cmd and PowerShell) |
| Ghost text (→ / End / Ctrl-E accept) | working |
| Popup + description pane (always left of the list, one shared divider), spec-defined icons, active-row highlight | working |
| 1470 embedded Fig specs (WISC corpus: per-spec zlib blobs + binary records) | working |
| Subcommand / option / arg completion, quoting on accept | working |
| Generators (git branches, cargo, rustup, aws profiles, …), filepaths/folders/history templates | working |
| Usage-ranked history (count × recency) | working |
| Windows ConPTY session (`--shell pwsh\|cmd\|bash`, `v0.1.0-alpha.4+`) | working |
| npm/zoxide/docker curated generators | stage 4 |

Prebuilt binaries for both builds (linux/macos/windows, hermetic container
builds): [releases](https://github.com/khoa-ld2804/wiseline/releases).

## Install

**Linux / macOS — one command.** Downloads the right binary from the latest
release, verifies its checksum, installs it to `~/.local/bin/wis`, then asks
which shells (bash / zsh / fish / pwsh 7) should start wis automatically, in
the same keyboard checklist as on Windows:

```sh
curl -fsSL https://raw.githubusercontent.com/khoa-ld2804/wiseline/main/scripts/install.sh | sh                # Go (stable)
curl -fsSL https://raw.githubusercontent.com/khoa-ld2804/wiseline/main/scripts/install.sh | sh -s -- --impl zig  # Zig
```

Flags: `--impl go|zig`, `--version X`, `--bin-dir DIR`, `--shells bash,zsh,...`
(answers the question up front; `none` wires nothing), `--no-wire` (install
only, no rc edits), `--uninstall` (remove the wiring), `--replace-inshellisense`
(comments out inshellisense's `is -s ...` hook with a backup — only one
wrapper can own a shell). Env: `WIS_IMPL`, `WIS_VERSION`, `WIS_BIN_DIR`,
`WIS_SHELLS`. In Git Bash the same command hands off to the PowerShell
installer.

**Windows (PowerShell).** Installs `wis.exe` to `%LOCALAPPDATA%\Programs\wis`,
adds it to your user PATH, then asks which shells should start wis:

```powershell
powershell -ExecutionPolicy Bypass -c "irm https://raw.githubusercontent.com/khoa-ld2804/wiseline/main/scripts/install.ps1 | iex"
powershell -ExecutionPolicy Bypass -c "$env:WIS_IMPL='zig'; irm https://raw.githubusercontent.com/khoa-ld2804/wiseline/main/scripts/install.ps1 | iex"
```

```
  wiseline  which shells should start wis automatically?

    > [x] PowerShell 7                         C:\Users\you\Documents\PowerShell\...
      [x] Windows PowerShell 5.1               C:\Users\you\Documents\WindowsPowerShell\...
      [x] Git Bash                             C:\Users\you\.bashrc
      [x] Command Prompt in Windows Terminal   ...\WindowsTerminal...\settings.json
      [ ] every Command Prompt                 Win+R and Start menu too, via cmd AutoRun; scripts skipped

      Submit

  Up/Down move    Enter tick/untick    Enter on Submit to finish
```

"every Command Prompt" also covers `cmd` opened from Win+R or the Start menu. It uses
cmd's per-user AutoRun setting through a small guard script that starts wis
only for a plain interactive prompt: any `cmd /c` or `cmd /k` (batch files,
installers, build tools) is left alone. It is off unless you tick it.

Flags: `-Impl go|zig`, `-Version X`, `-BinDir DIR`, `-Shells LIST` (answers
the question up front: `pwsh,powershell,bash,zsh,fish,cmd,cmd-autorun`, or
`none`), `-NoWire`, `-Uninstall`, `-ReplaceInshellisense`. Re-running the
installer switches builds in place, starts the question from what is wired
now, and unwires shells you untick (older hooks, including ones `wis init`
wrote, are replaced).

**Manual / from source:**

```sh
go build -ldflags "-s -w" -o ~/.local/bin/wis ./cmd/wis     # Go
(cd zig && zig build -Drelease=true)                         # Zig → zig/zig-out/bin/wis
wis start --shell bash        # wrap a shell now
wis init bash --install-rc    # Go only: auto-wrap every interactive bash
```

Clean build time on the reference box: Go 3.2 s (`GOCACHE` fresh), 0.12 s
cached; Zig ~20 s with a warm global cache. Every binary is a static,
self-contained file. See `docs/BENCH.md` for the measurements.

## CLI

```
wis start [--shell bash|zsh|fish|pwsh|cmd] [--ui ghost|popup|hybrid]
wis init <shell> [--install-rc]                     # Go only: bash zsh fish pwsh (cmd: no rc — use `wis start --shell cmd`)
wis complete '<line>' [--text] [--cwd DIR]      # offline query (JSON or ghost tail)
wis specs list [--plain]
wis doctor                                       # Go only
```

## Configuration

`~/.config/wiseline/rc.toml`:

```toml
ui                = "hybrid"    # "ghost" | "popup" | "hybrid"
max_suggestions   = 5
use_nerd_font     = false
active_suggestion_background_color = "#7D56F4"
popup_background_color = "#262626"   # fill behind the popup; "none" for no fill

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
The **Zig** column is the Zig 0.17 build in `zig/` (same corpus, same
query) — see `zig/src/BENCH.md` for the method.

| Metric | Go | Zig | inshellisense (Node) | inshellisense-rs |
|---|---|---|---|---|
| `complete 'git ch'` one-shot | **3.4 ms med, 6.1 MB peak** (WISC corpus) | **1.8 ms med, 2.6 MB peak** (WISC, ReleaseFast) | ~624 ms, ~75 MB | ~20 ms, ~22 MB |
| `--version` startup | 0.86 ms | **0.12 ms** | ~103 ms, ~69 MB | ~1.5 ms, ~2.6 MB |
| Live wrapped session (`start --shell bash`) | ~10–12 MB RSS, prompt in 0.08 s, keystroke→ghost ~2 ms | **~3–4 MB RSS**, prompt in 0.08 s, keystroke→ghost ~9 ms | ~75 MB | ~21 MB peak |
| Binary | 11.6 MB (WISC corpus embedded, stripped) | 14.6 MB | — | 6.2 MB |
| Keystroke → render | deterministic, no GC pauses under load | deterministic | V8 GC jitter | < 1 ms |

Both repos ship the same WISC corpus (one zlib blob per spec + binary
records — see `docs/BENCH.md` and `zig/src/BENCH.md`):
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

### Side by side on Windows (2026-12-18)

![Same keystrokes in four engines: wis Go and Zig on top, inshellisense-rs bottom left, Microsoft inshellisense bottom right failing to start](docs/wis-vs-inshellisense.gif)

The GIF is the first 25 s; the video below is the whole run (53 s, seven
commands) and can be paused and scrubbed:

https://github.com/user-attachments/assets/9c1c134b-8af0-47a5-9d21-dbd59e318e2a

Same keystrokes on the same timeline, PowerShell 7 in Windows Terminal,
Windows 11: wis 0.1.0-alpha.14 (Go, Zig) on top, inshellisense-rs 0.1.0
bottom left, Microsoft inshellisense 0.1.2 (latest on npm) bottom right.
The badges mark Tab, ↓ and Enter; everything else is typed at a normal
pace. Each header is about the autocomplete process alone (the shell
inside is the same PowerShell for all four):

- **key** — key → popup for the last key, from replaying the same
  keystrokes through a pseudo-console timer. Median over the run's 131
  keys: wis Go 16.7 ms, wis Zig 17.4 ms, inshellisense-rs 31.2 ms.
- **cpu** — Task Manager's scale (share of all 6 cores) over the last
  second. Across the whole run wis used 0.5% (Go) and 0.3% (Zig) of one
  core; inshellisense-rs used 55%, and still 34% of a core sitting idle at
  the prompt.
- **mem** — Task Manager's memory column (private working set), sampled
  with every frame.

Microsoft inshellisense 0.1.2 does not start on Windows: its Windows build is
a Node single-executable app whose native-module loader calls `require()`,
which in a single-executable app only loads built-in modules, so
`conpty.node` never loads (`Failed to load native module: conpty.node`).
Its one-shot `complete` command works, which is what the table below
measures.

### Live typing on Windows (2026-12-18)

From a key reaching the terminal to the suggestion on screen: PowerShell 7.7
on Windows 11, every engine in the same pseudo-console host with a fresh
home, 15 runs each (median). Memory is Task Manager's figure (private
working set) of the autocomplete process, idle → after the runs.

| Engine | key → popup | space after `git checkout` → branches (first / then) | memory |
|---|---:|---:|---:|
| **wis Zig** 0.1.0-alpha.12 | **16.3 ms** | 108 / 18.9 ms | 3.1 → 3.3 MB |
| **wis Go** 0.1.0-alpha.12 | **16.6 ms** | 108 / 18.0 ms | 6.0 → 6.9 MB |
| inshellisense-rs 0.1.0 | 31.1 ms | 92 / 31.6 ms | 2.3 → 3.2 MB |

**Why wis is ahead.** wis computes a suggestion list in under a
millisecond (its debug log); what decides the latency is the Windows console, which
repaints at most once every ~15.6 ms, and PowerShell, which takes ~16 ms to
echo a key (measured with no autocomplete running). So the question is
whether the popup makes the same repaint as the echo:

```
you type "g" → PowerShell echoes "g" after ~16 ms
popup written after the echo:  echo → repaint 1 · popup waits → repaint 2  ≈ 31 ms
wis since alpha.12:            echo + popup in one write → repaint 1       ≈ 17 ms
```

When an echo starts a query, wis waits up to 4 ms for the answer and writes
echo and popup together. A slow answer (the first branch list above, which
runs `git branch`) lets the echo go after 4 ms, so typing never lags.
inshellisense-rs's popup lands one repaint after the echo, the pattern wis
had before. The Zig build also wakes on events instead of checking every
~15.6 ms, and writes each screen update in one call: split into three
writes, the console held the update for an extra repaint.

Other shells, same test (key → popup, median): **cmd** 1.7 ms (Go) and
1.8 ms (Zig), cmd itself echoes in 0.3 ms; **Git Bash** 18–20 ms for both
builds, within bash's own echo time on this box (1–20 ms per key);
inshellisense-rs on Git Bash 31 ms (it has no cmd support).

### Windows 11 — 1000 cold `complete` queries (2026-12-15)

| Engine | median | p95 | peak memory | same list as Go |
|---|---:|---:|---:|---:|
| **Zig** | **20.8 ms** | **39.7 ms** | **5.7 MB** | 1000/1000 |
| Go | 31.5 ms | 66.4 ms | 12.7 MB | — |
| inshellisense-rs 0.1.0 | 50.5 ms | 79.9 ms | 22.1 MB | 921/1000 |
| inshellisense (Microsoft) 0.1.2 | 152.8 ms | 302.1 ms | 47.0 MB | 810/1000 |

Spawn included (Windows process creation alone is ~18–27 ms), 4 workers,
same box, same queries. Method and why the lists differ: `docs/BENCH.md`.

## Credits

Completion specs: [withfig/autocomplete](https://github.com/withfig/autocomplete)
(400+ contributors, MIT). The shipped corpus is inshellisense-rs's
extraction of those specs, plus curated generator patches aligned to
Microsoft's bundled specs (e.g. node's `mjs`/`js`/`cjs` script extensions)
and every subcommand and flag the CLIs themselves define: kubectl, helm, gh,
docker and podman via Cobra's `__complete`, aws from its own command tables
(all 434 services), each from a pinned official release
(`scripts/crawl-native.sh`, versions and checksums in `corpus/tools.json`). `tools/spec-extractor`
(`scripts/update-corpus.sh FROM=withfig`) rebuilds from withfig source
directly but is not at parity yet
(it drops generators whose postProcess is a JS closure). The extractor is
adapted from the MIT-licensed inshellisense-rs extractor (notice in
`tools/spec-extractor/`).
Behavioral reference: [inshellisense](https://github.com/microsoft/inshellisense)
(MIT). This project is not affiliated with Microsoft, Amazon, or Fig.
"IntelliSense" is a registered trademark of Microsoft Corporation.

## License

MIT — see `LICENSE`.
