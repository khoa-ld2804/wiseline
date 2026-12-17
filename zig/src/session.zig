//! Session — port of internal/session/session.go (plus pty_posix.go's
//! loop plumbing). A PTY proxy that intercepts keystrokes, tracks the
//! command line, and draws ghost text + popups over the passthrough stream.
//!
//! STRUCTURE NOTES (Go channels → Zig):
//! - POSIX loop (Zig 0.17 std.Io): std.Io.Select over async blocking reads
//!   on stdin, the pty master and a self-pipe wake fd; the child-exit
//!   waiter is an async task blocked in waitpid, and SIGWINCH / engine
//!   publish / completion responses write one byte to the wake pipe. No
//!   polling timeout: the loop sleeps until a task completes. Backend:
//!   std.Io.Threaded (std.Io.Uring does not compile in std 0.17.1).
//! - Windows loop still polls its reader-thread queues every 8 ms.
//! - Session-owned strings are duped into `alloc` and freed on replace
//!   (setOwned); per-response suggestion data lives in the response's own
//!   arena, swapped (old freed) in applyResponse.
//! - The loop scratch arena resets every iteration.

const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");
const posix = std.posix;
const c = std.c;

const platform = @import("platform/platform.zig");
const config_mod = @import("config.zig");
const model = @import("spec/model.zig");
const parser = @import("spec/parser.zig");
const filter = @import("spec/filter.zig");
const wisc_registry = @import("spec/wisc_registry.zig");
const suggest_mod = @import("suggest.zig");

/// The ConPTY backend's parent-side helpers (reader-thread stdin, console
/// writes, PEB environment, append-file debug log, tick clocks). Dead
/// import on posix, exactly like platform.zig's backend dispatch.
const win_impl = if (builtin.os.tag == .windows) @import("platform/windows.zig") else {};

// Parallel-worker-owned modules (code against the agreed contract).
const term = @import("term/tracker.zig");
const vt = @import("term/vt.zig");
const ansi = @import("term/ansi.zig");
const render = @import("render.zig");
const history = @import("history.zig");

// Embedded integration scripts, unpacked to the cache dir at startup: the
// same files Go embeds (internal/session/scripts/), via build.zig's assets.
const assets = @import("assets");
const script_bash = assets.bash;
const script_zsh = assets.zsh;
const script_fish = assets.fish;
const script_ps1 = assets.ps1;

/// UI state machine for the popup.
const PopupMode = enum(u8) { hidden, dismissed, visible };

/// Go `editState` — the predicted post-echo line state. `offset` counts
/// CHARACTERS (runes), like the tracker's CursorOffset.
const EditState = struct {
    command: []const u8,
    offset: usize,
};

/// One completion result in the mailbox (Go: suggestResponse over resCh).
const SuggestResponse = struct {
    seq: i64,
    completion: suggest_mod.Completion,
    typed: []const u8,
    arena: *std.heap.ArenaAllocator,
};

/// Result of one async fd read task in the POSIX loop.
const ReadOutcome = struct {
    status: enum { ok, eof, err, canceled } = .err,
    n: usize = 0,
};

/// std.Io.Select union for the POSIX event loop.
const LoopEvent = union(enum) {
    keys: ReadOutcome,
    pty: ReadOutcome,
    wake: ReadOutcome,
    exit: i32,
};

/// One async blocking read (runs on a std.Io.Threaded worker). Cancellation
/// (select deinit) returns error.Canceled, reported as `.canceled`.
fn asyncReadTask(io: std.Io, fd: posix.fd_t, buf: []u8) ReadOutcome {
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    const n = file.readStreaming(io, &.{buf}) catch |err| switch (err) {
        error.EndOfStream => return .{ .status = .eof },
        error.Canceled => return .{ .status = .canceled },
        else => return .{ .status = .err },
    };
    return .{ .status = .ok, .n = n };
}

/// Async child-exit task: blocks in waitpid and returns the shell exit code
/// (signal deaths map to 128+signal, matching Go exitCodeOf).
fn waitChildBlocking(pid: posix.pid_t) i32 {
    var status: c_int = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (c._errno().* != @backingInt(posix.E.INTR)) return 0;
    }
    if (status & 0x7f == 0) return @intCast((status >> 8) & 0xff); // WIFEXITED
    const sig = status & 0x7f;
    if (sig != 0x7f) return @intCast(128 + sig); // WIFSIGNALED
    return 0;
}

/// What the background builder thread publishes (Go: engineReady chan).
const EngineBox = struct {
    registry: *wisc_registry.Registry,
    usage: *history.Store,
    engine: *suggest_mod.Engine,
};

/// One queued byte chunk from a Windows reader thread (posix: poll reads
/// into stack buffers directly). 4 KiB covers both the pty and key paths.
const WinChunk = struct {
    data: [4096]u8 = undefined,
    len: usize = 0,
};

// ================= entry point =================

/// Entry point (Go: session.Run(cfg, shell) in cmd/wis/main.go cmdStart).
/// Performs the interactivity check and builds the tracker at the real
/// terminal geometry, then runs the loop.
pub fn run(alloc: Allocator, cfg: *const config_mod.Config, shell: platform.ShellKind) u8 {
    // alloc (main's arena) is unused: the session allocates from the
    // thread-safe c_allocator — engine/completion worker threads must not
    // touch the caller's single-threaded arena.
    _ = alloc;
    // Go: xterm.GetState(os.Stdin.Fd()) — also the interactivity check.
    if (!platform.isInteractive()) {
        fdWriteAll(2, "wis-zig: start from an interactive terminal\n");
        return 1;
    }
    if (builtin.os.tag == .windows) {
        if (shell == .powershell) {
            fdWriteAll(2, "wis-zig: Windows PowerShell 5.1 is not supported — use --shell pwsh (PowerShell 7) or --shell cmd\n");
            return 1;
        }
        if (shell == .pwsh and lookPath(std.heap.c_allocator, "pwsh") == null) {
            fdWriteAll(2, "wis-zig: PowerShell 7 (pwsh.exe) not found — install PowerShell 7 or use --shell cmd\n");
            return 1;
        }
    }
    var size = platform.Terminal.getSize() catch platform.Size{ .rows = 24, .cols = 80 };
    if (size.cols == 0 or size.rows == 0) size = .{ .rows = 24, .cols = 80 };

    const tracker = term.Tracker.create(std.heap.c_allocator, size.rows, size.cols) catch {
        fdWriteAll(2, "wis-zig: out of memory\n");
        return 1;
    };
    defer tracker.destroy();
    const scanner = ansi.Scanner.init(std.heap.c_allocator);
    var s = Session{
        .alloc = std.heap.c_allocator,
        .cfg = cfg,
        .shell = shell,
        .tracker = tracker,
        .scanner = scanner,
    };
    defer s.scanner.deinit();
    return s.run();
}

