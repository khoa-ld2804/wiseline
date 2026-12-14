//! POSIX backend: forkpty + termios raw mode.
//!
//! Zig 0.17's std.posix exposes read/poll/tcgetattr/tcsetattr/sigaction but
//! not fork/exec/wait/ioctl/close, so the missing libc calls are declared
//! here against the C ABI (glibc 2.34+ ships forkpty in libc itself, so no
//! separate -lutil is needed).

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const c = std.c;

const platform = @import("platform.zig");
const Size = platform.Size;
const ShellKind = platform.ShellKind;

comptime {
    if (builtin.os.tag == .windows) @compileError("posix.zig is the non-Windows backend");
}

// --- libc ABI not exposed by std.posix in 0.17 ---

/// glibc/libutil: `pid_t forkpty(int *amaster, char *name, const struct termios *termp, const struct winsize *winp)`
/// The termios/winsize layouts must match the C structs; posix.termios is
/// bitfield-compatible with glibc's and posix.winsize is
/// {u16 row, u16 col, u16 xpixel, u16 ypixel}.
extern "c" fn forkpty(amaster: *c_int, name: ?[*]u8, termp: ?*const posix.termios, winp: ?*const posix.winsize) posix.pid_t;

extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn waitpid(pid: posix.pid_t, status: ?*c_int, options: c_int) posix.pid_t;
extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;

/// Namespaced so the bare `close` lookup inside Child never finds this.
const libc_close = struct {
    extern "c" fn close(fd: c_int) c_int;
};

// Reused from std.c (public): write, _exit, _errno, environ.

pub const SavedState = struct { termios: posix.termios };

pub const Terminal = struct {
    /// stdin, matching the Go reference (`xterm.MakeRaw(os.Stdin.Fd())`).
    const tty_fd = posix.STDIN_FILENO;

    pub const EnableError = posix.TermiosGetError || posix.TermiosSetError;
    pub const SizeError = error{IoctlFailed};

    pub fn enableRaw() EnableError!SavedState {
        const old = try posix.tcgetattr(tty_fd);
        var raw = old;
        makeRaw(&raw);
        try posix.tcsetattr(tty_fd, .NOW, raw);
        return .{ .termios = old };
    }

    /// True when stdin is a tty — the interactive-terminal check the
    /// session entry point performs (windows: GetConsoleMode on stdin).
    pub fn isInteractive() bool {
        _ = posix.tcgetattr(posix.STDIN_FILENO) catch return false;
        return true;
    }

    pub fn restore(saved: SavedState) void {
        posix.tcsetattr(tty_fd, .NOW, saved.termios) catch {};
    }

    pub fn getSize() SizeError!Size {
        var ws: posix.winsize = undefined;
        if (ioctl(tty_fd, @as(c_ulong, posix.T.IOCGWINSZ), @intFromPtr(&ws)) != 0) return error.IoctlFailed;
        return .{ .rows = ws.row, .cols = ws.col };
    }

    pub fn setSize(size: Size) SizeError!void {
        var ws: posix.winsize = .{ .row = size.rows, .col = size.cols, .xpixel = 0, .ypixel = 0 };
        if (ioctl(tty_fd, @as(c_ulong, posix.T.IOCSWINSZ), @intFromPtr(&ws)) != 0) return error.IoctlFailed;
    }

    /// SIGWINCH plumbing (POSIX-only extra; not part of the facade — the
    /// session layer installs its handler once at startup).
    pub fn installWinchHandler(handler: posix.Sigaction.handler_fn) void {
        posix.sigaction(.WINCH, &.{
            .handler = .{ .handler = handler },
            .mask = posix.sigemptyset(),
            .flags = 0,
        }, null);
    }
};

/// cfmakeraw equivalent, written against std's bitfield termios (the field
/// layout matches Linux's struct termios: same bits in the same positions).
fn makeRaw(t: *posix.termios) void {
    t.iflag.IGNBRK = false;
    t.iflag.BRKINT = false;
    t.iflag.PARMRK = false;
    t.iflag.ISTRIP = false;
    t.iflag.INLCR = false;
    t.iflag.IGNCR = false;
    t.iflag.ICRNL = false;
    t.iflag.IXON = false;

    t.oflag.OPOST = false;

    t.lflag.ECHO = false;
    t.lflag.ECHONL = false;
    t.lflag.ICANON = false;
    t.lflag.ISIG = false;
    t.lflag.IEXTEN = false;

    t.cflag.CSIZE = .CS8;
    t.cflag.PARENB = false;

    t.cc[@intFromEnum(posix.V.MIN)] = 1;
    t.cc[@intFromEnum(posix.V.TIME)] = 0;
}

/// One flat allocation of strings + one of pointers, freed together.
const StrArray = struct {
    ptrs: []?[*:0]const u8, // null-terminated pointer array
    bytes: []u8,

    fn deinit(self: StrArray, allocator: std.mem.Allocator) void {
        allocator.free(self.ptrs);
        allocator.free(self.bytes);
    }
};

fn strArrayDup(allocator: std.mem.Allocator, items: []const []const u8) error{OutOfMemory}!StrArray {
    var total: usize = 0;
    for (items) |item| total += item.len + 1;

    const bytes = try allocator.alloc(u8, total);
    errdefer allocator.free(bytes);
    const ptrs = try allocator.alloc(?[*:0]const u8, items.len + 1);
    errdefer allocator.free(ptrs);

    ptrs[items.len] = null;
    var off: usize = 0;
    for (items, 0..) |item, i| {
        @memcpy(bytes[off .. off + item.len], item);
        bytes[off + item.len] = 0;
        ptrs[i] = @ptrCast(bytes[off .. off + item.len :0].ptr);
        off += item.len + 1;
    }
    return .{ .ptrs = ptrs, .bytes = bytes };
}

