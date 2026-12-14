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

**Alpha** (stage 1 of a staged build — see `docs/STAGES.md`).

| Capability | State |
|---|---|
| Wrapped `bash` / `zsh` / `fish` sessions | working (bash e2e-tested) |
| Ghost text (→ / End / Ctrl-E accept) | working |
| Popup + description pane, icons, active-row highlight | working |
| 1470 embedded Fig specs, lazy zstd frames | working |
| Subcommand / option / arg completion, quoting on accept | working |
| Generators (git branches, cargo, rustup, …), filepaths/folders/history templates | working |
| Usage-ranked history (count × recency) | working |
| pwsh, Windows, npm/zoxide/docker curated generators | stage 4 |

## Install / run

```sh
go build -ldflags "-s -w" -o ~/.local/bin/wis ./cmd/wis
wis start --shell bash        # wrap a shell now
wis init bash --install-rc    # auto-wrap every interactive bash
```

## CLI

```
wis start [--shell bash|zsh|fish] [--ui ghost|popup|hybrid]
wis init <shell> [--install-rc]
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
                          spec registry: ISHBNDL1 bundle, index + zstd frames, lazy
                          generators: argv exec with timeout, memoized per token
                          history: shell files + ~/.local/share/wiseline/usage.jsonl
                                ▼
                    renderer: grey ghost after cursor, boxed popup + description pane
```

See `docs/DESIGN.md` for the full picture and `docs/LEARN.md` for the
annotated tour of the code (KEY comments mark every load-bearing decision).

## Benchmarks (Linux x86_64, Go 1.27)

| Metric | wiseline | inshellisense (Node) | inshellisense-rs |
|---|---|---|---|
| `complete 'git ch'` one-shot | ~21-27 ms | ~624 ms | ~20 ms |
| `--version` startup | 1 ms | ~103 ms | ~1.5 ms |
| Binary | 7.6 MB (3.9 MB is the spec bundle) | — | 6.2 MB |
| Keystroke → render | deterministic, no GC pauses under load | V8 GC jitter | < 1 ms |

## Credits

Completion specs: [withfig/autocomplete](https://github.com/withfig/autocomplete)
(400+ contributors, MIT) via the statically-extracted corpus of
[inshellisense-rs](https://github.com/faratech/inshellisense-rs) (MIT).
Behavioral reference: [inshellisense](https://github.com/microsoft/inshellisense)
(MIT). This project is not affiliated with Microsoft, Amazon, or Fig.
"IntelliSense" is a registered trademark of Microsoft Corporation.

## License

MIT — see `LICENSE`.