pub const Session = struct {
    alloc: Allocator, // thread-safe (c_allocator); owned strings
    cfg: *const config_mod.Config,
    shell: platform.ShellKind,

    tracker: *term.Tracker,
    scanner: ansi.Scanner,
    renderer: render.Renderer = undefined,
    engine: ?*suggest_mod.Engine = null,
    usage: ?*history.Store = null,

    child: ?platform.Child = null,
    old_state: ?platform.SavedState = null,

    // suggestion plumbing
    req_seq: i64 = 0,
    /// typed text the latest in-flight request was for
    pending: []const u8 = "",
    ranked: []model.Suggestion = &.{},
    active_idx: usize = 0,
    ghost_tail: []const u8 = "",
    arg_hint: ?[]const u8 = null,
    hist_rev: i64 = 0,

    popup: PopupMode = .hidden,
    navigated: bool = false, // the user moved into the popup list with next_suggestion
    no_popup: bool = false, // until the next key: a recalled line or a resize
    submitting: bool = false,
    await_echo: bool = false,
    echo_model: ?EditState = null,
    last_typed: []const u8 = "",
    have_result_for: []const u8 = "",

    pre_forward_command: []const u8 = "",
    forwarded_at_ms: i64 = 0,
    stdin_dead: bool = false,
    pty_dead: bool = false,
    exited: bool = false,
    /// Set when the child's wait status arrived (Go: exitCh); -1 until then.
    exit_code: i32 = -1,

    debug_fd: c_int = -2, // -2 unopened, -1 open failed

    // resize recovery
    need_sync: bool = false, // ask the terminal for its cursor row at the next prompt
    need_repaint: bool = false, // leftovers of a popup that was open during the resize
    cursor_queries: usize = 0, // unanswered cursor reports
    query_row: i64 = 0, // the model's cursor row at the latest query

    /// Output staging: the renderer writes erase/draw sequences here,
    /// flushed to stdout once per loop iteration (Go `outBuf bytes.Buffer`).
    out: std.ArrayList(u8) = .empty,
    /// Arena backing ranked/ghost_tail/arg_hint between responses.
    res_arena: ?*std.heap.ArenaAllocator = null,

    // engine builder publish (Go: engineReady chan *suggest.Engine)
    engine_mu: Spin = .{},
    engine_slot: ?*EngineBox = null,
    engine_thread: ?std.Thread = null,

    // completion worker mailbox (Go: resCh chan suggestResponse)
    res_mu: Spin = .{},
    res_slot: ?SuggestResponse = null,

    // completion worker thread (joined at exit)
    completion_thread: ?std.Thread = null,

    // Windows loop plumbing (posix ignores these). Reader threads block in
    // ReadFile and hand chunks over through the queues; the waiter
    // publishes the exit code.
    win_mu: Spin = .{},
    win_pty_chunks: std.ArrayListUnmanaged(WinChunk) = .empty,
    win_key_chunks: std.ArrayListUnmanaged(WinChunk) = .empty,
    /// Windows debug log handle (FILE_APPEND_DATA); null until opened.
    debug_handle: if (builtin.os.tag == .windows) ?std.os.windows.HANDLE else void = if (builtin.os.tag == .windows) null else {},

    // POSIX async-loop wake pipe: engine publish, completion responses and
    // SIGWINCH write one byte; an async task blocks reading it.
    wake_r: c_int = -1,
    wake_w: c_int = -1,
    /// Windows: a completion request started this loop pass (awaitFreshResult).
    just_requested: bool = false,

    // ---- entry point ----

    /// Run executes one wrapped session; it returns the child's exit code.
    ///
    /// KEY: the shell spawns FIRST and the engine (spec index + history +
    /// usage log, ~7-10 ms) builds in the background — time-to-prompt never
    /// waits on completion data. Until the engine publishes, keystrokes pass
    /// through and maybeRequest simply does nothing.
    pub fn run(s: *Session) u8 {
        var size = platform.Terminal.getSize() catch platform.Size{ .rows = 24, .cols = 80 };
        if (size.cols == 0 or size.rows == 0) size = .{ .rows = 24, .cols = 80 };

        s.renderer = render.Renderer.init(.{
            .mode = uiMode(s.cfg),
            .max_suggestions = s.cfg.max_suggestions,
            .use_nerd_font = s.cfg.use_nerd_font,
            .box_border_style = s.cfg.box_border_style,
            .active_background = s.cfg.active_background,
        });

        s.spawnChild(size.rows, size.cols) catch |err| {
            fdWriteAll(2, "wis-zig: shell could not be started: ");
            fdWriteAll(2, @errorName(err));
            fdWriteAll(2, "\n");
            return 1;
        };

        if (builtin.os.tag != .windows) {
            const fds = makeWakePipe() catch |err| {
                fdWriteAll(2, "wis-zig: wake pipe failed: ");
                fdWriteAll(2, @errorName(err));
                fdWriteAll(2, "\n");
                return 1;
            };
            s.wake_r = fds[0];
            s.wake_w = fds[1];
        }
        defer {
            winch_wake_fd.store(-1, .seq_cst);
            if (s.wake_r >= 0) {
                _ = libc_close.close(s.wake_r);
                s.wake_r = -1;
            }
            if (s.wake_w >= 0) {
                _ = libc_close.close(s.wake_w);
                s.wake_w = -1;
            }
        }

        // KEY: completion data (spec index + history + usage log) builds in
        // the background — the shell is already up and the prompt is visible
        // while this runs. The publish check below brings it into the loop.
        s.engine_thread = std.Thread.spawn(.{ .stack_size = worker_stack }, engineBuilder, .{s}) catch null;

        const saved = platform.Terminal.enableRaw() catch null;
        defer if (saved) |sv| platform.Terminal.restore(sv);

        // Blank screen + home so the model (empty at 0,0) matches the
        // terminal and cursor-relative draws stay honest. No ESC[3J:
        // scrollback is the user's, and most terminals keep the cleared
        // screen in it.
        s.writeNow("\x1b[2J\x1b[H");

        if (builtin.os.tag == .windows) {
            return s.runWindows();
        }
        return s.runPosix();
    }

    /// POSIX loop on Zig 0.17 std.Io: std.Io.Select over async blocking
    /// reads of stdin, the pty master and the wake pipe, plus an async
    /// waitpid task for child exit. Nothing polls on a timer: the loop
    /// sleeps until a task completes. Uses std.Io.Threaded (the portable
    /// thread-backed implementation; std.Io.Uring does not compile in
    /// std 0.17.1).
    fn runPosix(s: *Session) u8 {
        // resize passthrough (SIGWINCH; windows polls the console size)
        winch_wake_fd.store(s.wake_w, .seq_cst);
        platform.Terminal.installWinchHandler(onWinch);

        var threaded = std.Io.Threaded.init(s.alloc, .{
            .async_limit = .unlimited,
            .concurrent_limit = .unlimited,
        });
        defer threaded.deinit();
        const io = threaded.io();

        var pty_buf: [4096]u8 = undefined;
        var stdin_buf: [1024]u8 = undefined;
        var wake_buf: [64]u8 = undefined;
        var drain_buf: [4096]u8 = undefined;

        var sel_buf: [8]LoopEvent = undefined;
        var sel = std.Io.Select(LoopEvent).init(io, &sel_buf);
        defer sel.cancelDiscard();

        var keys_armed = false;
        var pty_armed = false;
        var wake_armed = false;
        var exit_armed = false;

        while (true) {
            var tick = std.heap.ArenaAllocator.init(s.alloc);
            defer tick.deinit();
            const ta = tick.allocator();

            if (!keys_armed and !s.stdin_dead) {
                keys_armed = true;
                sel.async(.keys, asyncReadTask, .{ io, posix.STDIN_FILENO, stdin_buf[0..] });
            }
            if (!pty_armed and !s.pty_dead and s.child != null) {
                pty_armed = true;
                sel.async(.pty, asyncReadTask, .{ io, s.child.?.master, pty_buf[0..] });
            }
            if (!wake_armed and s.wake_r >= 0) {
                wake_armed = true;
                sel.async(.wake, asyncReadTask, .{ io, @as(posix.fd_t, @intCast(s.wake_r)), wake_buf[0..] });
            }
            if (!exit_armed and s.child != null and !s.exited) {
                exit_armed = true;
                sel.async(.exit, waitChildBlocking, .{s.child.?.pid});
            }

            const ev = sel.await() catch return 1;

            switch (ev) {
                .keys => |outcome| {
                    keys_armed = false;
                    switch (outcome.status) {
                        .ok => s.handleKeys(ta, stdin_buf[0..outcome.n]),
                        .eof, .err => s.stdin_dead = true,
                        .canceled => {},
                    }
                },
                .pty => |outcome| {
                    pty_armed = false;
                    switch (outcome.status) {
                        .ok => s.handlePTY(pty_buf[0..outcome.n]),
                        .eof, .err => s.pty_dead = true,
                        .canceled => {},
                    }
                },
                .wake => |outcome| {
                    wake_armed = false;
                    _ = outcome;
                },
                .exit => |code| {
                    exit_armed = false;
                    s.exit_code = code;
                    s.exited = true;
                    s.drain(&drain_buf);
                },
            }

            if (winch_pending.swap(false, .seq_cst)) {
                // resize passthrough
                if (platform.Terminal.getSize()) |ws| {
                    if (s.child) |*ch| ch.resize(ws) catch {};
                    s.resize(ws.rows, ws.cols);
                } else |_| {}
            }

            // Engine published from the background builder; from here on
            // completion is available.
            s.publishEngineIfReady();

            // completion result mailbox (Go: case res := <-resCh)
            s.takeResponse();

            // suggestion work first so its UI bytes flush in the same write.
            s.maybeRequest();
            s.syncCursor();
            s.writeBuf();

            if (s.exit_code >= 0) {
                s.restoreTerminal();
                if (s.engine_thread) |t| t.join();
                if (s.completion_thread) |t| t.join();
                return @intCast(s.exit_code & 0xff);
            }
        }
    }

    /// Windows loop (WINDOWS-PLAN.md IO map): console stdin and ConPTY
    /// output cannot be polled like fds, so reader threads block in
    /// ReadFile, hand chunks through queues and wake the loop; the waiter
    /// publishes the exit code; the console size is polled every 250 ms
    /// (no SIGWINCH).
    fn runWindows(s: *Session) u8 {
        win_impl.initLoopWaker();
        _ = std.Thread.spawn(.{ .stack_size = reader_stack }, windowsPtyReader, .{s}) catch null;
        _ = std.Thread.spawn(.{ .stack_size = reader_stack }, windowsKeyReader, .{s}) catch null;
        _ = std.Thread.spawn(.{ .stack_size = reader_stack }, windowsWaiter, .{s}) catch null;

        var last_size = platform.Size{ .rows = 0, .cols = 0 };
        var last_poll_ms: i64 = monoMs() - 1000; // poll immediately once

        while (true) {
            var tick = std.heap.ArenaAllocator.init(s.alloc);
            defer tick.deinit();
            const ta = tick.allocator();

            win_impl.waitLoop(250);

            // console size poll (Go: the resizeSignal goroutine's poller)
            const now = monoMs();
            if (now -% last_poll_ms >= 250) {
                last_poll_ms = now;
                if (platform.Terminal.getSize()) |ws| {
                    if (last_size.cols != 0 and (ws.cols != last_size.cols or ws.rows != last_size.rows)) {
                        if (s.child) |*ch| ch.resize(ws) catch {};
                        s.resize(ws.rows, ws.cols);
                    }
                    last_size = ws;
                } else |_| {}
            }

            // pty queue -> tracker/renderer (Go: the ptys reader goroutine)
            while (s.popWinChunk(&s.win_pty_chunks)) |chunk| {
                if (chunk.len > 0) s.handlePTY(chunk.data[0..chunk.len]);
            }

            // key queue -> interceptor (Go: the keys reader goroutine)
            while (s.popWinChunk(&s.win_key_chunks)) |chunk| {
                if (chunk.len > 0) s.handleKeys(ta, chunk.data[0..chunk.len]);
            }

            // Engine published from the background builder; from here on
            // completion is available.
            s.publishEngineIfReady();

            // completion result mailbox (Go: case res := <-resCh)
            s.takeResponse();

            // child exit: drain the exited pty briefly (Go: exitCh case).
            // exit_code is stored BEFORE exited, under the same lock.
            {
                s.win_mu.lock();
                const exited = s.exited;
                s.win_mu.unlock();
                if (exited) s.drainWindows();
            }

            // suggestion work first so its UI bytes flush in the same write.
            s.maybeRequest();
            s.awaitFreshResult();
            s.syncCursor();
            s.writeBuf();

            {
                s.win_mu.lock();
                const code = s.exit_code;
                s.win_mu.unlock();
                if (code >= 0) {
                    s.restoreTerminal();
                    if (s.engine_thread) |t| t.join();
                    if (s.completion_thread) |t| t.join();
                    return @intCast(code & 0xff);
                }
            }
        }
    }

    /// drainWindows flushes the pty queue for up to 300 ms so exit-screen
    /// text (motd, last prints) reaches the user (Go: Session.drain).
    fn drainWindows(s: *Session) void {
        const deadline = monoMs() + 300;
        while (monoMs() < deadline) {
            var got_any = false;
            while (s.popWinChunk(&s.win_pty_chunks)) |chunk| {
                got_any = true;
                if (chunk.len > 0) s.handlePTY(chunk.data[0..chunk.len]);
            }
            s.writeBuf();
            if (!got_any) win_impl.sleepTick();
        }
    }

    /// Pops the front chunk (caller-owned copy); null when the queue is
    /// empty. The lock is a nanosecond critical section (orderedRemove).
    fn popWinChunk(s: *Session, q: *std.ArrayListUnmanaged(WinChunk)) ?WinChunk {
        s.win_mu.lock();
        defer s.win_mu.unlock();
        if (q.items.len == 0) return null;
        return q.orderedRemove(0);
    }

    // ---- pty / child plumbing ----

    /// drain reads the exited child's remaining output for up to 300 ms so
    /// exit-screen text (motd, last prints) reaches the user.
    fn drain(s: *Session, buf: []u8) void {
        const ch = s.child orelse return;
        var waited_ms: i64 = 0;
        while (waited_ms < 300) {
            var pfd = [1]posix.pollfd{.{ .fd = ch.master, .events = posix.POLL.IN, .revents = 0 }};
            const ready = posix.poll(&pfd, 20) catch 0;
            waited_ms += 20;
            if (ready == 0) continue;
            const n = posix.read(ch.master, buf) catch return; // EIO
            if (n == 0) return;
            s.handlePTY(buf[0..n]);
            s.writeBuf();
        }
    }

    // ---- output ----

    fn writeBuf(s: *Session) void {
        if (s.out.items.len > 0) {
            // KEY: synchronized output (DEC 2026): the terminal shows the
            // whole batch (echo + popup erase/redraw) at once, never a
            // half-drawn box. Terminals without it ignore the mode.
            // Full-screen apps get their bytes untouched.
            //
            // KEY: one write per frame. Split into start / bytes / end, the
            // Windows console takes the lone start as "hold painting" and
            // shows the frame a paint later (~15.6 ms per keystroke).
            if (s.tracker.terminalAppActive()) {
                fdWriteAll(1, s.out.items);
            } else if (std.mem.concat(s.alloc, u8, &.{ "\x1b[?2026h", s.out.items, "\x1b[?2026l" })) |frame| {
                defer s.alloc.free(frame);
                fdWriteAll(1, frame);
            } else |_| {
                fdWriteAll(1, s.out.items); // OOM: unsynchronized beats nothing
            }
            // KEY: truncate after writing — a flush that leaves the bytes in
            // the buffer makes the next writeBuf re-emit them (doubled output).
            s.out.clearRetainingCapacity();
        }
    }

    fn writeNow(s: *Session, b: []const u8) void {
        _ = s;
        fdWriteAll(1, b);
    }

    // ---- input handling ----

    /// handlePTY processes one output chunk from the wrapped shell.
    fn handlePTY(s: *Session, chunk: []const u8) void {
        if (envVal("WIS_DUMP_BYTES")) |path| {
            if (path.len > 0) dumpBytes(path, chunk);
        }
        const stripped = stripWin32InputMode(s.alloc, chunk) catch null;
        defer if (stripped) |b| s.alloc.free(b);
        const scan = s.scanner.scanOrdered(stripped orelse chunk) catch return;
        const clean = scan.bytes;
        const events = scan.events;
        s.tracker.feedOrdered(clean, events) catch {};
        if (clean.len > 0) {
            // erase-then-forward: our UI must never sit on top of new output.
            // KEY: the model has already taken this chunk, so it can tell
            // when the output left the popup's rows alone (the echo of a
            // typed key): then the popup stays up and the next result
            // redraws it in place, instead of a blank frame per keystroke.
            if (s.renderer.popupIntact(s.tracker)) {
                s.renderer.clearGhost(s.alloc, &s.out) catch {};
            } else {
                s.renderer.clear(s.alloc, &s.out) catch {};
            }
            s.out.appendSlice(s.alloc, clean) catch {};
        }

        var prompt_start = false;
        var prompt_end = false;
        for (events) |ev| {
            switch (ev.event.kind) {
                'S' => prompt_start = true,
                'E' => prompt_end = true,
                'C' => {
                    // nothing extra: tracker records cwd
                },
                else => {},
            }
        }
        if (prompt_start) {
            // A new prompt: reset per-command UI state.
            s.popup = .hidden;
            s.submitting = false;
            s.await_echo = false;
            s.clearEchoModel();
            s.ranked = &.{};
            s.ghost_tail = "";
            s.arg_hint = null;
            if (s.usage) |u| s.hist_rev = u.refreshReload(s.hist_rev) catch s.hist_rev;
            s.setOwned(&s.last_typed, "");
            s.setOwned(&s.have_result_for, "");
            // drop any unapplied response arena (stale results die here)
            s.res_mu.lock();
            if (s.res_slot) |slot| {
                slot.arena.deinit();
                s.alloc.destroy(slot.arena);
                s.res_slot = null;
            }
            s.res_mu.unlock();
            s.dropResponseArena();
        }
        // Go keeps promptEnd (`_ = promptEnd`) — nothing acts on it yet.
    }

    /// resize follows a terminal size change.
    ///
    /// KEY: the terminal reflowed its content before we hear about it, so a
    /// popup that was open may have wrapped and its rows moved: it can't be
    /// erased in place, the screen is repainted from the model instead.
    fn resize(s: *Session, rows: usize, cols: usize) void {
        // The model knows every visible row unless scrollback rows come back
        // in; narrowing only pushes rows out.
        const scr = s.tracker.screen();
        const all_known = !scr.scrolled_off or (cols < scr.cols() and rows <= scr.rows());
        s.renderer.clearGhost(s.alloc, &s.out) catch {};
        s.need_repaint = s.need_repaint or s.renderer.popupVisible();
        s.renderer.forgetPopup(s.alloc);
        s.popup = .hidden;
        s.no_popup = true; // no flicker while the window is being dragged
        s.tracker.resize(rows, cols) catch {};
        if (all_known and s.need_repaint) {
            s.tracker.screen().repaint(s.alloc, &s.out) catch {};
        }
        s.need_sync = true; // always: a new query voids the replies still under way
    }

    /// syncCursor asks the terminal where its cursor really is. Terminals
    /// differ in what a resize scrolls, and a wrong row makes the popup cover
    /// the wrong lines. Only at a prompt: a running program may own the
    /// replies.
    fn syncCursor(s: *Session) void {
        if (!s.need_sync or s.tracker.terminalAppActive() or !s.tracker.hasPromptAnchor()) {
            return;
        }
        s.need_sync = false;
        s.cursor_queries += 1;
        s.query_row = @intCast(s.tracker.state().cursor_row);
        s.out.appendSlice(s.alloc, "\x1b[6n") catch {};
    }

    /// takeCursorReport consumes the reply to syncCursor from the key stream.
    fn takeCursorReport(s: *Session, tick: Allocator, kb: []const u8) []const u8 {
        if (s.cursor_queries == 0) {
            return kb;
        }
        const rep = findCursorReport(kb) orelse return kb;
        s.cursor_queries -= 1;
        if (s.cursor_queries == 0) { // older replies describe an older size
            s.tracker.syncRow(rep.row - 1 - s.query_row) catch {};
            if (s.need_repaint) {
                s.tracker.screen().repaint(s.alloc, &s.out) catch {};
            }
        }
        return std.mem.concat(tick, u8, &.{ kb[0..rep.start], kb[rep.end..] }) catch "";
    }

    /// handleKeys processes one stdin chunk.
    fn handleKeys(s: *Session, tick: Allocator, chunk: []const u8) void {
        const kb = s.takeCursorReport(tick, chunk);
        if (kb.len == 0) {
            return;
        }
        if (s.tracker.terminalAppActive()) {
            // Full-screen app owns the terminal: raw passthrough.
            s.writePty(kb);
            return;
        }
        if (s.tracker.wantsFallbackAnchor()) {
            s.tracker.setFallbackAnchor();
        }
        const units = splitKeys(tick, kb) catch return;
        for (units) |unit| {
            s.handleKey(tick, unit);
        }
    }

    fn handleKey(s: *Session, tick: Allocator, kb: []const u8) void {
        if (s.tracker.state().command.len == 0 and s.submitting) {
            s.submitting = false;
        }

        // KEY: focus reports (ConPTY turns on ?1004 at start) are not keys:
        // pass them to the shell untouched, or a click outside the window
        // would hide the popup and send the next Tab to the shell.
        if (std.mem.eql(u8, kb, "\x1b[I") or std.mem.eql(u8, kb, "\x1b[O")) {
            if (s.child) |*ch| _ = ch.write(kb) catch {};
            return;
        }

        // ghost accept: right/end/ctrl-e with a pending ghost
        if (uiMode(s.cfg) != .popup and s.ghost_tail.len > 0 and isGhostAccept(kb)) {
            s.insertTail(tick, s.ghost_tail);
            s.ghost_tail = "";
            s.popup = .hidden;
            return;
        }

        // popup bindings while visible
        if (s.popup == .visible) {
            if (s.cfg.bindings.matches("next_suggestion", kb)) {
                s.navigated = true;
                if (s.ranked.len > 0 and s.active_idx < s.ranked.len - 1) {
                    s.active_idx += 1;
                    s.redrawUI();
                }
                return;
            } else if (s.navigated and s.cfg.bindings.matches("previous_suggestion", kb)) {
                if (s.active_idx > 0) {
                    s.active_idx -= 1;
                    s.redrawUI();
                }
                return;
            } else if (s.cfg.bindings.matches("accept_suggestion", kb)) {
                if (s.active_idx < s.ranked.len) {
                    s.acceptRanked(tick, s.active_idx);
                    return;
                }
                // index out of range: falls through to forwarding
            } else if (s.cfg.bindings.matches("dismiss_suggestions", kb)) {
                s.popup = .dismissed;
                s.renderer.clear(s.alloc, &s.out) catch {};
                s.ghost_tail = "";
                // KEY: the shell must not see this Esc: readline would take it
                // as the Meta prefix of the next key (Up then types "[A").
                return;
            } else if (std.mem.eql(u8, kb, "\r") or (kb.len == 1 and kb[0] == 0x03)) {
                s.popup = .hidden;
                // fall through to forwarding
            } else {
                s.popup = .hidden;
                // fall through
            }
        }

        // forward to the shell
        //
        // KEY: a line recalled from history opens no popup, or the popup would
        // capture the next Up/Down and history would stop at that line.
        s.no_popup = isHistoryKey(kb);
        s.need_repaint = false;
        // The popup stays up while typing (the next result redraws it in
        // place); it goes when the line is submitted or a history line
        // comes back.
        if (s.no_popup or std.mem.indexOfAny(u8, kb, "\r\n") != null or std.mem.indexOfScalar(u8, kb, 0x03) != null) {
            s.renderer.clear(s.alloc, &s.out) catch {};
        } else {
            s.renderer.clearGhost(s.alloc, &s.out) catch {};
        }
        s.ghost_tail = "";
        s.await_echo = true;
        s.setEchoModel(s.modelEdit(tick, kb));
        if (std.mem.indexOfAny(u8, kb, "\r\n") != null or (kb.len == 1 and kb[0] == 0x03)) {
            s.submitting = true;
            s.recordUsage();
        }
        s.writePty(kb);
    }

    /// modelEdit predicts the post-echo line state for common keys; null means
    /// "unknown, release the gate on any observed change".
    ///
    /// KEY: when several keys are forwarded before any echo arrives (paste,
    /// fast typing), each prediction must CHAIN onto the pending model —
    /// rebuilding from the observed state each time predicts only the last
    /// key and the gate never releases.
    fn modelEdit(s: *Session, tick: Allocator, kb: []const u8) ?EditState {
        var cmd: []const u21 = &.{};
        var off: usize = 0;
        if (s.echo_model) |m| {
            cmd = decodeRunes(tick, m.command) catch return null;
            off = m.offset;
        } else {
            const st = s.tracker.state();
            cmd = decodeRunes(tick, st.command) catch return null;
            off = @min(st.cursor_offset, cmd.len);
        }
        if (kb.len == 1) {
            switch (kb[0]) {
                0x7f, 0x08 => { // backspace
                    if (off > 0) {
                        cmd = concatRunes(tick, cmd[0 .. off - 1], cmd[off..]) catch return null;
                        off -= 1;
                    }
                    return .{ .command = encodeRunes(tick, cmd) catch return null, .offset = off };
                },
                0x15 => { // ctrl-u kill line
                    return .{ .command = encodeRunes(tick, cmd[off..]) catch return null, .offset = 0 };
                },
                0x01 => { // ctrl-a
                    return .{ .command = encodeRunes(tick, cmd) catch return null, .offset = 0 };
                },
                0x05 => { // ctrl-e
                    return .{ .command = encodeRunes(tick, cmd) catch return null, .offset = cmd.len };
                },
                else => {
                    if (kb[0] >= 0x20 and kb[0] != 0x7f) {
                        // printable ascii: echo advances the line
                        const ins = [_]u21{@as(u21, kb[0])};
                        cmd = insertRunes(tick, cmd, off, &ins) catch return null;
                        return .{ .command = encodeRunes(tick, cmd) catch return null, .offset = off + 1 };
                    }
                },
            }
        }
        if (std.mem.startsWith(u8, kb, "\x1b[C")) { // right arrow
            if (off < cmd.len) {
                off += 1;
            }
            return .{ .command = encodeRunes(tick, cmd) catch return null, .offset = off };
        }
        if (std.mem.startsWith(u8, kb, "\x1b[D")) { // left arrow
            if (off > 0) {
                off -= 1;
            }
            return .{ .command = encodeRunes(tick, cmd) catch return null, .offset = off };
        }
        if (kb[0] == 0x1b and kb.len == 1) {
            // lone ESC: no-op
            return .{ .command = encodeRunes(tick, cmd) catch return null, .offset = off };
        }
        // multi-byte printable utf-8
        if (kb.len > 1 and kb[0] >= 0x20 and !std.mem.startsWith(u8, kb, "\x1b")) {
            const ins = decodeRunes(tick, kb) catch return null;
            cmd = insertRunes(tick, cmd, off, ins) catch return null;
            return .{ .command = encodeRunes(tick, cmd) catch return null, .offset = off + ins.len };
        }
        return null;
    }

    /// echoResolved checks whether the shell finished echoing the last key.
    fn echoResolved(s: *Session) bool {
        if (!s.await_echo) {
            return true;
        }
        const st = s.tracker.state();
        if (s.echo_model) |m| {
            if (std.mem.eql(u8, st.command, m.command) and st.cursor_offset == m.offset) {
                s.await_echo = false;
                s.clearEchoModel();
                return true;
            }
            // The shell echoed something OTHER than the prediction (a redraw,
            // a fish abbreviation, completion widgets). Release when the
            // observed line moved past the pre-forward snapshot, or when the
            // model is long stale — never wedge the gate on a wrong guess.
            if (!std.mem.eql(u8, st.command, s.pre_forward_command) or
                monoMs() -% s.forwarded_at_ms > 250)
            {
                s.await_echo = false;
                s.clearEchoModel();
                return true;
            }
            return false;
        }
        // unknown key: any change to the line releases the gate
        if (!std.mem.eql(u8, st.command, s.pre_forward_command)) {
            s.await_echo = false;
            return true;
        }
        return monoMs() -% s.forwarded_at_ms > 150;
    }

    /// insertTail writes an accepted tail to the PTY (accept = synthetic input).
    fn insertTail(s: *Session, tick: Allocator, tail: []const u8) void {
        s.renderer.clearGhost(s.alloc, &s.out) catch {};
        if (s.child) |*ch| _ = ch.write(tail) catch {};
        s.tracker.noteKey();
        s.preForwardSnapshot();
        s.await_echo = true;
        const st = s.tracker.state();
        var cmd = decodeRunes(tick, st.command) catch return;
        const off = @min(st.cursor_offset, cmd.len);
        const ins = decodeRunes(tick, tail) catch return;
        cmd = insertRunes(tick, cmd, off, ins) catch return;
        s.setEchoModel(.{ .command = encodeRunes(tick, cmd) catch return, .offset = off + ins.len });
    }

    /// preForwardSnapshot records the line the shell is about to echo
    /// (Go: the tail of `s.write`).
    fn preForwardSnapshot(s: *Session) void {
        s.setOwned(&s.pre_forward_command, s.tracker.state().command);
        s.forwarded_at_ms = monoMs();
    }

    /// acceptRanked inserts the selected popup suggestion plus a trailing
    /// space (unless it is a folder or carries a {cursor} marker).
    fn acceptRanked(s: *Session, tick: Allocator, idx: usize) void {
        if (idx >= s.ranked.len) {
            return;
        }
        const sugg = s.ranked[idx];
        const typed = s.tracker.commandBeforeCursor();
        var insert: []const u8 = sugg.name;
        if (sugg.insert_value) |iv| {
            insert = iv;
        }
        if (sugg.external or sugg.suggestion_type == .file or sugg.suggestion_type == .folder) {
            insert = quoteFor(tick, insert, s.shell);
        }
        // strip the typed partial: replacement, not append
        var partial: []const u8 = "";
        const toks = parser.parseCommandFor(tick, typed, engineFlavor(s.shell)) catch &.{};
        if (toks.len > 0 and !toks[toks.len - 1].complete) {
            partial = toks[toks.len - 1].token;
        }
        if (partial.len > 0 and ciHasPrefix(insert, partial)) {
            insert = insert[partial.len..];
        }
        if (sugg.suggestion_type == .folder or std.mem.indexOf(u8, insert, "{cursor}") != null) {
            // no trailing space for folders / cursor placements
        } else {
            insert = std.mem.concat(tick, u8, &.{ insert, " " }) catch insert;
        }
        if (std.mem.indexOf(u8, insert, "{cursor}")) |i| {
            var caret: usize = 0;
            if (decodeRunes(tick, insert[i + "{cursor}".len ..])) |rest| {
                caret = rest.len;
            } else |_| {}
            const without = replaceAll(tick, insert, "{cursor}", "") catch insert;
            insert = std.mem.concat(tick, u8, &.{ without, leftArrows(tick, caret) }) catch without;
        }
        insert = stripControl(tick, insert) catch insert;
        s.popup = .hidden;
        s.insertTail(tick, insert);
    }

    fn recordUsage(s: *Session) void {
        const line = s.tracker.state().command;
        if (std.mem.trim(u8, line, " \t\r\n").len == 0) {
            return;
        }
        if (s.usage) |u| u.recordExecution(line, s.tracker.cwdValue()) catch {};
    }

    // ---- suggestion plumbing ----

    /// maybeRequest schedules completion work when the tracked line changed.
    fn maybeRequest(s: *Session) void {
        if (s.engine == null) { // engine still building in the background
            return;
        }
        if (s.tracker.terminalAppActive() or !s.tracker.hasPromptAnchor()) {
            s.debug("skip: terminalApp={} anchor={}", .{ s.tracker.terminalAppActive(), s.tracker.hasPromptAnchor() });
            return;
        }
        if (s.submitting) {
            s.debug("skip: submitting", .{});
            return;
        }
        if (!s.echoResolved()) {
            const st = s.tracker.state();
            s.debug("skip: awaiting echo (model={s} off={d} observed={s} off={d})", .{
                editCmd(s.echo_model), editOff(s.echo_model), st.command, st.cursor_offset,
            });
            return;
        }
        const typed = s.tracker.commandBeforeCursor();
        if (std.mem.eql(u8, typed, s.have_result_for)) {
            return; // request already in flight or answered for this exact text
        }
        if (std.mem.trim(u8, typed, " \t\r\n").len == 0) {
            s.setOwned(&s.last_typed, typed);
            // empty is an answer too — no re-request loop
            s.setOwned(&s.have_result_for, typed);
            s.ranked = &.{};
            s.ghost_tail = "";
            s.arg_hint = null;
            s.popup = .hidden;
            s.renderer.clear(s.alloc, &s.out) catch {};
            return;
        }
        s.setOwned(&s.last_typed, typed);
        s.setOwned(&s.have_result_for, typed);
        s.debug("request: typed={s} cursorCol={d}", .{ typed, s.tracker.state().cursor_col });
        s.requestComplete(typed, s.tracker.cwdValue());
    }

    /// requestComplete spawns the completion worker (Go: a goroutine per
    /// request; here one thread, replaced per request, joined at exit).
    fn requestComplete(s: *Session, line: []const u8, cwd: []const u8) void {
        s.req_seq += 1;
        const seq = s.req_seq;
        s.setOwned(&s.pending, line);
        // worker args are duped: the caller's tick arena dies this iteration
        const line_copy = s.alloc.dupe(u8, line) catch return;
        const cwd_copy = (if (builtin.os.tag == .windows) msysToWindows(s.alloc, cwd) else s.alloc.dupe(u8, cwd)) catch {
            s.alloc.free(line_copy);
            return;
        };
        if (builtin.os.tag == .windows) s.just_requested = true;
        const t = std.Thread.spawn(.{ .stack_size = worker_stack }, completionWorker, .{ s, seq, line_copy, cwd_copy }) catch {
            // spawn failed (quota): complete inline — blocks the loop once
            completionWorker(s, seq, line_copy, cwd_copy);
            return;
        };
        if (s.completion_thread) |old| old.join();
        s.completion_thread = t;
    }

    /// Writes one byte to the wake pipe (non-blocking, safe from a signal
    /// handler and from background threads working on this Session).
    fn wakePipeWrite(s: *Session) void {
        if (builtin.os.tag == .windows) return win_impl.wakeLoop();
        wakeFdWrite(s.wake_w);
    }

    /// awaitFreshResult gives a request made this pass a moment to answer,
    /// so its popup goes out in the same write as the echo that caused it.
    ///
    /// KEY (Windows): the pseudo-console paints at most once per ~15.6 ms;
    /// written apart, echo and popup land in two paints and the popup shows
    /// a frame late. A result usually takes well under a millisecond; a
    /// slow one (generators) holds the echo back 4 ms at most.
    fn awaitFreshResult(s: *Session) void {
        if (!s.just_requested) return;
        s.just_requested = false;
        win_impl.armLoop(4);
        while (true) {
            s.res_mu.lock();
            const ready = s.res_slot != null;
            s.res_mu.unlock();
            if (ready or win_impl.waitLoopArmed()) break;
        }
        s.takeResponse();
        // a wake taken here may have been for new output: look again
        win_impl.wakeLoop();
    }

    fn completionWorker(s: *Session, seq: i64, line: []const u8, cwd: []const u8) void {
        defer {
            s.alloc.free(line);
            s.alloc.free(cwd);
        }
        // cwd drives generators and path templates (Go Completion(line, cwd))
        const arena_box = s.alloc.create(std.heap.ArenaAllocator) catch return;
        arena_box.* = std.heap.ArenaAllocator.init(s.alloc);
        var failed = false;
        var completion = suggest_mod.Completion{};
        if (s.engine) |eng| {
            completion = eng.completionCwd(arena_box.allocator(), line, cwd) catch blk: {
                failed = true;
                break :blk suggest_mod.Completion{};
            };
        } else {
            failed = true;
        }
        if (failed) {
            arena_box.deinit();
            s.alloc.destroy(arena_box);
            return;
        }
        const typed_copy = arena_box.allocator().dupe(u8, line) catch {
            arena_box.deinit();
            s.alloc.destroy(arena_box);
            return;
        };
        s.res_mu.lock();
        s.res_slot = .{ .seq = seq, .completion = completion, .typed = typed_copy, .arena = arena_box };
        s.res_mu.unlock();
        s.wakePipeWrite();
    }

    /// takeResponse drains the completion mailbox onto the main loop
    /// (Go: `case res := <-resCh: s.applyResponse(res)`).
    fn takeResponse(s: *Session) void {
        s.res_mu.lock();
        const slot = s.res_slot;
        s.res_slot = null;
        s.res_mu.unlock();
        if (slot) |res| s.applyResponse(res);
    }

    fn applyResponse(s: *Session, res: SuggestResponse) void {
        if (res.seq != s.req_seq) {
            s.debug("drop stale response seq={d} want={d}", .{ res.seq, s.req_seq });
            res.arena.deinit();
            s.alloc.destroy(res.arena);
            return; // stale
        }
        // From here the response's arena backs everything we publish.
        const arena = res.arena.allocator();
        s.debug("response: {d} suggestions, active={}", .{ res.completion.suggestions.len, res.completion.active_token != null });
        s.ranked = res.completion.suggestions;
        s.arg_hint = res.completion.argument_description;
        s.active_idx = 0;
        s.navigated = false;
        if (s.ranked.len == 0) {
            s.ghost_tail = s.histTail(arena, res.typed) orelse "";
            if (s.ghost_tail.len == 0) {
                s.renderer.clear(s.alloc, &s.out) catch {};
                s.popup = .hidden;
            }
        } else {
            const top = s.ranked[0];
            var partial: []const u8 = "";
            var hist_only = false;
            if (res.completion.active_token) |t| {
                partial = t.token;
            } else if (!endsWithSpace(res.typed)) {
                hist_only = true;
            }
            if (hist_only) {
                s.ghost_tail = s.histTail(arena, res.typed) orelse "";
                s.swapResponseArena(res.arena);
                return;
            }
            var name = top.name;
            if (top.match_name) |m| {
                name = m;
            }
            const tail = filter.ciTail(arena, name, partial) catch null;
            s.ghost_tail = tail orelse (s.histTail(arena, res.typed) orelse "");
        }
        s.swapResponseArena(res.arena);
        s.redrawUI();
    }

    /// swapResponseArena frees the previous response's arena once the new
    /// response's data is published into session fields.
    fn swapResponseArena(s: *Session, new_arena: *std.heap.ArenaAllocator) void {
        if (s.res_arena) |old| {
            old.deinit();
            s.alloc.destroy(old);
        }
        s.res_arena = new_arena;
    }

    fn dropResponseArena(s: *Session) void {
        if (s.res_arena) |old| {
            old.deinit();
            s.alloc.destroy(old);
            s.res_arena = null;
        }
    }

    /// histTail returns the store's best tail, duped into the response arena
    /// (the store may reload on a revision bump and free its own strings).
    fn histTail(s: *Session, arena: Allocator, line: []const u8) ?[]const u8 {
        if (std.mem.trim(u8, line, " \t\r\n").len == 0) {
            return null;
        }
        const tail = s.usage.?.bestTail(line) orelse return null;
        return arena.dupe(u8, tail) catch null;
    }

    fn redrawUI(s: *Session) void {
        if (s.tracker.terminalAppActive() or !s.tracker.cursorAtCommandEnd()) {
            const st0 = s.tracker.state();
            s.debug("redraw skipped: atEnd={} command={s} off={d} ghost={s}", .{
                s.tracker.cursorAtCommandEnd(), st0.command, st0.cursor_offset, s.ghost_tail,
            });
            s.renderer.clear(s.alloc, &s.out) catch {};
            return;
        }
        const st = s.tracker.state();
        const mode = uiMode(s.cfg);

        // ghost half (ghost + hybrid)
        if (mode != .popup and s.ghost_tail.len > 0) {
            s.renderer.clearGhost(s.alloc, &s.out) catch {};
            s.renderer.drawGhost(s.alloc, &s.out, s.ghost_tail, st.cursor_col, s.tracker.screen().cols()) catch {};
        } else {
            s.renderer.clearGhost(s.alloc, &s.out) catch {};
        }

        // popup half (popup + hybrid)
        if (mode != .ghost and s.ranked.len > 0 and s.popup != .dismissed and !s.no_popup) {
            s.popup = .visible; // fresh results re-arm the popup
            s.renderer.drawPopup(s.alloc, &s.out, s.tracker, s.ranked, @intCast(s.active_idx), s.arg_hint, s.wordStartCol()) catch {};
        } else if (s.ranked.len == 0) {
            s.renderer.clear(s.alloc, &s.out) catch {};
        }
    }

    /// wordStartCol is the screen column where the word before the cursor
    /// starts (the cursor itself after a space): the popup's anchor.
    fn wordStartCol(s: *Session) usize {
        const typed = s.tracker.commandBeforeCursor();
        const start = if (std.mem.lastIndexOfAny(u8, typed, " \t")) |i| i + 1 else 0;
        var cells: usize = 0;
        var it = (std.unicode.Utf8View.init(typed[start..]) catch return s.tracker.state().cursor_col).iterator();
        while (it.nextCodepoint()) |cp| cells += vt.runeWidth(cp);
        const col = s.tracker.state().cursor_col;
        return if (cells > col) 0 else col - cells;
    }

    /// restoreTerminal runs once the shell exited: erase our popup/ghost,
    /// then a soft reset (DECSTR: colours, cursor visibility, key modes,
    /// margins). Not RIS: that also wipes the screen and scrollback.
    fn restoreTerminal(s: *Session) void {
        s.renderer.clear(s.alloc, &s.out) catch {};
        s.writeBuf();
        s.writeNow("\x1b[!p");
    }

    /// writePty forwards bytes to the wrapped shell and snapshots the line
    /// for the echo gate (Go: `s.write(s.pty, kb)`).
    fn writePty(s: *Session, b: []const u8) void {
        if (s.child) |*ch| _ = ch.write(b) catch {};
        s.tracker.noteKey();
        s.setOwned(&s.pre_forward_command, s.tracker.state().command);
        s.forwarded_at_ms = monoMs();
    }

    // ---- owned-string helpers (Go: GC; Zig: dupe + free on replace) ----

    fn setOwned(s: *Session, field: *[]const u8, val: []const u8) void {
        if (field.len > 0) s.alloc.free(field.*);
        if (val.len == 0) {
            field.* = "";
            return;
        }
        field.* = s.alloc.dupe(u8, val) catch "";
    }

    fn setEchoModel(s: *Session, m: ?EditState) void {
        s.clearEchoModel();
        if (m) |edit| {
            if (s.alloc.dupe(u8, edit.command)) |owned| {
                s.echo_model = .{ .command = owned, .offset = edit.offset };
            } else |_| {
                s.echo_model = null;
            }
        }
    }

    fn clearEchoModel(s: *Session) void {
        if (s.echo_model) |m| {
            if (m.command.len > 0) s.alloc.free(m.command);
            s.echo_model = null;
        }
    }

    // ---- engine publish (Go: engineReady channel) ----

    fn publishEngineIfReady(s: *Session) void {
        s.engine_mu.lock();
        const box = s.engine_slot;
        s.engine_slot = null;
        s.engine_mu.unlock();
        if (box) |b| {
            s.engine = b.engine;
            s.usage = b.usage;
            s.hist_rev = b.usage.revision();
        }
    }

    // ---- spawn ----

    /// spawnChild starts the shell under a PTY with the integration applied.
    fn spawnChild(s: *Session, rows: u16, cols: u16) !void {
        try spawnChildImpl(s, rows, cols);
    }

    // ---- debug ----

    /// debug logs to $WIS_DEBUG when set — the live-session triage tool.
    /// KEY: the handle is opened once; each line is a single write.
    /// Opening the file per line perturbs loop timing enough to mask
    /// races.
    fn debug(s: *Session, comptime fmt: []const u8, args: anytype) void {
        const path = envVal("WIS_DEBUG") orelse return;
        if (path.len == 0) return;
        if (builtin.os.tag == .windows) {
            if (s.debug_handle == null) {
                s.debug_handle = win_impl.openAppend(s.alloc, path) catch null;
            }
            const h = s.debug_handle orelse return;
            var line_buf: [1024]u8 = undefined;
            var off = debugLinePrefix(&line_buf);
            const body = std.fmt.bufPrint(line_buf[off..], fmt, args) catch return;
            off += body.len;
            if (off < line_buf.len) {
                line_buf[off] = '\n';
                off += 1;
            }
            win_impl.writeAppend(h, line_buf[0..off]);
            return;
        }
        if (s.debug_fd == -2) {
            s.debug_fd = openAppend(path) catch -1;
        }
        if (s.debug_fd < 0) return;
        var line_buf: [1024]u8 = undefined;
        var off = debugLinePrefix(&line_buf);
        const body = std.fmt.bufPrint(line_buf[off..], fmt, args) catch return;
        off += body.len;
        if (off < line_buf.len) {
            line_buf[off] = '\n';
            off += 1;
        }
        _ = c.write(s.debug_fd, line_buf[0..off].ptr, off);
    }

    /// The `[HH:MM:SS.mmm] ` log prefix (UTC, not local — triage sugar).
    fn debugLinePrefix(line_buf: []u8) usize {
        const ts = clockRealtimeMs();
        const secs_total: u64 = @intCast(@max(@divFloor(ts, 1000), 0));
        const ms: u64 = @intCast(@mod(ts, 1000));
        const day_secs: u64 = secs_total % 86400;
        const head = std.fmt.bufPrint(line_buf, "[{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}] ", .{
            day_secs / 3600,
            (day_secs % 3600) / 60,
            day_secs % 60,
            ms,
        }) catch return 0;
        return head.len;
    }
};

