# wiseline-zig

IDE-style shell autocomplete in **pure Zig** — the stage-3 port of
[wiseline](https://github.com/khoa-ld2804/wiseline) (Go), itself a native
reimplementation of [inshellisense](https://github.com/microsoft/inshellisense)
over the Fig completion-spec corpus. No Node, no C, no runtime.

## Status

**Alpha 4** (`v0.1.0-alpha.4`) — the Windows session port
(`WINDOWS-PLAN.md`, implemented) on top of alpha.3: the offline engine is
parity-tested against the Go binary, the **interactive wrapped session
works on Linux** (posix PTY, ghost + popups, e2e smoke-verified live), and
the Windows ConPTY session loop (reader threads + queues, waiter, console
VT/code-page setup, cmd.exe via PROMPT markers) is ported and
cross-compile-verified — runtime verification on real Windows boxes is
the remaining step.

| Capability | State |
|---|---|
| 1470 embedded Fig specs (WISC corpus: per-spec zlib blobs + binary records) | working — 3.6 ms / 3.9 MB cold `complete` |
| Tokenizer (upstream 4-state machine, 63-case parity suite) | parity-tested |
| Resolver (3-transition loop, persistent options, load_spec) | working |
| Suggestion engine (offline mode) | parity with the Go binary on all probes |
| `complete '<line>' [--text]`, `specs list`, `--version` CLI | working |
| posix platform layer (forkpty/raw/SIGWINCH) | e2e-tested on Linux |
| **Interactive wrapped session** (`start --shell bash\|zsh\|fish`) | **working on posix** — vt tracker + renderer + session loop, 51 tests + live ghost-render smoke |
| Windows: offline CLI + cross-compile | compile-verified (PE32+) |
| **Windows ConPTY session** (`start --shell pwsh\|cmd\|bash`) | ported per `WINDOWS-PLAN.md` — ConPTY reader-thread loop, console VT+UTF-8 setup with restore, cmd.exe prompt markers via `PROMPT` (user prompt wrapped, not replaced); cross-compile-verified, runtime verification on Windows boxes in progress |

Prebuilt binaries (linux/windows/darwin, hermetic container builds):
[releases](https://github.com/khoa-ld2804/wiseline-zig/releases).

## Build & run

```sh
zig build -Drelease=true
./zig-out/bin/wis complete 'git ch' --text   # → eckout
./zig-out/bin/wis complete 'git ch'          # → checkout (top suggestion)
./zig-out/bin/wis specs list --plain
zig build test                               # 37/37
```

Requires Zig 0.17.1 (zls 0.17.0 pairs with it).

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
(400+ contributors, MIT) via the statically-extracted corpus of
[inshellisense-rs](https://github.com/faratech/inshellisense-rs) (MIT).
Behavioral reference: [inshellisense](https://github.com/microsoft/inshellisense)
(MIT). Not affiliated with Microsoft, Amazon, or Fig. "IntelliSense" is a
trademark of Microsoft Corporation.

## License

MIT — see `LICENSE`.