pub const Child = struct {
    allocator: std.mem.Allocator,
    pid: posix.pid_t,
    master: posix.fd_t,
    argv_z: StrArray,
    envp_z: ?StrArray,

    pub const SpawnError = error{
        NoArgv,
        OutOfMemory,
        PtySpawnFailed,
        SetNonBlockingFailed,
    };
    pub const ReadError = posix.ReadError; // includes error.WouldBlock (EAGAIN)
    pub const WriteError = error{ WriteFailed, WouldBlock };
    pub const WaitError = error{WaitFailed};
    pub const ResizeError = error{IoctlFailed};

    /// Spawns `argv` under a forkpty. `env` entries are `KEY=VALUE` strings;
    /// an empty slice inherits the parent environment. On POSIX the shell
    /// kind is informational only — integration scripts and marker env vars
    /// are the session layer's job and arrive through argv/env.
    pub fn spawn(
        allocator: std.mem.Allocator,
        shell: ShellKind,
        argv: []const []const u8,
        env: []const []const u8,
        size: Size,
    ) SpawnError!Child {
        _ = shell;
        if (argv.len == 0) return error.NoArgv;

        const argv_z = try strArrayDup(allocator, argv);
        errdefer argv_z.deinit(allocator);
        const envp_z: ?StrArray = if (env.len > 0) try strArrayDup(allocator, env) else null;
        errdefer if (envp_z) |e| e.deinit(allocator);

        var ws: posix.winsize = .{ .row = size.rows, .col = size.cols, .xpixel = 0, .ypixel = 0 };
        var master: c_int = -1;
        const pid = forkpty(&master, null, null, &ws);
        if (pid < 0) return error.PtySpawnFailed;
        if (pid == 0) {
            // Child: the buffers live in this process's (COW) heap until
            // execve consumes them. If exec fails, exit 127 like a shell.
            const envp: [*:null]const ?[*:0]const u8 =
                if (envp_z) |e| @ptrCast(e.ptrs.ptr) else @ptrCast(c.environ);
            _ = execve(argv_z.ptrs[0].?, @ptrCast(argv_z.ptrs.ptr), envp);
            c._exit(127);
        }
        errdefer {
            _ = libc_close.close(master);
            posix.kill(pid, .TERM) catch {};
            _ = waitpid(pid, null, 0);
        }

        // O_NONBLOCK on the master: read() reports WouldBlock instead of
        // stalling the session loop (the Go reference polls from a goroutine;
        // here the caller polls the fd).
        const o_nonblock: c_ulong = @as(c_ulong, 1) << @bitOffsetOf(posix.O, "NONBLOCK");
        const cur = fcntl(master, @as(c_int, posix.F.GETFL), @as(c_int, 0));
        if (cur < 0) return error.SetNonBlockingFailed;
        if (fcntl(master, posix.F.SETFL, cur | @as(c_int, @intCast(o_nonblock))) < 0) return error.SetNonBlockingFailed;

        return .{ .allocator = allocator, .pid = pid, .master = master, .argv_z = argv_z, .envp_z = envp_z };
    }

    /// Reads one chunk of child output. Nonblocking: error.WouldBlock means
    /// "no bytes right now", error.InputOutput (EIO) means the child is gone.
    pub fn read(self: *Child, buf: []u8) ReadError!usize {
        return posix.read(self.master, buf);
    }

    pub fn write(self: *Child, bytes: []const u8) WriteError!usize {
        if (bytes.len == 0) return 0;
        const n = c.write(self.master, bytes.ptr, bytes.len);
        if (n >= 0) return @intCast(n);
        if (c._errno().* == @intFromEnum(posix.E.AGAIN)) return error.WouldBlock;
        return error.WriteFailed;
    }

    /// Blocks until the child exits; returns its exit code. Signal deaths
    /// map to 128+signal, matching the Go reference's `exitCode`.
    pub fn wait(self: *Child) WaitError!u8 {
        var status: c_int = 0;
        while (waitpid(self.pid, &status, 0) < 0) {
            if (c._errno().* != @intFromEnum(posix.E.INTR)) return error.WaitFailed;
        }
        if (status & 0x7f == 0) return @intCast((status >> 8) & 0xff); // WIFEXITED
        const sig = status & 0x7f;
        if (sig != 0x7f) return @intCast(128 + sig); // WIFSIGNALED
        return error.WaitFailed; // stopped, not exited (needs WUNTRACED; unreachable here)
    }

    pub fn resize(self: *Child, size: Size) ResizeError!void {
        var ws: posix.winsize = .{ .row = size.rows, .col = size.cols, .xpixel = 0, .ypixel = 0 };
        // posix.T.IOCSWINSZ exists on Linux only; darwin/BSD use the
        // classic TIOCSWINSZ request number (0x80087468).
        const tiocswinsz: c_ulong = if (builtin.os.tag.isDarwin())
            0x80087468
        else
            @intCast(posix.T.IOCSWINSZ);
        if (ioctl(self.master, tiocswinsz, @intFromPtr(&ws)) != 0) return error.IoctlFailed;
    }

    /// Closes the PTY master and frees spawn allocations. Reaping happens in
    /// `wait`; call that first on the normal path.
    pub fn close(self: *Child) void {
        _ = libc_close.close(self.master);
        self.master = -1;
        self.argv_z.deinit(self.allocator);
        if (self.envp_z) |e| e.deinit(self.allocator);
    }
};