// ================= windows reader threads =================

/// ConPTY output reader (Go: the ptys reader goroutine). Blocks in
/// ReadFile; ends when conhost closes the pipe after the shell exits.
fn windowsPtyReader(s: *Session) void {
    if (s.child == null) return;
    const ch = &s.child.?;
    while (true) {
        var chunk = WinChunk{};
        const n = ch.read(&chunk.data) catch return; // ReadFailed: pipe closed
        if (n == 0) return;
        chunk.len = n;
        pushWinChunk(s, &s.win_pty_chunks, chunk);
    }
}

/// Console stdin reader (Go: the keys reader goroutine). Blocks in
/// ReadFile on the input handle; ends when the console is gone.
fn windowsKeyReader(s: *Session) void {
    while (true) {
        var chunk = WinChunk{};
        const n = win_impl.readStdin(&chunk.data) catch return;
        if (n == 0) return;
        chunk.len = n;
        pushWinChunk(s, &s.win_key_chunks, chunk);
    }
}

/// Child-exit waiter (Go: the exitCode goroutine). KEY: exit_code is
/// stored BEFORE exited, both under win_mu, so the loop's exit check can
/// never observe the exit with a stale code.
fn windowsWaiter(s: *Session) void {
    if (s.child == null) return;
    const ch = &s.child.?;
    const code = ch.wait() catch return; // WaitFailed: loop stays up
    s.win_mu.lock();
    s.exit_code = @as(i32, code);
    s.exited = true;
    s.win_mu.unlock();
    win_impl.wakeLoop();
}

