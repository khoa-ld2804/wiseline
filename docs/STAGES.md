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
6. **THE root cause of "no suggestions at wide windows"** (found after a
   rollback + isolated fake-HOME repro): `refreshCommand` sliced the
   rendered prompt line by **cell column** (`RowText(pr)[pc:]`) — but
   RowText returns a UTF-8 string, and the ◆ session marker is 3 bytes
   over 2 cells. Every prompt carrying a multi-byte char shifted the
   extraction by 2, so the engine was asked to complete `"$ git ch"`
   → 0 suggestions → nothing drawn. Only visible when the prompt fits
   ONE row (wrapped rows take the un-sliced path), which is why 80-col
   tests passed while real wide windows failed — for hours, behind
   three earlier red herrings (double-flush, echo-gate, env guards).
   Fix: extract from the **cell grid** (`Screen.RowRange(row, fromCol,
   toCol)`) — column arithmetic stays exact for any content.
   Lesson for the rewrite: never slice rendered text by screen index;
   the cell grid is the only coordinate system that is always right.
7. **Request/response self-perpetuating spin** (found via a 430k-line
   debug log): an empty suggestion result is a non-nil empty slice, so
   the `ranked != nil` guard never matched and every loop tick fired a
   new engine goroutine — a CPU firestorm that made all remaining
   behavior timing-dependent (the bug "disappeared" whenever debug
   logging slowed the loop). Fix: `haveResultFor` — a result, even an
   empty one, answers its typed text. Also: closed PTY/stdin channels
   are nil'd out (a closed channel is always-ready and spins select).
8. **Stale-env fake-wrap limbo** (found live, via a vision-model read
   of the user's screenshot): `exec bash` chains inherit WISTERM=1
   from dead wrappers, so guards that trust env alone show the ◆
   marker and print `[live]` while nothing proxies keystrokes.
   Fix: liveness checks walk `/proc` parents for a wis process, in
   both `wis start`'s guard and the .bashrc block.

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

## cmd.exe session completion (2026-12-14)

`--shell cmd` used to spawn `cmd.exe --interactive` (unknown flag, no
markers — a dead session). Finished per the zig repo's WINDOWS-PLAN:

- lookup: `ComSpec` first, PATH second;
- argv: bare `cmd.exe`, no flags;
- prompt tracking without an init script: the OSC-6973 markers ride in
  through `PROMPT` (`$E]6973;PS$E\ … CWDRAW;$P … PE`, ST-terminated —
  cmd has no BEL escape). A user-set PROMPT is wrapped between the
  markers, never replaced; the inherited entry is stripped first
  (duplicate keys in a CreateProcess block are ambiguous);
- `wis init cmd` says so instead of printing an empty snippet; `wis
  doctor` shows no history file for cmd.

Verified: `session_cmdprompt_test.go` (composition, wrap, strip, and the
composed prompt fed through the real term.Scanner → S/C/E events with
the raw cwd payload); `go vet`, linux/darwin/windows builds, and the
`WIS_E2E=1` PTY e2e stay green. Runtime on a Windows box pending, as
with the rest of the ConPTY session.
