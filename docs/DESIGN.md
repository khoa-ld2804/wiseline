# wiseline — design

The whole system answers one question per keystroke: *"what can we offer
for the text before the cursor, and how do we draw it without corrupting the
terminal?"* Every component below exists to answer it safely.

## 1. The session loop (`internal/session`)

`wis start` wraps your real shell under a PTY (`creack/pty`), puts the
user's TTY in raw mode, and runs one event loop over five sources:

```
PTY output · stdin keys · SIGWINCH · child exit · suggestion responses
```

Two invariants rule the loop:

- **Erase-then-forward.** Every PTY output chunk first erases our drawn UI,
  then forwards the clean bytes. The shell's rendering always wins; our UI
  is a thin layer that is never allowed to sit on top of new output.
- **Accepts are PTY writes, never screen writes.** When you accept a
  suggestion, wiseline writes the replacement bytes *into the PTY* as if
  you typed them. The shell's own line editor stays the single source of
  truth for what the command line is.

### Echo prediction gate

The moment we forward a key, the tracked line is stale: the shell has not
echoed yet. Accepting a suggestion against stale text would corrupt the
line, so every forwarded key arms a gate:

1. We predict the post-echo state for keys we understand (printables,
   backspace, arrows, Ctrl-A/E/U, multi-byte runes) — `editState`.
2. The gate releases when the tracker's observed state equals the
   prediction (or, for keys we cannot model — completion widgets, history
   search — when the observed line changes at all, or after 150 ms).
3. No new suggestion request and no accept is honored while gated.

This is the alpha simplification of upstream's checkpoint-hash machine;
it is correct for the common keys and degrades to "wait for any change"
for everything else.

### UI state machine

Popup: `hidden` → `visible` (results arrive) → `dismissed` (Esc, re-arms
at the next prompt) → back. The Esc that closes the popup is not forwarded:
readline would read it as the Meta prefix of the next key. Up stays shell
history until Down enters the list, and a line recalled from history opens
no popup, so Up/Down keep walking history. `submitting` latches from Enter until
the next `PromptStart`, suppressing all drawing while bash replays the
command over a scrolling screen.

## 2. Prompt tracking (`internal/term`)

No PS1 parsing, ever. The integration script (`internal/session/scripts/`)
wraps the shell's prompt in custom OSC sequences:

```
ESC ] 6973 ; PS BEL   ← prompt paint starts
<prompt bytes>
ESC ] 6973 ; PE BEL   ← prompt ends: anchor "start of command" here
ESC ] 6973 ; CWD ; <escaped> BEL   ← working directory, every prompt
```

The `Scanner` strips these from the PTY stream (they must never reach the
real terminal) and hands them to the `Tracker` at their original byte
offsets. The `Tracker` feeds the cleaned bytes through a minimal headless
**vt100 parser** (`Screen`): a cell grid with autowrap bits, scroll
regions, alt-screen tracking, 256/truecolor SGR, and wide-char handling.

On every chunk, `refreshCommand()` re-derives:

- the logical line under the cursor (walking `wrapped[]` bits),
- the command text from the anchor (prompt end) to the line end,
- the cursor offset in **characters** (a wide char is 2 cells but 1 char),
- scroll re-anchoring: typing past the bottom scrolls the anchor away, so
  the line's first row tells us exactly how far to move it back.

Edge handling inherited from upstream: alt-screen programs disable all UI;
a nested shell without our integration (e.g. `sudo su`) invalidates the
anchor and suggestions simply stop; `\x1b[K`-only clears for cursor nav
keys so we never wipe typed characters ahead of the cursor.

## 3. Tokenizer (`internal/spec/parser.go`)

Four-state machine ported line-for-line from upstream: reading-quoted,
reading-quote-continued, reading-flag, reading-cmd. Notable decisions:

- `--opt=value` splits at `=` **only while a flag is in progress** —
  upstream split any word at `=`, which broke `env FOO=bar git ch`.