/// Queue push from a reader thread, then a wake for the loop. OOM drops
/// the chunk (c_allocator — near-fatal anyway); the queue is otherwise
/// unbounded.
fn pushWinChunk(s: *Session, q: *std.ArrayListUnmanaged(WinChunk), chunk: WinChunk) void {
    s.win_mu.lock();
    q.append(s.alloc, chunk) catch {};
    s.win_mu.unlock();
    win_impl.wakeLoop();
}

// KEY (Windows): Zig's default thread stack is 16 MiB and Windows commits
// all of it up front, so four threads held ~54 MB of private memory.
// Readers only loop over ReadFile with a 4 KiB chunk.
const reader_stack: usize = if (builtin.os.tag == .windows) 256 * 1024 else std.Thread.SpawnConfig.default_stack_size;
const worker_stack: usize = if (builtin.os.tag == .windows) 4 * 1024 * 1024 else std.Thread.SpawnConfig.default_stack_size;

// ================= engine builder thread =================

/// Go buildEngine: spec registry + usage store; the two most common specs
/// are warmed so the first keystroke is free.
fn engineBuilder(s: *Session) void {
    const reg_box = s.alloc.create(wisc_registry.Registry) catch return;
    reg_box.* = wisc_registry.Registry.init(s.alloc) catch {
        fdWriteAll(2, "wis-zig: spec corpus failed\n");
        s.alloc.destroy(reg_box);
        return;
    };
    // Warm the two most common specs so the first keystroke is free.
    var warm = std.heap.ArenaAllocator.init(s.alloc);
    _ = reg_box.getSpec(warm.allocator(), "git");
    _ = reg_box.getSpec(warm.allocator(), "ls");
    warm.deinit();

    const usage_box = s.alloc.create(history.Store) catch {
        reg_box.deinit();
        s.alloc.destroy(reg_box);
        return;
    };
    usage_box.* = history.Store.init(s.alloc, historyShell(s.shell), usageLogPath()) catch {
        reg_box.deinit();
        s.alloc.destroy(reg_box);
        s.alloc.destroy(usage_box);
        return;
    };

    const engine_box = s.alloc.create(suggest_mod.Engine) catch {
        usage_box.deinit();
        s.alloc.destroy(usage_box);
        reg_box.deinit();
        s.alloc.destroy(reg_box);
        return;
    };
    engine_box.* = .{ .registry = reg_box, .flavor = engineFlavor(s.shell) };

    const box = s.alloc.create(EngineBox) catch {
        s.alloc.destroy(engine_box);
        usage_box.deinit();
        s.alloc.destroy(usage_box);
        reg_box.deinit();
        s.alloc.destroy(reg_box);
        return;
    };
    box.* = .{ .registry = reg_box, .usage = usage_box, .engine = engine_box };

    s.engine_mu.lock();
    s.engine_slot = box;
    s.engine_mu.unlock();
    s.wakePipeWrite();
}

