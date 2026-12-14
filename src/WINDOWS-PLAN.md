# Windows interactive sessions — plan

Status: **plan**, not started. Base: `0bd0584`. Reference: the Go fix in
`khoa-ld2804/wiseline` (`7f6c8cd` session: Windows ConPTY sessions start,
`616a4e7` LF scripts).

## Where it stands

`src/platform/windows.zig` already does what the Go backend got wrong:

- non-inheritable ConPTY pipes, `bInheritHandles = FALSE`
- environment block built entry by entry (UTF-16, NUL per entry, final NUL)
  plus `CREATE_UNICODE_ENVIRONMENT`
- `PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE` gets the HPCON by value
- `findGitBash` never picks the WSL launcher (`System32\bash.exe`)
- cmd.exe prompt markers through `PROMPT` (`$E]6973;PS$E\ … CWDRAW;$P … PE`)

Gaps:

1. No `STARTF_USESTDHANDLES`: with a redirected parent stderr the child
   inherits it, and bash with a non-tty stderr starts non-interactive (no
   prompt, `--init-file` never read).
2. `Terminal.enableRaw` sets only the input mode: no
   `ENABLE_VIRTUAL_TERMINAL_PROCESSING` on output, no UTF-8 code pages, so
   box drawing and icons garble on a CP932/CP437 console.
3. `main.zig` refuses `start` on Windows ("POSIX-only in this build"): the
   session loop is `posix.poll` on stdin + `child.master`, `waitpid` exit
   polling and SIGWINCH.
4. `parseShell` has no `cmd` (falls back to bash); the session argv
   `else => --interactive` would run `cmd.exe --interactive`.

## IO map (Windows, after)

```
console stdin (raw + VT input) -> reader thread ReadFile(STD_INPUT) -> key queue
  -> loop handleKeys -> Child.write (ConPTY input pipe) -> shell
shell -> ConPTY -> output pipe -> reader thread Child.read -> pty queue
  -> handlePTY (tracker, renderer) -> writeBuf -> console stdout (VT, UTF-8)
child exit -> waiter thread Child.wait -> atomic exit code
  -> loop drains the pty queue for up to 300 ms -> restore console -> exit
console size -> poll Terminal.getSize every 250 ms -> Child.resize + tracker.resize
```

## Rules

- The POSIX path stays byte-identical (comptime branch).
- Loop tick stays 8 ms (today's poll timeout), so suggestion timing matches.
- Console state (input mode, output mode, both code pages) is restored on
  every exit path; code pages belong to the console and would otherwise
  outlive wis.
- Shells: bash (Git Bash, never WSL), pwsh with powershell fallback, cmd
  (`--shell cmd`, no args, PROMPT markers).

## Changes

1. `platform/windows.zig`
   - `StartupInfo.dwFlags = STARTF_USESTDHANDLES`, std handles left null.
   - `enableRaw` / `restore`: add output VT mode and
     `SetConsoleCP` / `SetConsoleOutputCP(65001)`; `SavedState` keeps the old
     values.
2. `session.zig`
   - Windows branch of `run`: two reader threads (stdin, ConPTY output)
     feeding a mutex-guarded queue, `std.Thread.ResetEvent` timed wait of
     8 ms, a waiter thread for the exit code, a 250 ms size poll, `drain`
     reading from the queue.
   - argv: `.cmd => {}`; cmd lookup via `ComSpec`, then `cmd` on PATH.
3. `main.zig`: drop the POSIX-only guard; `parseShell("cmd") -> .cmd`;
   usage text lists cmd.
4. `.gitattributes`: `src/scripts/* text eol=lf`. The scripts are
   `@embedFile`d: a `core.autocrlf=true` checkout would ship CRLF scripts
   that bash cannot parse.

Untouched: `posix.zig`, tracker, renderer, engine, specs.

## Risks

- Zig 0.17.1 std surface (Thread, Mutex, ResetEvent, unmanaged ArrayList,
  `STARTUPINFOW` field names, `std.c.getenv` on Windows): check against the
  0.17.1 std source before writing code.
- The stdin reader blocks in `ReadFile` until process exit; the ConPTY
  reader ends when the pseudoconsole closes. Same shape as the Go version.
- cmd: if the user already set `PROMPT`, today's `buildEnvBlock` skips the
  markers entirely. Wrap the user's prompt instead (`PS` + `CWDRAW` + user
  prompt + `PE`), default `$P$G`.

## Verification

1. `zig build test` (Linux); `zig build -Drelease=true -Dtarget=x86_64-windows`;
   linux and macos cross-builds still compile.
2. Windows, real console (a classic `conhost.exe` window driven by a small
   harness: `AttachConsole` + `WriteConsoleInputW` to type,
   `ReadConsoleOutputCharacterW` to read the screen) for bash, pwsh, cmd:
   prompt rendered, `git ch` shows the popup, `exit` ends wis with code 0,
   console code page restored afterwards.
3. Linux regression in tmux: popup on `git ch`, `exit` ends the session.

## Open question

- Cut a release (alpha.3) after this lands, or leave releases manual?
