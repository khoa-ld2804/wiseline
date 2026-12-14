# wiseline — stages

Build log. One section per stage: what, how verified, numbers, gaps.

## Stage 0 — scaffold (2026-12-14) ✅

- Repo layout `cmd/wis` + `internal/{spec,gen,suggest,history,term,render,session,config}`.
- Corpus: `bundle.bin` (3.9 MB, 1470 specs) vendored from
  inshellisense-rs `specs-data` (MIT), pinned to their commit, embedded via
  `go:embed`. No Node anywhere: the corpus is already statically extracted.
- Toolchain: Go 1.27.5 (newest stable). Deps: creack/pty 1.1.24,
  klauspost/compress 1.20.5, BurntSushi/toml 1.6.0, go-runewidth 0.0.33,
  x/term 0.49.0 — all latest.

## Stage 1 — Go alpha (2026-12-14) ✅

Everything written, compiled, tested in one day:

| Piece | Verification |
|---|---|
| Tokenizer | 63-case upstream parity suite green (parser_test.go) |
| Bundle + registry | loads `git` (39 subcommands) from the embedded zstd frames |
| Resolver | unknown-option skip, unknown-word stop, option-arg suppression tests green |
| Suggestion engine | `wis complete 'git ch' --text` → `eckout`; `git status --` → options only; `-m ` → no subcommands |
| VT tracker | unit tests: prompt anchor, line-edit rewrite, mid-line cursor, wrap+scroll re-anchor, alt-screen suppression, attribute repaint |
| Session | **real-PTY e2e**: bash under a pty, keystrokes "git ch" → popup drawn (📦 git, bordered box, active-row highlight) and ghost tail present in the captured stream |

Benchmarks (this machine, release build, `-s -w`):

| Metric | Result | Target |
|---|---|---|
| `complete 'git ch'` cold | 20 ms, 25 MB peak | < 25 ms ✅ |
| `--version` startup | 1 ms, 4 MB peak | < 5 ms ✅ |
| live wrapped session | ~20 MB steady (engine in background) | — |
| binary size | 7.6 MB | < 8 MB ✅ |
| spec registry init | ~7 ms (index frame only, off the prompt path) | < 5 ms ✅ |

Bugs found and fixed during the e2e (worth remembering):

1. **Zero-size pty**: `pty.StartWithSize` with a 0×0 winsize sailed through
   `GetSize` (no error), and a degenerate screen turned `CUP` clamping into
   cursor row −1 → index panic on the first prompt char. Fixed at both
   layers: session falls back to 80×24, `NewScreen` clamps to ≥1, CUP/VPA
   clamp low-first. Lesson: never trust winsize without checking.
2. **Echo interleaving**: bash echoes per keystroke and our UI redraws
   between, so the e2e capture never contains `git ch` contiguously — the
   test asserts pieces (`git`, ` ch`, `eckout`).
3. **Burst-typing echo deadlock** (found live on the user's terminal):
   predictions rebuilt from the *observed* (stale) line per key, so
   `git ch` forwarded in one burst predicted `h` instead of `git ch` —
   the gate never released, no ghost, no popup. Fixed by chaining each
   prediction onto the pending model + a moved-past-snapshot / 250 ms
   release valve.
4. **Doubled prompt** (found live): `writeBuf` flushed but never
   truncated, and a second flush path re-wrote the same bytes — every
   chunk at a fresh prompt reached the terminal twice. Fixed: writeBuf
   truncates after writing; the loop-top Reset (which also silently ate
   UI bytes drawn after the flush) removed.
5. **Popup at column 0** (found live): rows never moved right to the
   cursor column — upstream emits per-row `\x1b[1C` padding. Added,
   clamped to the right edge. (Also: cursor-move helpers had a raw ESC
   byte embedded in the source instead of `\x1b` — worked, normalized.)

Open followup (stage 2 first item): the wrapped session does not observe
the child's exit within 5 s of `exit` — the e2e harness force-kills and
logs it. The functional path (UI, echo, ghost, popup) is verified; the
exit/teardown path needs a goroutine-state capture (suspected: a reader
goroutine ending on pty EIO while the loop waits on a channel that never
re-arms).

## Known alpha gaps → stage 2

- Echo gate is "predicted match OR any observed change OR 150 ms", not the
  checkpoint-hash machine; rare readline repaints may release it early.
- Prompt-paint scroll adjustment not ported (prompts painting across a
  scroll boundary re-anchor one tick late).
- Popup: no expanded-description growth loop (fixed sizes when
  `truncate_descriptions = true`, the default); paging cursor math is
  simplified.
- Aliases: `use_aliases` config exists; population (spawning a login shell
  to read `alias -p`) not wired.
- Curated generators (zoxide, docker images, npm registry/workspaces) and
  pwsh/Windows targets: stage 4.

## Stage 2 — beta (planned)

- Rewrite by hand (the learning pass — see docs/LEARN.md), then:
  checkpoint-hash echo gate, prompt-paint scroll following, description
  growth loop, alias population, parity corpus vs upstream `is` binary.

## Stage 3 — Zig port (planned)

Same architecture, `std.posix` PTY/termios, hand-rolled ANSI, `std.json`,
C zstd. Acceptance = identical output on the Go parity corpus.