// ================= spawn =================

/// spawnChild starts the shell under a PTY with the integration applied.
/// (windows.zig (ConPTY) exposes the same Child.spawn — the argv/env
/// composition below is portable; only lookPath's fallbacks differ.)
fn spawnChildImpl(s: *Session, rows: u16, cols: u16) !void {
    const scripts = scriptsDir(s.alloc);
    var bin = lookPath(s.alloc, shellName(s.shell));
    if (bin != null and builtin.os.tag == .windows and s.shell == .bash and isWslLauncher(bin.?)) {
        // System32\bash.exe and the WindowsApps alias start WSL, not Git
        // Bash. A stock PATH lists System32 before Git, so `wis start
        // --shell bash` launched outside Git Bash (Windows Terminal, cmd,
        // PowerShell) started WSL. Fall through to the Git candidates below
        // (the Go port's isWSLLauncher).
        bin = null;
    }
    if (bin == null and builtin.os.tag == .windows) {
        // Git Bash and PowerShell often live off-PATH; try the usual
        // suspects before giving up.
        switch (s.shell) {
            .bash => {
                for ([_][]const u8{
                    "C:\\Program Files\\Git\\bin\\bash.exe",
                    "C:\\Program Files (x86)\\Git\\bin\\bash.exe",
                }) |p| {
                    if (fileExists(p)) {
                        bin = s.alloc.dupe(u8, p) catch null;
                        break;
                    }
                }
                if (bin == null) {
                    if (win_impl.findGitBash(s.alloc) catch null) |gb| bin = gb;
                }
            },
            .pwsh => {
                // No powershell.exe fallback: Windows PowerShell 5.1 is rejected
                // cleanly above, and pwsh 7 missing errors before spawn.
            },
            .powershell => {},
            .cmd => {
                // ComSpec is the canonical cmd.exe location; a stripped
                // PATH is the fallback.
                if (envVal("ComSpec")) |cs| {
                    if (cs.len > 0 and fileExists(cs)) {
                        bin = s.alloc.dupe(u8, cs) catch null;
                    }
                }
                if (bin == null) bin = lookPath(s.alloc, "cmd");
            },
            else => {},
        }
    }
    const shell_bin = bin orelse return error.ShellNotFound;

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    try argv.append(s.alloc, shell_bin);
    switch (s.shell) {
        .bash => {
            // ToSlash: Git Bash (msys) handles C:/ style paths, not C:\ style.
            try argv.append(s.alloc, "--init-file");
            try argv.append(s.alloc, try std.fmt.allocPrint(s.alloc, "{s}/shellIntegration.bash", .{scripts}));
        },
        .zsh => {
            // bare: the ZDOTDIR trick below sources the integration
        },
        .fish => {
            try argv.append(s.alloc, "--init-command");
            try argv.append(s.alloc, try std.fmt.allocPrint(s.alloc, "source '{s}/shellIntegration.fish'", .{scripts}));
        },
        .pwsh, .powershell => {
            try argv.appendSlice(s.alloc, &.{ "-NoLogo", "-NoExit", "-ExecutionPolicy", "Bypass" });
            try argv.append(s.alloc, "-Command");
            try argv.append(s.alloc, try std.fmt.allocPrint(s.alloc, ". '{s}/shellIntegration.ps1'", .{scripts}));
        },
        // cmd takes no session flags (`cmd --interactive` is not a thing);
        // the prompt markers ride in through PROMPT below.
        .cmd => {},
        else => {
            try argv.append(s.alloc, "--interactive");
        },
    }

    // env: parent environ + markers (Go: append(os.Environ(), ...))
    var env: std.ArrayListUnmanaged([]const u8) = .empty;
    if (builtin.os.tag == .windows) {
        try win_impl.environAlloc(s.alloc, &env);
        // Git Bash hands wis its PWD rewritten as C:/...; bash would keep
        // that spelling (no ~ in \w). Let the shell work its directory out.
        var k: usize = 0;
        while (k < env.items.len) {
            const name = env.items[k][0 .. std.mem.indexOfScalar(u8, env.items[k], '=') orelse env.items[k].len];
            if (std.ascii.eqlIgnoreCase(name, "PWD") or std.ascii.eqlIgnoreCase(name, "OLDPWD")) {
                _ = env.orderedRemove(k);
            } else k += 1;
        }
    } else {
        var i: usize = 0;
        while (c.environ[i]) |entry| : (i += 1) {
            try env.append(s.alloc, std.mem.span(entry));
        }
    }
    try env.appendSlice(s.alloc, &.{
        "WISTERM=1",
        "WISELINE=1",
        "WIS_BASH_INIT_FILE=1",
        "WIS_WRAPPED=1",
        "TERM=xterm-256color",
    });
    // cmd.exe cannot source an init script, so the OSC-6973 markers ride
    // in through PROMPT (windows.zig cmd_prompt_env_entry). A user-set
    // PROMPT is WRAPPED, not replaced: their prompt renders between the
    // markers. KEY: strip the inherited PROMPT first — a duplicate key in
    // a CreateProcess block is ambiguous.
    if (s.shell == .cmd) {
        const user = envVal("PROMPT") orelse "";
        var k: usize = 0;
        while (k < env.items.len) {
            if (env.items[k].len >= 7 and std.ascii.eqlIgnoreCase(env.items[k][0..7], "PROMPT=")) {
                _ = env.orderedRemove(k);
            } else {
                k += 1;
            }
        }
        const value = cmdPromptValue(s.alloc, user) catch return error.OutOfMemory;
        try env.append(s.alloc, value);
    }
    if (s.shell == .zsh) {
        const home = envVal("HOME") orelse "";
        var user_zdot = envVal("ZDOTDIR") orelse "";
        if (user_zdot.len == 0) {
            user_zdot = home;
        }
        const dotdir = try std.fmt.allocPrint(s.alloc, "{s}/zsh-dotdir", .{scripts});
        makeDirAll(dotdir) catch {};
        const integration = try std.fmt.allocPrint(s.alloc, "{s}/shellIntegration.zsh", .{scripts});
        const rc = try std.fmt.allocPrint(s.alloc,
            \\[[ -n "${{USER_ZDOTDIR:-}}" && -f "$USER_ZDOTDIR/.zshrc" ]] && source "$USER_ZDOTDIR/.zshrc"
            \\[[ -f "{s}" ]] && source "{s}"
            \\
        , .{ integration, integration });
        const rc_path = try std.fmt.allocPrint(s.alloc, "{s}/.zshrc", .{dotdir});
        writeFileAll(rc_path, rc) catch {};
        try env.append(s.alloc, try std.fmt.allocPrint(s.alloc, "USER_ZDOTDIR={s}", .{user_zdot}));
        try env.append(s.alloc, try std.fmt.allocPrint(s.alloc, "ZDOTDIR={s}", .{dotdir}));
    }

    s.child = try platform.Child.spawn(s.alloc, s.shell, argv.items, env.items, .{ .rows = rows, .cols = cols });
}