- Required option values retain their unsplit word (`UnsplitToken`) so
  `--separator`-style options can consume `x:y` as one unit.
- Per-shell flavors: fish treats `\` inside `'…'` as an escape; PowerShell
  uses `` ` `` and doubles `'`; cmd uses `^` and has no single quotes.

63-case upstream parity suite lives in `parser_test.go`.

## 4. Resolver (`internal/spec/resolver.go`)

Walks the token stream through the spec tree via three explicit
transitions (Subcommand / Option / Arg) in a loop — recursion would
overflow on a pasted 8000-token line. Produces the "active context": the
deepest subcommand, the arg being filled, persistent options in scope,
already-accepted option tokens, and whether we arrived via an option.

## 5. Suggestion engine (`internal/suggest`)

Ranks candidates from three sources — subcommand names, options (gated by
`isRepeatable`/`exclusiveOn`; `dependsOn` options stay visible, matching
Microsoft inshellisense), and arg-driven suggestions —
filtered case-insensitively (flags included: `-c` surfaces both `-c` and
`-C`), then stably sorted: exact-case prefix first, then priority desc.
File/folder candidates match by **substring on the basename**, not prefix
(`ls fil` → `afile.txt`), and are re-ranked within their group.

First-word completion offers every spec name whose alias prefix-matches,
plus shell aliases at priority 100.

## 6. Generators (`internal/gen`)

- `argv` scripts exec directly (never through a shell — literal `*`/`$X`
  semantics), 5 s timeout, 4 MiB output cap, killed as a process group.
- Outputs split on `split_on`/`post_process.split`, then transformed by
  the PostProcess kinds (git branch lists, JSON paths, table columns, …).
- Templates: filepaths/folders (substring match, dotfiles first, no
  trailing slash), history (in-memory snapshot), help (parent's
  subcommands).
- **Token memo**: one generator run per token, not per character —
  keystrokes within a token share `(cwd, line-before-token)`.

## 7. History with usage ranking (`internal/history`)

Upstream ranks history by recency alone. wiseline adds a usage log
(`~/.local/share/wiseline/usage.jsonl`): every submitted command appends
`(command, cwd, ts)`, and scores are `count × 2^(−days/14)` — a 14-day
half-life. High scorers get a priority boost in first-word completion and
win the ghost-text history fallback. Parsers: bash plain lines (odd
backslash continuation), zsh extended format with **unmetafy**
(`0x83 Meta + byte^0x20`), fish YAML-ish `- cmd:` records.

## 8. Spec bundle (`internal/spec/bundle.go`)

`ISHBNDL1` format: 8-byte magic + two LE32 (index frame sizes) + a zstd
index frame + independent zstd frames. The index maps every spec name to
`(frame, offset, length, names, icon, priority)`. Startup decompresses
only the index (~3 ms); a spec's ~8 MiB frame is decompressed on first
lookup, parsed once, cached. 3.9 MB embedded via `go:embed`, MIT corpus.

## 9. Renderer (`internal/render`)

Ghost text uses DECSC save/restore (`\x1b7`/`\x1b8`) and grey-256
foreground; the popup uses SCO save/restore (`\x1b[s`/`\x1b[u`) — both
match their respective upstreams byte-for-byte. The popup captures the
underlay cells it covers (`Screen.RowANSI`) so clearing repaints the real
content instead of blanking it. Control characters in any drawn name are
replaced with `?` — a generator can never smuggle an escape sequence.

## Alpha boundaries (documented, fixed in stage 2)

- Echo gate: checkpoint-hash precision upstream vs. "any observed change"
  here, for unmodelable keys.
- Prompt-paint scroll adjustment (upstream `process_prompt_paint`) is not
  yet ported; prompts that paint across a scroll boundary re-anchor a
  tick later.
- Curated generators (zoxide, docker images, npm registry) and
  `--shell` alias expansion are stage 2/4 items.
