# wiseline-zig

IDE-style shell autocomplete in **pure Zig** — the stage-3 port of
[wiseline](https://github.com/khoa-ld2804/wiseline) (Go), itself a native
reimplementation of [inshellisense](https://github.com/microsoft/inshellisense)
over the Fig completion-spec corpus. No Node, no C, no runtime.

## Status

**Alpha 1** — the offline engine is complete and parity-tested; the
interactive PTY session layer is in progress.

| Capability | State |
|---|---|
| 1470 embedded Fig specs (ISHBNDL1 zstd bundle, lazy frames) | working |
| Tokenizer (upstream 4-state machine, 63-case parity suite) | 35/35 tests |
| Resolver (3-transition loop, persistent options, load_spec) | working |
| Suggestion engine (offline mode) | parity with the Go binary on all probes |
| `complete '<line>' [--text]`, `specs list`, `--version` CLI | working |
| posix platform layer (forkpty/raw/SIGWINCH) | e2e-tested on Linux |
| Windows ConPTY backend + cross-compile | compile-verified (PE32+) |
| Interactive wrapped session (tracker + renderer) | in progress |

## Build & run

```sh
zig build -Drelease=true
./zig-out/bin/wis complete 'git ch' --text   # → eckout
./zig-out/bin/wis complete 'git ch'          # → checkout (top suggestion)
./zig-out/bin/wis specs list --plain
zig build test                               # 35/35
```

Requires Zig 0.17.1 (zls 0.17.0 pairs with it).

## Layout

```
src/spec/     model · bundle (pure-Zig std.compress.zstd) · parser · resolver · filter
src/suggest.zig   offline engine (first-word, subcommand/option/arg, ranking)
src/platform/ posix forkpty backend + Windows ConPTY backend, comptime-dispatched
src/BENCH.md  Go-vs-Zig memory/time measurements — and why Zig does not win yet
```

## Why a second language

The Go implementation is the reference; this port is the systems-learning
exercise: hand-rolled termios/PTY handling, C-ABI interop, comptime platform
dispatch, explicit allocators, and a pure-Zig zstd decoder over the same
corpus. Parity is verified against the Go binary, not against vibes.

## Credits

Completion specs: [withfig/autocomplete](https://github.com/withfig/autocomplete)
(400+ contributors, MIT) via the statically-extracted corpus of
[inshellisense-rs](https://github.com/faratech/inshellisense-rs) (MIT).
Behavioral reference: [inshellisense](https://github.com/microsoft/inshellisense)
(MIT). Not affiliated with Microsoft, Amazon, or Fig. "IntelliSense" is a
trademark of Microsoft Corporation.

## License

MIT — see `LICENSE`.