/// The PROMPT value carrying the OSC-6973 markers for a cmd session:
/// PS, CWDRAW;$P (raw cwd payload — cmd's $P prints the cwd itself),
/// the user's prompt (default `$P$G ` — windows.zig's tested default),
/// PE. `user` empty = default composition, byte-identical.
fn cmdPromptValue(alloc: Allocator, user: []const u8) Allocator.Error![]const u8 {
    const inner = if (user.len > 0) user else "$P$G ";
    return std.fmt.allocPrint(alloc, "PROMPT=$E]6973;PS$E\\$E]6973;CWDRAW;$P$E\\{s}$E]6973;PE$E\\", .{inner});
}

// ---- scripts unpacking (Go: embed + scriptsDir) ----

/// scriptsDir unpacks the embedded integration scripts to the cache dir.
fn scriptsDir(alloc: Allocator) []const u8 {
    var root: []const u8 = "/tmp/wiseline";
    if (builtin.os.tag == .windows) {
        // Go scriptsDir: os.UserCacheDir() = %LOCALAPPDATA% on Windows.
        // Forward slashes throughout: the same string feeds the bash
        // --init-file / pwsh -Command argv (Go: filepath.ToSlash), and
        // Win32 path APIs accept them for the writes.
        var base: []const u8 = "";
        if (win_impl.getEnvAlloc(alloc, "LOCALAPPDATA") catch null) |lad| {
            base = lad;
        } else {
            base = win_impl.tempDirAlloc(alloc) catch "";
        }
        if (base.len == 0) return "";
        root = std.fmt.allocPrint(alloc, "{s}/wiseline", .{base}) catch return "";
        replaceCharInPlace(@constCast(root), '\\', '/');
    } else if (envVal("XDG_CACHE_HOME")) |x| {
        if (x.len > 0) {
            root = std.fmt.allocPrint(alloc, "{s}/wiseline", .{x}) catch return "/tmp";
        }
    } else if (envVal("HOME")) |home| {
        root = std.fmt.allocPrint(alloc, "{s}/.cache/wiseline", .{home}) catch return "/tmp";
    }
    if (root.len == 0) return "";
    writeScript(root, "shellIntegration.bash", script_bash);
    writeScript(root, "shellIntegration.zsh", script_zsh);
    writeScript(root, "shellIntegration.fish", script_fish);
    writeScript(root, "shellIntegration.ps1", script_ps1);
    return root;
}

/// In-place backslash -> forward slash (Windows argv paths only).
fn replaceCharInPlace(buf: []u8, from: u8, to: u8) void {
    for (buf) |*b| {
        if (b.* == from) b.* = to;
    }
}

fn writeScript(root: []const u8, name: []const u8, data: []const u8) void {
    makeDirAll(root) catch {};
    var buf: [512]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ root, name }) catch return;
    writeFileAll(path, data) catch {};
}

// ================= helpers =================

fn uiMode(cfg: *const config_mod.Config) render.Mode {
    if (std.ascii.eqlIgnoreCase(cfg.ui, "ghost")) return .ghost;
    if (std.ascii.eqlIgnoreCase(cfg.ui, "popup")) return .popup;
    return .hybrid;
}

/// platform.ShellKind -> history.Shell (worker's enum; same member set).
fn historyShell(shell: platform.ShellKind) history.Shell {
    return switch (shell) {
        .bash => .bash,
        .zsh => .zsh,
        .fish => .fish,
        .pwsh => .pwsh,
        .powershell => .powershell,
        .xonsh => .xonsh,
        .nu => .nu,
        .cmd => .cmd,
    };
}

fn engineFlavor(shell: platform.ShellKind) parser.ShellFlavor {
    return switch (shell) {
        .fish => .fish,
        .pwsh, .powershell => .powershell,
        .cmd => .cmd,
        else => .posix,
    };
}

fn shellName(shell: platform.ShellKind) []const u8 {
    return switch (shell) {
        .bash => "bash",
        .zsh => "zsh",
        .fish => "fish",
        .pwsh => "pwsh",
        .powershell => "powershell",
        .xonsh => "xonsh",
        .nu => "nu",
        .cmd => "cmd",
    };
}

/// Process-stable path (read once per session; Go: filepath.Join). On
/// Windows, Go's os.UserHomeDir() reads %USERPROFILE%, not $HOME.
fn usageLogPath() []const u8 {
    const S = struct {
        var buf: [256]u8 = undefined;
    };
    const home = if (builtin.os.tag == .windows) envVal("USERPROFILE") else envVal("HOME");
    const h = home orelse return "";
    if (h.len == 0) return "";
    return std.fmt.bufPrint(&S.buf, "{s}/.local/share/wiseline/usage.jsonl", .{h}) catch "";
}

fn endsWithSpace(s: []const u8) bool {
    return s.len > 0 and (s[s.len - 1] == ' ' or s[s.len - 1] == '\t');
}

fn ciHasPrefix(s: []const u8, prefix: []const u8) bool {
    if (prefix.len > s.len) return false;
    return std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

// ---- key helpers ----

fn isGhostAccept(kb: []const u8) bool {
    const forms = [_][]const u8{
        "\x1b[C", "\x1bOC", "\x1b[F", "\x1bOF", "\x1b[4~", "\x05",
    };
    for (forms) |f| {
        if (std.mem.eql(u8, kb, f)) return true;
    }
    return false;
}

const CursorReport = struct { start: usize, end: usize, row: i64 };

/// findCursorReport locates `ESC [ row ; col R` in a key chunk.
fn findCursorReport(kb: []const u8) ?CursorReport {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, kb, from, "\x1b[")) |start| {
        from = start + 2;
        const end = std.mem.indexOfNonePos(u8, kb, from, "0123456789;") orelse return null;
        if (kb[end] != 'R') continue;
        const semi = std.mem.indexOfScalar(u8, kb[from..end], ';') orelse continue;
        const row = std.fmt.parseInt(i64, kb[from..][0..semi], 10) catch continue;
        return .{ .start = start, .end = end + 1, .row = row };
    }
    return null;
}

/// isHistoryKey: the shells' keys for walking history.
fn isHistoryKey(kb: []const u8) bool {
    const keys = [_][]const u8{ "\x1b[A", "\x1b[B", "\x1bOA", "\x1bOB", "\x10", "\x0e" }; // Up, Down, Ctrl-P, Ctrl-N
    for (keys) |k| {
        if (std.mem.eql(u8, kb, k)) return true;
    }
    return false;
}

/// splitKeys frames raw stdin bytes into whole key units (escape sequences
/// and utf-8 runes stay together).
fn splitKeys(alloc: Allocator, b: []const u8) ![][]const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var i: usize = 0;
    while (i < b.len) {
        var n = keyLen(b[i..]);
        if (n <= 0) {
            n = 1;
        }
        try out.append(alloc, b[i..@min(i + n, b.len)]);
        i += n;
    }
    return out.items;
}

