# wiseline — the rewrite tour (docs/LEARN.md)

The alpha exists so you can rebuild it by hand. This is the tour: read a
file, retype it (not copy-paste — typing is the point), run the checks, and
only then move on. Every `KEY:` comment in the source marks a decision
worth being able to explain out loud; the list below is the same map in
reading order.

## How to run the checks for each stop

```sh
export PATH=$PATH:~/.local/lib/go1.27.5/bin
go test ./internal/spec/    # stop 1-4
go test ./internal/term/    # stop 5
go test ./internal/suggest/ # stop 6-7
go build ./...             # stop 8-10
WIS_E2E=1 go test ./internal/session/ -run TestWrappedBashGhost   # final gate
```

## Stop 1 — the spec model (`internal/spec/model.go`)

What a completion spec *is*: `Subcommand` / `Opt` / `Arg` trees. The custom
JSON handling is the lesson:

- KEY: `names` and `args` accept `string | array` and `object | array`
  because Fig specs were hand-written by 400 people over years. The array
  form must be tried FIRST — decoding `[]` into a struct would silently
  produce one phantom empty arg.
- KEY: `--opt=PLACEHOLDER` is kept verbatim for display (Microsoft
  inshellisense shows the placeholder); the tokenizer splits typed input
  at `=`, so matching compares the name only up to `=`.

## Stop 2 — the tokenizer (`internal/spec/parser.go` + `parser_test.go`)

The four states, the escape-parity walk in `segmentStart`, the `=`-only-in-
flags rule, `UnsplitToken` provenance. Type the test file too — it is the
upstream 63-case parity suite; when your port passes it, your tokenizer is
compatible with the real inshellisense.

- KEY: `FOO=bar` inside `env FOO=bar git ch` must stay one word.
- KEY: unclosed quotes emit `complete = false` — that flag is what the
  resolver uses to know you are mid-word.

## Stop 3 — the resolver (`internal/spec/resolver.go`)

- KEY: three transitions in a loop instead of recursion (pasted
  8000-token lines).
- KEY: an option token is an option wherever it appears — `grep foo -l`
  used to swallow `-l` as a positional.
- KEY: `sudo ls` — an `isCommand` arg restarts resolution against the
  inner command's spec.

## Stop 4 — the bundle (`internal/spec/bundle.go`)

- KEY: `ISHBNDL1` = magic + 2×LE32 + zstd index frame + zstd spec frames.
  Startup decompresses ONLY the index; each spec's ~8 MiB frame
  decompresses on first use. That is the whole "3 ms init" trick.

## Stop 5 — the vt tracker (`internal/term/`)

The systems-programming heart. `vt.go` is a minimal terminal emulator:
autowrap bits, scroll regions, alt screen, wide chars, SGR for repaints.

- KEY: a wrapped row is a *continuation* — `logicalLineStart` walks
  `wrapped[]` upward to find where the line really begins after the
  screen scrolled.
- KEY: the command is extracted from the anchor (PE) to the line end, and
  cursor offsets count CHARS, not cells.
- KEY: OSC 6973 markers are stripped before the bytes reach the screen or
  the user; PE anchors "start of command" at the cursor.

Feed the replay test a byte dump (`WIS_DUMP_BYTES` in a session, then
`WIS_DUMP_REPLAY=... go test ./internal/term/ -run TestReplayDump`) when
something misbehaves — it replays real bash output deterministically.

## Stop 6 — generators (`internal/gen/gen.go`)

- KEY: argv generators never go through a shell (literal `*`/`$X`).
- KEY: one run per token — the memo keys on `(cwd, line-before-token)`.
- KEY: file/folder matching is case-insensitive SUBSTRING on the basename;
  `ls fil` completes `afile.txt`.

## Stop 7 — the engine + history (`internal/suggest/engine.go`, `internal/history/`)

- KEY: sorting is stable with exact-case-prefix-first — typing `-l` must
  rank `-l` above a higher-priority `-L`, or the ghost lies about what
  Enter will accept.
- KEY: our addition over upstream: usage-ranked history (`count × 2^(−days/14)`),
  so the commands you actually run float up. zsh needs unmetafy
  (`0x83 Meta + byte^0x20`).

## Stop 8 — rendering (`internal/render/`)

- KEY: ghost uses DECSC (`\x1b7`), popup uses SCO (`\x1b[s`) — matching
  upstreams byte-for-byte.
- KEY: the popup captures the underlay rows before drawing and repaints
  them on clear; without that, clearing blanks real output.
- KEY: `Printable()` replaces control chars with `?` — a generator output
  can never inject escape sequences into your terminal.

## Stop 9 — the session loop (`internal/session/session.go`)

- KEY: erase-then-forward — the shell's output always wins over our UI.
- KEY: accepts are PTY writes (as if typed), never screen draws.
- KEY: the echo gate — after forwarding a key, no requests and no accepts
  until the tracker matches the predicted post-echo line (or any change,
  for keys we cannot model).
- KEY: `submitting` latches from Enter to the next PromptStart.

## Stop 10 — CLI + config (`cmd/wis/main.go`, `internal/config/`)

Thin by design. `complete` emits upstream's JSON schema so parity tooling
can diff the two binaries.

## Exercises (do them after the first pass)

1. Add a `wis complete --json` pretty mode. Trivial on purpose — it tests
   that you can find where output shapes live.
2. Make `git branch` suggestions rank the current branch first (PostProcess
   `git_branch_list` already does — port it if you skipped it).
3. Break the echo gate on purpose (return true immediately) and watch the
   e2e test catch stale accepts. Then fix it.
4. The `description_width` growth loop (stage 2): when
   `truncate_descriptions = false`, widen the description box until the
   wrapped text fits.