fn keyLen(b: []const u8) usize {
    if (b.len == 0) {
        return 0;
    }
    if (b[0] == 0x1b) {
        if (b.len == 1) {
            return 1;
        }
        switch (b[1]) {
            '[' => {
                var i: usize = 2;
                while (i < b.len) : (i += 1) {
                    if (b[i] >= 0x40 and b[i] <= 0x7e) {
                        return i + 1;
                    }
                }
                return 1; // truncated CSI: treat ESC as lone
            },
            'O' => return @min(3, b.len),
            else => return 2, // alt+char
        }
    }
    if (b[0] < 0x80) {
        return 1;
    }
    // utf-8 length by lead byte
    if (b[0] & 0xe0 == 0xc0) return @min(2, b.len);
    if (b[0] & 0xf0 == 0xe0) return @min(3, b.len);
    if (b[0] & 0xf8 == 0xf0) return @min(4, b.len);
    return 1;
}

// ---- quoting on accept ----

/// quoteFor wraps external data (git refs, script names, paths) so a value
/// containing shell metacharacters can never execute on insertion.
fn quoteFor(alloc: Allocator, val: []const u8, shell: platform.ShellKind) []const u8 {
    if (!needsQuoting(val)) {
        return val;
    }
    switch (shell) {
        .fish => {
            var out: std.ArrayListUnmanaged(u8) = .empty;
            out.append(alloc, '\'') catch return val;
            for (val) |ch| {
                switch (ch) {
                    '\\' => out.appendSlice(alloc, "\\\\") catch return val,
                    '\'' => out.appendSlice(alloc, "\\'") catch return val,
                    else => out.append(alloc, ch) catch return val,
                }
            }
            out.append(alloc, '\'') catch return val;
            return out.items;
        },
        else => {
            var out: std.ArrayListUnmanaged(u8) = .empty;
            out.append(alloc, '\'') catch return val;
            var i: usize = 0;
            while (i < val.len) : (i += 1) {
                if (val[i] == '\'') {
                    out.appendSlice(alloc, "'\\''") catch return val;
                } else {
                    out.append(alloc, val[i]) catch return val;
                }
            }
            out.append(alloc, '\'') catch return val;
            return out.items;
        },
    }
}

fn needsQuoting(s: []const u8) bool {
    if (s.len == 0) {
        return false;
    }
    for (s) |r| {
        const ok = (r >= 'a' and r <= 'z') or (r >= 'A' and r <= 'Z') or (r >= '0' and r <= '9') or
            r == '-' or r == '_' or r == '.' or r == '/' or r == ':' or r == '@' or r == '+' or r == '=';
        if (!ok) return true;
    }
    return false;
}

fn stripControl(alloc: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (i + len > s.len) break;
        const cp = std.unicode.utf8Decode(s[i .. i + len]) catch {
            i += 1;
            continue;
        };
        if (cp >= 0x20 and cp != 0x7f) {
            try out.appendSlice(alloc, s[i .. i + len]);
        }
        i += len;
    }
    return out.items;
}

// ---- rune editing helpers (Go: []rune) ----

fn decodeRunes(alloc: Allocator, s: []const u8) ![]u21 {
    var out: std.ArrayListUnmanaged(u21) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (i + len > s.len) {
            try out.append(alloc, 0xFFFD);
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(s[i .. i + len]) catch 0xFFFD;
        try out.append(alloc, cp);
        i += len;
    }
    return out.items;
}

fn encodeRunes(alloc: Allocator, runes: []const u21) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (runes) |r| {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(r, &buf) catch continue;
        try out.appendSlice(alloc, buf[0..n]);
    }
    return out.items;
}

fn insertRunes(alloc: Allocator, base: []const u21, off: usize, ins: []const u21) ![]u21 {
    const off_c = @min(off, base.len);
    const out = try alloc.alloc(u21, base.len + ins.len);
    @memcpy(out[0..off_c], base[0..off_c]);
    @memcpy(out[off_c .. off_c + ins.len], ins);
    @memcpy(out[off_c + ins.len ..], base[off_c..]);
    return out;
}

fn concatRunes(alloc: Allocator, a: []const u21, b: []const u21) ![]u21 {
    const out = try alloc.alloc(u21, a.len + b.len);
    @memcpy(out[0..a.len], a);
    @memcpy(out[a.len..], b);
    return out;
}

fn replaceAll(alloc: Allocator, s: []const u8, needle: []const u8, with: []const u8) ![]const u8 {
    const n = std.mem.replacementSize(u8, s, needle, with);
    const out = try alloc.alloc(u8, n);
    _ = std.mem.replace(u8, s, needle, with, out);
    return out[0..n];
}

fn leftArrows(alloc: Allocator, caret: usize) []const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;
    while (i < caret) : (i += 1) {
        out.appendSlice(alloc, "\x1b[D") catch break;
    }
    return out.items;
}

fn editCmd(m: ?EditState) []const u8 {
    if (m == null) {
        return "<nil>";
    }
    return m.?.command;
}

fn editOff(m: ?EditState) i64 {
    if (m == null) {
        return -1;
    }
    return @intCast(m.?.offset);
}

// ================= low-level OS helpers =================

/// Spinlock — 0.17 has no blocking std.Thread.Mutex; these critical
/// sections are pointer stores (nanoseconds) and the main loop polls at
/// 8 ms, so a yield-spin is the honest minimal lock.
const Spin = struct {
    locked: std.atomic.Value(bool) = .init(false),

    fn lock(sp: *Spin) void {
        while (sp.locked.swap(true, .acquire)) {
            std.Thread.yield() catch {};
        }
    }

    fn unlock(sp: *Spin) void {
        sp.locked.store(false, .release);
    }
};

// The signal handler flips this flag and writes one byte to the wake pipe
// (both async-signal-safe); the loop consumes the flag on the next event.
var winch_pending = std.atomic.Value(bool).init(false);
var winch_wake_fd = std.atomic.Value(c_int).init(-1);

fn onWinch(_: posix.SIG) callconv(.c) void {
    winch_pending.store(true, .seq_cst);
    wakeFdWrite(winch_wake_fd.load(.seq_cst));
}

/// Milliseconds since an arbitrary epoch (CLOCK_MONOTONIC) — the echo
/// gate's time.Since. std.time.nanoTimestamp is gone in 0.17.
extern "c" fn clock_gettime(clk_id: c_int, tp: *posix.timespec) c_int;

fn monoMs() i64 {
    if (builtin.os.tag == .windows) return win_impl.monoMs();
    var ts: posix.timespec = undefined;
    _ = clock_gettime(1, &ts); // CLOCK_MONOTONIC
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn clockRealtimeMs() i64 {
    if (builtin.os.tag == .windows) return win_impl.realtimeMs();
    var ts: posix.timespec = undefined;
    _ = clock_gettime(0, &ts); // CLOCK_REALTIME
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

extern "c" fn waitpid(pid: posix.pid_t, status: ?*c_int, options: c_int) posix.pid_t;
extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;

/// Namespaced so the bare `close` lookup inside Session never finds this.
const libc_close = struct {
    extern "c" fn close(fd: c_int) c_int;
};

/// Self-pipe for POSIX loop wakeups; write end is non-blocking so writes
/// from a signal handler or background thread never block.
fn makeWakePipe() ![2]c_int {
    var fds: [2]c_int = undefined;
    if (c.pipe(&fds) != 0) return error.PipeFailed;
    errdefer {
        _ = libc_close.close(fds[0]);
        _ = libc_close.close(fds[1]);
    }
    const o_nonblock: c_ulong = @as(c_ulong, 1) << @bitOffsetOf(posix.O, "NONBLOCK");
    const cur = fcntl(fds[1], @as(c_int, posix.F.GETFL), @as(c_int, 0));
    if (cur < 0) return error.FcntlFailed;
    if (fcntl(fds[1], @as(c_int, posix.F.SETFL), cur | @as(c_int, @intCast(o_nonblock))) < 0)
        return error.FcntlFailed;
    _ = fcntl(fds[0], @as(c_int, posix.F.SETFD), @as(c_int, @intCast(posix.FD_CLOEXEC)));
    _ = fcntl(fds[1], @as(c_int, posix.F.SETFD), @as(c_int, @intCast(posix.FD_CLOEXEC)));
    return .{ fds[0], fds[1] };
}

fn wakeFdWrite(fd: c_int) void {
    if (builtin.os.tag == .windows) return;
    if (fd < 0) return;
    const b = [1]u8{1};
    _ = c.write(fd, &b, 1);
}

/// Drops win32-input-mode requests (DECSET/DECRST 9001) from shell output;
/// null when the chunk has none (the caller keeps the original slice).
///
/// KEY (Windows): the ConPTY hosting the shell requests win32-input-mode at
/// startup. Forwarded to the user's console, that request switches the
/// console to reporting every key as `ESC [ Vk;Sc;Uc;Kd;Cs;Rc _`, so Tab
/// reaches wis as `ESC[9;15;9;1;0;1_` instead of `\t` and the
/// accept/next/previous bindings never match. ConPTY accepts plain VT input
/// just as well, so the request is not forwarded. A sequence split across
/// two reads would slip through; ConPTY emits it once, at startup.
fn stripWin32InputMode(alloc: Allocator, chunk: []const u8) !?[]u8 {
    if (std.mem.indexOf(u8, chunk, "\x1b[?9001") == null) return null;
    const once = try std.mem.replaceOwned(u8, alloc, chunk, "\x1b[?9001h", "");
    defer alloc.free(once);
    return try std.mem.replaceOwned(u8, alloc, once, "\x1b[?9001l", "");
}

fn envVal(name: []const u8) ?[]const u8 {
    if (builtin.os.tag == .windows) {
        // PEB environment via a rotating pool: callers may hold two
        // results at once (spawnChild's HOME + ZDOTDIR); the pool keeps
        // recent values independent like the posix environ block does.
        // KEY: the slots are heap copies sized to the value. Fixed 512-byte
        // slots overflowed on any real Windows PATH (2-4 KB): release builds
        // silently corrupted neighbouring statics until `wis start`
        // segfaulted (exit 139 at ~4 KB), safe builds panicked.
        const S = struct {
            var slots: [4]?[]u8 = .{ null, null, null, null };
            var next: usize = 0;
        };
        const slot = &S.slots[S.next];
        S.next = (S.next + 1) % S.slots.len;
        if (slot.*) |old| std.heap.c_allocator.free(old);
        slot.* = win_impl.getEnvAlloc(std.heap.c_allocator, name) catch null;
        return slot.*;
    }
    var nbuf: [64]u8 = undefined;
    if (name.len >= nbuf.len) return null;
    @memcpy(nbuf[0..name.len], name);
    nbuf[name.len] = 0;
    const v = c.getenv(nbuf[0..name.len :0].ptr) orelse return null;
    return std.mem.span(v);
}

/// Blocking fd write (stdout/stderr; loop until done or hard error).
/// Windows: the console write goes through the -10/-11/-12 handle
/// pseudo-constants — CRT fd writes on console handles are a different,
/// unreliable world (main.zig rawWrite learned this the hard way).
fn fdWriteAll(fd: i32, bytes: []const u8) void {
    if (builtin.os.tag == .windows) {
        win_impl.writeConsole(fd, bytes);
        return;
    }
    var off: usize = 0;
    while (off < bytes.len) {
        const n = c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n <= 0) return;
        off += @intCast(n);
    }
}

fn fileExists(path: []const u8) bool {
    if (builtin.os.tag == .windows) {
        return win_impl.fileExists(std.heap.c_allocator, path);
    }
    var pbuf: [512]u8 = undefined;
    if (path.len >= pbuf.len) return false;
    @memcpy(pbuf[0..path.len], path);
    pbuf[path.len] = 0;
    return c.access(pbuf[0..path.len :0].ptr, 0) == 0; // F_OK
}

/// mkdir -p, then write the whole file (0.17: std.Io.Dir + blocking io).
const block_io: std.Io = std.Options.debug_io;

fn makeDirAll(path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(block_io, path);
}

fn writeFileAll(path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(block_io, .{ .sub_path = path, .data = data });
}

fn openAppend(path: []const u8) !c_int {
    // The debug log must stay OPEN for the whole session (KEY comment on
    // debug): std.Io closes with the handle, so keep a raw fd via libc.
    var pbuf: [512]u8 = undefined;
    if (path.len >= pbuf.len) return error.NameTooLong;
    @memcpy(pbuf[0..path.len], path);
    pbuf[path.len] = 0;
    const O_WRONLY: c_int = 0o1;
    const O_CREAT: c_int = 0o100;
    const O_APPEND: c_int = 0o2000;
    return libc_open(pbuf[0..path.len :0].ptr, O_WRONLY | O_CREAT | O_APPEND, @as(c_int, 0o644));
}

extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
const libc_open = open;

fn dumpBytes(path: []const u8, chunk: []const u8) void {
    var line_buf: [4096]u8 = undefined;
    var off: usize = 0;
    for (chunk) |b| {
        if (off + 4 >= line_buf.len) break;
        const hex = std.fmt.bufPrint(line_buf[off..], "{x:0>2} ", .{b}) catch break;
        off += hex.len;
    }
    if (off < line_buf.len) {
        line_buf[off] = '\n';
        off += 1;
    }
    if (builtin.os.tag == .windows) {
        const h = win_impl.openAppend(std.heap.c_allocator, path) catch return;
        win_impl.writeAppend(h, line_buf[0..off]);
        win_impl.closeHandle(h);
        return;
    }
    var pbuf: [512]u8 = undefined;
    if (path.len >= pbuf.len) return;
    @memcpy(pbuf[0..path.len], path);
    pbuf[path.len] = 0;
    const O_WRONLY: c_int = 0o1;
    const O_CREAT: c_int = 0o100;
    const O_APPEND: c_int = 0o2000;
    const fd = libc_open(pbuf[0..path.len :0].ptr, O_WRONLY | O_CREAT | O_APPEND, @as(c_int, 0o644));
    if (fd < 0) return;
    _ = c.write(fd, line_buf[0..off].ptr, off);
    _ = c.close(fd);
}

/// True for the WSL launchers that a bare `bash` resolves to on Windows.
fn isWslLauncher(path: []const u8) bool {
    var buf: [1024]u8 = undefined;
    if (path.len > buf.len) return false;
    const p = std.ascii.lowerString(&buf, path);
    return std.mem.indexOf(u8, p, "\\windows\\system32\\") != null or
        std.mem.indexOf(u8, p, "\\windowsapps\\") != null;
}

fn lookPath(alloc: Allocator, name: []const u8) ?[]const u8 {
    if (builtin.os.tag == .windows) return lookPathWindows(alloc, name);
    // Go exec.LookPath: bare names search $PATH; anything with a separator
    // is used as-is (a missing exec bit surfaces at execve, exit 127).
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        return alloc.dupe(u8, name) catch null;
    }
    const path_env = envVal("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        const d = if (dir.len == 0) "." else dir;
        const cand = std.fmt.allocPrint(alloc, "{s}/{s}", .{ d, name }) catch return null;
        if (fileExecutable(cand)) return cand;
    }
    return null;
}

/// Windows LookPath: `;`-separated $PATH, PATHEXT-style probes with .exe
/// first, existence (not the exec bit) decides. A name containing a
/// separator is used as-is (CreateProcess resolves it against the cwd).
fn lookPathWindows(alloc: Allocator, name: []const u8) ?[]const u8 {
    if (std.mem.indexOfAny(u8, name, "/\\") != null) {
        if (!fileExists(name)) return null;
        return alloc.dupe(u8, name) catch null;
    }
    const path_env = envVal("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path_env, ';');
    while (it.next()) |dir| {
        const d = if (dir.len == 0) "." else dir;
        const exts = [_][]const u8{ "", ".exe", ".com", ".bat", ".cmd" };
        for (exts) |ext| {
            const cand = std.fmt.allocPrint(alloc, "{s}\\{s}{s}", .{ d, name, ext }) catch return null;
            if (fileExists(cand)) return cand;
        }
    }
    return null;
}

fn fileExecutable(path: []const u8) bool {
    var pbuf: [512]u8 = undefined;
    if (path.len >= pbuf.len) return false;
    @memcpy(pbuf[0..path.len], path);
    pbuf[path.len] = 0;
    return c.access(pbuf[0..path.len :0].ptr, 1) == 0; // X_OK
}

/// msysToWindows turns a Git Bash path (/d/demo) into D:/demo so generators
/// and file suggestions can run there; other paths come back unchanged.
fn msysToWindows(alloc: Allocator, cwd: []const u8) Allocator.Error![]u8 {
    const drive = cwd.len >= 2 and cwd[0] == '/' and std.ascii.isAlphabetic(cwd[1]) and (cwd.len == 2 or cwd[2] == '/');
    if (!drive) return alloc.dupe(u8, cwd);
    const rest = if (cwd.len == 2) "/" else cwd[2..];
    return std.fmt.allocPrint(alloc, "{c}:{s}", .{ std.ascii.toUpper(cwd[1]), rest });
}

// ================= tests =================

test "msysToWindows maps Git Bash drive paths only" {
    const cases = [_][2][]const u8{
        .{ "/d/demo/shop", "D:/demo/shop" }, .{ "/c", "C:/" },    .{ "/c/", "C:/" },
        .{ "/usr/bin", "/usr/bin" },         .{ "/", "/" },       .{ "", "" },
        .{ "C:\\Users", "C:\\Users" },       .{ "/1/x", "/1/x" },
    };
    for (cases) |tc| {
        const got = try msysToWindows(std.testing.allocator, tc[0]);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(tc[1], got);
    }
}

test "keyLen frames escapes and utf-8" {
    try std.testing.expectEqual(@as(usize, 3), keyLen("\x1b[C"));
    try std.testing.expectEqual(@as(usize, 3), keyLen("\x1bOA"));
    try std.testing.expectEqual(@as(usize, 2), keyLen("\x1bb")); // alt+b
    try std.testing.expectEqual(@as(usize, 1), keyLen("\x1b")); // lone ESC
    try std.testing.expectEqual(@as(usize, 1), keyLen("a"));
    try std.testing.expectEqual(@as(usize, 2), keyLen("é")); // 2-byte lead
    try std.testing.expectEqual(@as(usize, 3), keyLen("€")); // 3-byte lead
    try std.testing.expectEqual(@as(usize, 0), keyLen(""));
}

test "splitKeys keeps units whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const units = try splitKeys(arena.allocator(), "gi\x1b[Cé\x7f");
    try std.testing.expectEqual(@as(usize, 5), units.len);
    try std.testing.expectEqualStrings("g", units[0]);
    try std.testing.expectEqualStrings("i", units[1]);
    try std.testing.expectEqualStrings("\x1b[C", units[2]);
    try std.testing.expectEqualStrings("é", units[3]);
    try std.testing.expectEqualStrings("\x7f", units[4]);
}

test "isGhostAccept" {
    try std.testing.expect(isGhostAccept("\x1b[C"));
    try std.testing.expect(isGhostAccept("\x05"));
    try std.testing.expect(!isGhostAccept("\x1b[A"));
}

test "cursor report is found between keys" {
    const r = findCursorReport("a\x1b[A\x1b[40;7Rb").?;
    try std.testing.expectEqual(@as(i64, 40), r.row);
    try std.testing.expectEqual(@as(usize, 4), r.start);
    try std.testing.expectEqual(@as(usize, 11), r.end);
    try std.testing.expect(findCursorReport("\x1b[A") == null);
    try std.testing.expect(findCursorReport("\x1b[40;7") == null);
    try std.testing.expect(findCursorReport("\x1b[R") == null); // F3
}

test "history keys" {
    for ([_][]const u8{ "\x1b[A", "\x1bOB", "\x10", "\x0e" }) |k| try std.testing.expect(isHistoryKey(k));
    try std.testing.expect(!isHistoryKey("\x1b[C"));
}

test "cmd PROMPT default matches the platform default, user prompt wraps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // No user PROMPT: the exact marker composition windows.zig injects.
    try std.testing.expectEqualStrings(
        "PROMPT=$E]6973;PS$E\\$E]6973;CWDRAW;$P$E\\$P$G $E]6973;PE$E\\",
        try cmdPromptValue(a, ""),
    );
    // A user-set PROMPT renders verbatim between CWDRAW and PE (here: a
    // prompt that itself carries PE — composition still appends ours).
    try std.testing.expectEqualStrings(
        "PROMPT=$E]6973;PS$E\\$E]6973;CWDRAW;$P$E\\$E]6973;PE$E\\$E]6973;PE$E\\",
        try cmdPromptValue(a, "$E]6973;PE$E\\"),
    );
    try std.testing.expectEqualStrings(
        "PROMPT=$E]6973;PS$E\\$E]6973;CWDRAW;$P$E\\$P$G$_$D$T$G $E]6973;PE$E\\",
        try cmdPromptValue(a, "$P$G$_$D$T$G "),
    );
}

test "needsQuoting and quoteFor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(!needsQuoting("main"));
    try std.testing.expect(!needsQuoting("refs/heads/v1.0"));
    try std.testing.expect(needsQuoting("my branch"));
    try std.testing.expect(needsQuoting("a'b"));
    try std.testing.expectEqualStrings("main", quoteFor(a, "main", .bash));
    try std.testing.expectEqualStrings("'my branch'", quoteFor(a, "my branch", .bash));
    try std.testing.expectEqualStrings("'a'\\''b'", quoteFor(a, "a'b", .bash));
    try std.testing.expectEqualStrings("'a\\\\b'", quoteFor(a, "a\\b", .fish));
    try std.testing.expectEqualStrings("'a\\'b'", quoteFor(a, "a'b", .fish));
}

test "stripControl drops control chars only (Go parity: CSI text survives)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("git[31m status", try stripControl(arena.allocator(), "git\x1b[31m status\x07"));
    try std.testing.expectEqualStrings("ok", try stripControl(arena.allocator(), "ok\x7f"));
}

test "replaceAll cursor marker" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out = try replaceAll(arena.allocator(), "a{cursor}b{cursor}c", "{cursor}", "");
    try std.testing.expectEqualStrings("abc", out);
}

// The modelEdit/edit-state tests need a live tracker (worker-owned module);
// the pure-key tests above cover what is testable without it. The full
// loop is exercised by the python pty smoke harness.

test "asyncReadTask reads pipe data + EOF and wake pipe delivers a byte" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var threaded = std.Io.Threaded.init(std.heap.c_allocator, .{
        .async_limit = .unlimited,
        .concurrent_limit = .unlimited,
    });
    defer threaded.deinit();
    const io = threaded.io();

    var fds: [2]c_int = undefined;
    try std.testing.expect(c.pipe(&fds) == 0);
    defer {
        _ = libc_close.close(fds[0]);
        _ = libc_close.close(fds[1]);
    }
    _ = c.write(fds[1], "hi", 2);
    var buf: [8]u8 = undefined;
    const r1 = asyncReadTask(io, fds[0], &buf);
    try std.testing.expectEqual(@as(usize, 2), r1.n);
    try std.testing.expectEqualStrings("hi", buf[0..r1.n]);
    _ = libc_close.close(fds[1]);
    fds[1] = -1;
    const r2 = asyncReadTask(io, fds[0], &buf);
    try std.testing.expect(r2.status == .eof);

    const wake = try makeWakePipe();
    defer {
        _ = libc_close.close(wake[0]);
        _ = libc_close.close(wake[1]);
    }
    wakeFdWrite(wake[1]);
    const r3 = asyncReadTask(io, wake[0], &buf);
    try std.testing.expect(r3.status == .ok);
    try std.testing.expectEqual(@as(usize, 1), r3.n);
}
