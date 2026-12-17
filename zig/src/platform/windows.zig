//! Windows backend: ConPTY via CreatePseudoConsole.
//!
//! Only `kernel32.CreateProcessW` exists in std 0.17's
//! `std.os.windows.kernel32`; every other Win32 function used here is
//! declared below against the documented kernel32 ABI:
//!   HANDLE = *anyopaque, HRESULT = i32, BOOL = enum(c_int) { FALSE = 0, _ },
//!   DWORD = u32, WORD = u16, SIZE_T = usize, COORD = SHORT pair (i16 x2).

const std = @import("std");
const builtin = @import("builtin");
const windows = std.os.windows;
const kernel32 = std.os.windows.kernel32;

const platform = @import("platform.zig");
const Size = platform.Size;
const ShellKind = platform.ShellKind;

comptime {
    if (builtin.os.tag != .windows) @compileError("windows.zig is the Windows backend");
}

// --- Win32 types (documented layouts) ---

/// COORD is `SHORT X; SHORT Y` per the Win32 docs. Same 4 bytes as any other
/// sane encoding of two 16-bit halves; SHORT is the documented type, so it
/// wins over a packed-u16 pair for values near the sign boundary.
const COORD = extern struct { X: i16, Y: i16 };
const HPCON = windows.HANDLE;
const HRESULT = i32; // std 0.17 has no windows.HRESULT; documented width is 32-bit
const OVERLAPPED = opaque {};
const PROC_THREAD_ATTRIBUTE_LIST = opaque {}; // opaque; sized via InitializeProcThreadAttributeList

const SMALL_RECT = extern struct { Left: i16, Top: i16, Right: i16, Bottom: i16 };
const CONSOLE_SCREEN_BUFFER_INFO = extern struct {
    dwSize: COORD,
    dwCursorPosition: COORD,
    wAttributes: windows.WORD,
    srWindow: SMALL_RECT,
    dwMaximumWindowSize: COORD,
};

/// STARTUPINFOW with the attribute-list pointer appended (documented layout:
/// STARTUPINFOW followed by `PVOID lpAttributeList`).
const STARTUPINFOEXW = extern struct {
    StartupInfo: windows.STARTUPINFOW,
    lpAttributeList: ?*PROC_THREAD_ATTRIBUTE_LIST,
};

// --- kernel32 externs ---

extern "kernel32" fn CreatePipe(
    out_rd: *windows.HANDLE,
    out_wr: *windows.HANDLE,
    attrs: ?*windows.SECURITY_ATTRIBUTES,
    size: windows.DWORD,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn CreatePseudoConsole(
    size: COORD,
    input: windows.HANDLE,
    output: windows.HANDLE,
    flags: windows.DWORD,
    out_hpcon: *HPCON,
) callconv(.winapi) HRESULT;

extern "kernel32" fn ResizePseudoConsole(hpc: HPCON, size: COORD) callconv(.winapi) HRESULT;
extern "kernel32" fn ClosePseudoConsole(hpc: HPCON) callconv(.winapi) void;

extern "kernel32" fn ReadFile(
    handle: windows.HANDLE,
    buf: [*]u8,
    to_read: windows.DWORD,
    out_read: *windows.DWORD,
    overlapped: ?*OVERLAPPED,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn WriteFile(
    handle: windows.HANDLE,
    buf: [*]const u8,
    to_write: windows.DWORD,
    out_written: *windows.DWORD,
    overlapped: ?*OVERLAPPED,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn CloseHandle(handle: windows.HANDLE) callconv(.winapi) windows.BOOL;

extern "kernel32" fn GetStdHandle(which: windows.DWORD) callconv(.winapi) ?windows.HANDLE;

extern "kernel32" fn GetConsoleMode(handle: windows.HANDLE, out_mode: *windows.DWORD) callconv(.winapi) windows.BOOL;
extern "kernel32" fn SetConsoleMode(handle: windows.HANDLE, mode: windows.DWORD) callconv(.winapi) windows.BOOL;

extern "kernel32" fn GetConsoleScreenBufferInfo(handle: windows.HANDLE, out_info: *CONSOLE_SCREEN_BUFFER_INFO) callconv(.winapi) windows.BOOL;
extern "kernel32" fn SetConsoleScreenBufferSize(handle: windows.HANDLE, size: COORD) callconv(.winapi) windows.BOOL;

extern "kernel32" fn WaitForSingleObject(handle: windows.HANDLE, ms: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn WaitForMultipleObjects(count: windows.DWORD, handles: [*]const windows.HANDLE, all: windows.BOOL, ms: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn CreateEventW(attrs: ?*anyopaque, manual_reset: windows.BOOL, initial: windows.BOOL, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn SetEvent(handle: windows.HANDLE) callconv(.winapi) windows.BOOL;
extern "kernel32" fn CreateWaitableTimerExW(attrs: ?*anyopaque, name: ?[*:0]const u16, flags: windows.DWORD, access: windows.DWORD) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn SetWaitableTimer(timer: windows.HANDLE, due: *const i64, period: i32, routine: ?*const anyopaque, arg: ?*anyopaque, resume_system: windows.BOOL) callconv(.winapi) windows.BOOL;
extern "kernel32" fn GetExitCodeProcess(handle: windows.HANDLE, out_code: *windows.DWORD) callconv(.winapi) windows.BOOL;

extern "kernel32" fn InitializeProcThreadAttributeList(
    list: ?*PROC_THREAD_ATTRIBUTE_LIST,
    count: windows.DWORD,
    flags: windows.DWORD,
    out_size: *windows.SIZE_T,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn UpdateProcThreadAttribute(
    list: *PROC_THREAD_ATTRIBUTE_LIST,
    flags: windows.DWORD,
    attribute: windows.DWORD_PTR,
    value: *anyopaque,
    size: windows.SIZE_T,
    prev_value: ?*anyopaque,
    out_returned: ?*anyopaque,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn DeleteProcThreadAttributeList(list: *PROC_THREAD_ATTRIBUTE_LIST) callconv(.winapi) void;

extern "kernel32" fn GetFileAttributesW(path: [*:0]const u16) callconv(.winapi) windows.DWORD;

extern "kernel32" fn GetConsoleCP() callconv(.winapi) windows.DWORD;
extern "kernel32" fn SetConsoleCP(cp: windows.DWORD) callconv(.winapi) windows.BOOL;
extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) windows.DWORD;
extern "kernel32" fn SetConsoleOutputCP(cp: windows.DWORD) callconv(.winapi) windows.BOOL;

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn Sleep(ms: windows.DWORD) callconv(.winapi) void;

extern "kernel32" fn CreateFileW(
    name: [*:0]const u16,
    desired_access: windows.DWORD,
    share_mode: windows.DWORD,
    attrs: ?*windows.SECURITY_ATTRIBUTES,
    creation_disposition: windows.DWORD,
    flags_and_attributes: windows.DWORD,
    template_file: ?windows.HANDLE,
) callconv(.winapi) windows.HANDLE;

const INVALID_FILE_ATTRIBUTES: windows.DWORD = 0xFFFFFFFF;

const STD_INPUT_HANDLE: windows.DWORD = 0xFFFFFFF6; // (DWORD)(-10)
const STD_OUTPUT_HANDLE: windows.DWORD = 0xFFFFFFF5; // (DWORD)(-11)
const WAIT_OBJECT_0: windows.DWORD = 0;
const INFINITE: windows.DWORD = 0xFFFFFFFF;
/// PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE (docs: 0x00020016).
const PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE: windows.DWORD_PTR = 0x00020016;

// Console input mode flags (docs).
const ENABLE_PROCESSED_INPUT: windows.DWORD = 0x0001;
const ENABLE_LINE_INPUT: windows.DWORD = 0x0002;
const ENABLE_ECHO_INPUT: windows.DWORD = 0x0004;
const ENABLE_WINDOW_INPUT: windows.DWORD = 0x0008;
const ENABLE_VIRTUAL_TERMINAL_INPUT: windows.DWORD = 0x0200;
// Console output mode flag (docs): the child may emit VT, we must too.
const ENABLE_VIRTUAL_TERMINAL_PROCESSING: windows.DWORD = 0x0004;

/// STARTUPINFOW.dwFlags: std handles come from STARTUPINFO (here: null —
/// the pseudoconsole attribute supplies the child's console). Without it a
/// redirected parent stderr is handed down and bash with a non-tty stderr
/// starts non-interactive (Go reference: pty_windows.go siex.Flags).
const STARTF_USESTDHANDLES: windows.DWORD = 0x00000100;

const GENERIC_WRITE: windows.DWORD = 0x40000000;
const FILE_SHARE_READ: windows.DWORD = 0x00000001;
const OPEN_ALWAYS: windows.DWORD = 4;
/// FILE_APPEND_DATA: WriteFile on this handle appends (offset moves to EOF).
const FILE_APPEND_DATA: windows.DWORD = 0x00000004;
const FILE_ATTRIBUTE_NORMAL: windows.DWORD = 0x00000080;
const INVALID_HANDLE_VALUE: windows.HANDLE = @ptrFromInt(std.math.maxInt(usize));
const CP_UTF8: windows.DWORD = 65001;
const TEMP_PATH_WIDE: windows.DWORD = 260;

/// Console state captured by enableRaw: input mode, output VT mode and
/// both code pages. Code pages belong to the console and would otherwise
/// outlive wis, so restore puts every one of them back.
pub const SavedState = struct {
    input: windows.HANDLE,
    mode: windows.DWORD,
    output: windows.HANDLE = undefined,
    out_mode: windows.DWORD = 0,
    have_out_mode: bool = false,
    /// 0 = unknown (Get failed): skip restoring that code page.
    in_cp: windows.DWORD = 0,
    out_cp: windows.DWORD = 0,
};

pub const Terminal = struct {
    pub const EnableError = error{ NoConsole, SetModeFailed };
    pub const SizeError = error{ NoConsole, IoctlFailed };

    /// True when stdin is a console — the interactive-terminal check the
    /// session entry point performs (posix: tcgetattr).
    pub fn isInteractive() bool {
        const input = GetStdHandle(STD_INPUT_HANDLE) orelse return false;
        var mode: windows.DWORD = 0;
        return GetConsoleMode(input, &mode).toBool();
    }

    /// Raw console input: VT sequences delivered verbatim, no line editing,
    /// no echo, no signal processing. Mirrors the Go reference's
    /// `xterm.MakeRaw` on the Windows input handle, plus the console
    /// output the session speaks: VT processing on output and UTF-8 both
    /// ways (a CP932/CP437 console garbles the box drawing and icons).
    pub fn enableRaw() EnableError!SavedState {
        const input = GetStdHandle(STD_INPUT_HANDLE) orelse return error.NoConsole;
        var old: windows.DWORD = 0;
        if (!GetConsoleMode(input, &old).toBool()) return error.NoConsole;
        var raw = old;
        raw &= ~@as(windows.DWORD, ENABLE_PROCESSED_INPUT | ENABLE_LINE_INPUT | ENABLE_ECHO_INPUT);
        raw |= ENABLE_VIRTUAL_TERMINAL_INPUT | ENABLE_WINDOW_INPUT;
        if (!SetConsoleMode(input, raw).toBool()) return error.SetModeFailed;
        var saved = SavedState{ .input = input, .mode = old };

        const output = GetStdHandle(STD_OUTPUT_HANDLE);
        if (output != null and GetConsoleMode(output.?, &saved.out_mode).toBool()) {
            saved.output = output.?;
            saved.have_out_mode = true;
            _ = SetConsoleMode(output.?, saved.out_mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
        }
        saved.in_cp = GetConsoleCP();
        saved.out_cp = GetConsoleOutputCP();
        _ = SetConsoleCP(CP_UTF8);
        _ = SetConsoleOutputCP(CP_UTF8);
        return saved;
    }

    pub fn restore(saved: SavedState) void {
        _ = SetConsoleMode(saved.input, saved.mode);
        if (saved.have_out_mode) _ = SetConsoleMode(saved.output, saved.out_mode);
        if (saved.in_cp != 0) _ = SetConsoleCP(saved.in_cp);
        if (saved.out_cp != 0) _ = SetConsoleOutputCP(saved.out_cp);
    }

    /// The visible window size of the real console.
    pub fn getSize() SizeError!Size {
        const out = GetStdHandle(STD_OUTPUT_HANDLE) orelse return error.NoConsole;
        var info: CONSOLE_SCREEN_BUFFER_INFO = undefined;
        if (!GetConsoleScreenBufferInfo(out, &info).toBool()) return error.NoConsole;
        const cols: u16 = @intCast(@as(i32, info.srWindow.Right) - info.srWindow.Left + 1);
        const rows: u16 = @intCast(@as(i32, info.srWindow.Bottom) - info.srWindow.Top + 1);
        return .{ .rows = rows, .cols = cols };
    }

    /// Best effort: Windows apps cannot freely resize the user's console
    /// window, so this resizes the screen buffer of the output console.
    pub fn setSize(size: Size) SizeError!void {
        const out = GetStdHandle(STD_OUTPUT_HANDLE) orelse return error.NoConsole;
        if (!SetConsoleScreenBufferSize(out, .{
            .X = @intCast(size.cols),
            .Y = @intCast(size.rows),
        }).toBool()) return error.IoctlFailed;
    }
};

/// cmd.exe cannot source an init script and cannot escape `$P` inside its
/// own prompt, so the markers ride in through the PROMPT environment
/// variable. cmd's PROMPT syntax: `$E` = ESC, `$P` = path, `$G` = `>`, `\`
/// is literal. OSC sequences are terminated with ST (ESC `\` = `$E\`) —
/// cmd has no BEL escape, and the wiseline scanner (reference ansi.go)
/// accepts BEL or ST. Sequence: PS, CWDRAW;$P (raw cwd payload), the plain
/// `$P$G ` prompt, PE.
const cmd_prompt_value = "$E]6973;PS$E\\$E]6973;CWDRAW;$P$E\\$P$G $E]6973;PE$E\\";
/// Public: the session composes the same shape around a user-set PROMPT
/// (markers PS + CWDRAW + user prompt + PE) instead of this default.
pub const cmd_prompt_env_entry = "PROMPT=" ++ cmd_prompt_value;

/// Composes the UTF-16 environment block for CreateProcessW
/// (`KEY=VALUE\0` entries + final double NUL). Empty `env` inherits the
/// parent, except cmd.exe always gets the PROMPT marker injection (unless
/// the caller already supplied a PROMPT).
fn buildEnvBlock(
    allocator: std.mem.Allocator,
    shell: ShellKind,
    env: []const []const u8,
) error{ OutOfMemory, InvalidUtf8 }!?[:0]u16 {
    var prompt_seen = false;
    for (env) |entry| {
        if (entry.len >= 7 and std.ascii.eqlIgnoreCase(entry[0..7], "PROMPT=")) prompt_seen = true;
    }
    const need_prompt = shell == .cmd and !prompt_seen;
    if (env.len == 0 and !need_prompt) return null; // inherit

    var block: std.ArrayList(u16) = .empty;
    errdefer block.deinit(allocator);

    // KEY: a `[:0]u16` slice's len EXCLUDES its sentinel, so appendSlice
    // copies the text only — each entry's NUL separator is appended
    // explicitly. Without it every inherited variable fused into one giant
    // value (the first one's), and the shell lost PATH and everything else.
    for (env) |entry| {
        const entry16 = try std.unicode.utf8ToUtf16LeAllocZ(allocator, entry);
        defer allocator.free(entry16);
        try block.appendSlice(allocator, entry16);
        try block.append(allocator, 0);
    }
    if (need_prompt) {
        const entry16 = try std.unicode.utf8ToUtf16LeAllocZ(allocator, cmd_prompt_env_entry);
        defer allocator.free(entry16);
        try block.appendSlice(allocator, entry16);
        try block.append(allocator, 0);
    }
    try block.append(allocator, 0); // final NUL of the double-NUL terminator
    return try block.toOwnedSliceSentinel(allocator, 0);
}

/// Builds the mutable NUL-terminated UTF-16 command line, quoting every
/// argument with the classic CommandLineToArgvW rules (backslash runs and
/// embedded quotes).
fn buildCommandLine(allocator: std.mem.Allocator, argv: []const []const u8) error{ OutOfMemory, InvalidUtf8 }![:0]u16 {
    var line: std.ArrayList(u16) = .empty;
    errdefer line.deinit(allocator);
    for (argv, 0..) |arg, i| {
        if (i > 0) try line.append(allocator, ' ');
        const arg16 = try std.unicode.utf8ToUtf16LeAlloc(allocator, arg);
        defer allocator.free(arg16);
        try line.append(allocator, '"');
        var backslashes: usize = 0;
        for (arg16) |ch| {
            switch (ch) {
                '\\' => backslashes += 1,
                '"' => {
                    try line.appendNTimes(allocator, '\\', backslashes * 2 + 1);
                    backslashes = 0;
                    try line.append(allocator, '"');
                },
                else => {
                    try line.appendNTimes(allocator, '\\', backslashes);
                    backslashes = 0;
                    try line.append(allocator, ch);
                },
            }
        }
        try line.appendNTimes(allocator, '\\', backslashes * 2);
        try line.append(allocator, '"');
    }
    return try line.toOwnedSliceSentinel(allocator, 0);
}

pub const Child = struct {
    allocator: std.mem.Allocator,
    hpcon: HPCON,
    pipe_in: windows.HANDLE, // parent writes child stdin here
    pipe_out: windows.HANDLE, // parent reads child stdout here
    process: windows.HANDLE,
    thread: windows.HANDLE,

    pub const SpawnError = error{
        NoArgv,
        OutOfMemory,
        InvalidUtf8,
        PipeFailed,
        PseudoConsoleFailed,
        CreateProcessFailed,
    };
    pub const ReadError = error{ReadFailed};
    pub const WriteError = error{WriteFailed};
    pub const WaitError = error{WaitFailed};
    pub const ResizeError = error{ResizeFailed};

    pub fn spawn(
        allocator: std.mem.Allocator,
        shell: ShellKind,
        argv: []const []const u8,
        env: []const []const u8,
        size: Size,
    ) SpawnError!Child {
        if (argv.len == 0) return error.NoArgv;

        const app_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, argv[0]);
        defer allocator.free(app_w);
        const cmdline_w = try buildCommandLine(allocator, argv);
        defer allocator.free(cmdline_w);
        const env_block = try buildEnvBlock(allocator, shell, env);
        defer if (env_block) |b| allocator.free(b);

        var in_r: windows.HANDLE = undefined;
        var in_w: windows.HANDLE = undefined;
        var out_r: windows.HANDLE = undefined;
        var out_w: windows.HANDLE = undefined;
        if (!CreatePipe(&in_r, &in_w, null, 0).toBool()) return error.PipeFailed;
        if (!CreatePipe(&out_r, &out_w, null, 0).toBool()) {
            _ = CloseHandle(in_r);
            _ = CloseHandle(in_w);
            return error.PipeFailed;
        }

        var hpcon: HPCON = undefined;
        const hr = CreatePseudoConsole(.{
            .X = @intCast(size.cols),
            .Y = @intCast(size.rows),
        }, in_r, out_w, 0, &hpcon);
        if (hr != 0) {
            _ = CloseHandle(in_r);
            _ = CloseHandle(in_w);
            _ = CloseHandle(out_r);
            _ = CloseHandle(out_w);
            return error.PseudoConsoleFailed;
        }
        // conhost owns its own references to the child-side ends now.
        _ = CloseHandle(in_r);
        _ = CloseHandle(out_w);

        // Attribute list carrying the pseudoconsole. Backed by usize words
        // so the buffer meets the 8-byte alignment the list's fields need.
        var attr_size: windows.SIZE_T = 0;
        _ = InitializeProcThreadAttributeList(null, 1, 0, &attr_size); // FALSE, sets attr_size
        const attr_buf = allocator.alloc(usize, attr_size / @sizeOf(usize) + 1) catch {
            ClosePseudoConsole(hpcon);
            _ = CloseHandle(in_w);
            _ = CloseHandle(out_r);
            return error.OutOfMemory;
        };
        const attr: *PROC_THREAD_ATTRIBUTE_LIST = @ptrCast(attr_buf.ptr);
        if (!InitializeProcThreadAttributeList(attr, 1, 0, &attr_size).toBool()) {
            allocator.free(attr_buf);
            ClosePseudoConsole(hpcon);
            _ = CloseHandle(in_w);
            _ = CloseHandle(out_r);
            return error.PseudoConsoleFailed;
        }
        var attr_ready = false;
        errdefer if (attr_ready) DeleteProcThreadAttributeList(attr);
        errdefer allocator.free(attr_buf);
        errdefer {
            ClosePseudoConsole(hpcon);
            _ = CloseHandle(in_w);
            _ = CloseHandle(out_r);
        }
        if (!UpdateProcThreadAttribute(
            attr,
            0,
            PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
            hpcon,
            @sizeOf(HPCON),
            null,
            null,
        ).toBool()) return error.PseudoConsoleFailed;
        attr_ready = true;

        var siex: STARTUPINFOEXW = std.mem.zeroes(STARTUPINFOEXW);
        siex.StartupInfo.cb = @sizeOf(STARTUPINFOEXW);
        // Null std handles + STARTF_USESTDHANDLES: the child gets the
        // pseudoconsole for all three. Without it a redirected parent
        // stderr is handed down, and bash with a non-tty stderr starts
        // non-interactive (no prompt, --init-file never read).
        siex.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        siex.lpAttributeList = attr;
        var pi: windows.PROCESS.INFORMATION = undefined;

        const ok = kernel32.CreateProcessW(
            app_w.ptr,
            cmdline_w.ptr,
            null,
            null,
            windows.BOOL.FALSE, // the pseudoconsole attribute wires the child's stdio
            .{ .extended_startupinfo_present = true, .create_unicode_environment = true },
            if (env_block) |b| b.ptr else null,
            null,
            @ptrCast(&siex),
            &pi,
        );
        if (!ok.toBool()) return error.CreateProcessFailed;

        // The attribute list is consumed by CreateProcessW.
        DeleteProcThreadAttributeList(attr);
        allocator.free(attr_buf);

        return .{
            .allocator = allocator,
            .hpcon = hpcon,
            .pipe_in = in_w,
            .pipe_out = out_r,
            .process = pi.hProcess,
            .thread = pi.hThread,
        };
    }

    /// Reads one chunk of child output through the ConPTY pipes.
    /// Synchronous ReadFile: 0 bytes = EOF (conhost closed after
    /// ClosePseudoConsole).
    pub fn read(self: *Child, buf: []u8) ReadError!usize {
        if (buf.len == 0) return 0;
        var got: windows.DWORD = 0;
        const want: windows.DWORD = @intCast(@min(buf.len, 1 << 30));
        if (!ReadFile(self.pipe_out, buf.ptr, want, &got, null).toBool()) return error.ReadFailed;
        return got;
    }

    pub fn write(self: *Child, bytes: []const u8) WriteError!usize {
        if (bytes.len == 0) return 0;
        var wrote: windows.DWORD = 0;
        const want: windows.DWORD = @intCast(@min(bytes.len, 1 << 30));
        if (!WriteFile(self.pipe_in, bytes.ptr, want, &wrote, null).toBool()) return error.WriteFailed;
        return wrote;
    }

    /// Blocks until the child exits and returns its (truncated) exit code.
    pub fn wait(self: *Child) WaitError!u8 {
        if (WaitForSingleObject(self.process, INFINITE) != WAIT_OBJECT_0) return error.WaitFailed;
        var code: windows.DWORD = 0;
        if (!GetExitCodeProcess(self.process, &code).toBool()) return error.WaitFailed;
        return @truncate(code);
    }

    pub fn resize(self: *Child, size: Size) ResizeError!void {
        const hr = ResizePseudoConsole(self.hpcon, .{
            .X = @intCast(size.cols),
            .Y = @intCast(size.rows),
        });
        if (hr != 0) return error.ResizeFailed;
    }

    /// Tears down the pseudoconsole (conhost closes, child sees EOF) and
    /// every retained handle. Call after `wait` on the normal path.
    pub fn close(self: *Child) void {
        ClosePseudoConsole(self.hpcon);
        _ = CloseHandle(self.pipe_in);
        _ = CloseHandle(self.pipe_out);
        _ = CloseHandle(self.thread);
        _ = CloseHandle(self.process);
    }
};

/// Locates Git for Windows' bash.exe in the standard install locations.
/// C:\Windows\System32\bash.exe (the WSL launcher) is deliberately absent
/// from the probe list — it must never be picked as "Git Bash".
/// Returns a UTF-8 path owned by the allocator, or null when not found.
pub fn findGitBash(allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
    const fixed = [_][]const u8{
        "C:\\Program Files\\Git\\bin\\bash.exe",
        "C:\\Program Files (x86)\\Git\\bin\\bash.exe",
    };
    for (fixed) |path| {
        if (fileExists(allocator, path)) return try allocator.dupe(u8, path);
    }
    const lad = getLocalAppData(allocator) orelse return null;
    defer allocator.free(lad);
    const path = try std.fmt.allocPrint(allocator, "{s}\\Programs\\Git\\bin\\bash.exe", .{lad});
    defer allocator.free(path);
    if (fileExists(allocator, path)) return try allocator.dupe(u8, path);
    return null;
}

/// Reports a path's existence (session lookPath uses this on Windows).
pub fn fileExists(allocator: std.mem.Allocator, path: []const u8) bool {
    const path16 = std.unicode.utf8ToUtf16LeAllocZ(allocator, path) catch return false;
    defer allocator.free(path16);
    return GetFileAttributesW(path16.ptr) != INVALID_FILE_ATTRIBUTES;
}

/// LOCALAPPDATA from the PEB environment (std 0.17 has no getenv surface).
pub fn getLocalAppData(allocator: std.mem.Allocator) ?[]u8 {
    const env = windows.peb().ProcessParameters.Environment;
    const needle = std.unicode.utf8ToUtf16LeStringLiteral("LOCALAPPDATA");
    var i: usize = 0;
    while (env[i] != 0) {
        var end = i;
        while (env[end] != 0) : (end += 1) {}
        const entry = env[i..end];
        if (entry.len > needle.len and windows.eqlIgnoreCaseWtf16(entry[0..needle.len], needle) and entry[needle.len] == '=') {
            return std.unicode.utf16LeToUtf8Alloc(allocator, entry[needle.len + 1 ..]) catch null;
        }
        i = end + 1;
    }
    return null;
}

test "env block: each entry NUL-terminated, block ends in a double NUL" {
    const a = std.testing.allocator;
    const block = (try buildEnvBlock(a, .bash, &.{ "A=1", "B=2" })).?;
    defer a.free(block);
    const want = [_]u16{ 'A', '=', '1', 0, 'B', '=', '2', 0, 0 };
    try std.testing.expectEqualSlices(u16, &want, block);
}

test "cmd PROMPT marker composition" {
    // PS, CWDRAW;$P, plain $P$G, PE — each OSC terminated with ST ($E\).
    try std.testing.expectEqualStrings(
        "PROMPT=$E]6973;PS$E\\$E]6973;CWDRAW;$P$E\\$P$G $E]6973;PE$E\\",
        cmd_prompt_env_entry,
    );
}

// ================= parent-side session helpers =================
//
// The session loop on Windows cannot poll two fds like posix.zig's
// `std.posix.poll` over [stdin, master]; instead reader threads block in
// ReadFile and hand chunks to the loop through queues. Everything the
// loop needs from the OS side lives here, declared against the
// documented kernel32 ABI — no CRT fd functions (main.zig's rawWrite
// comment: GetStdHandle takes the -10/-11/-12 pseudo-constants, not
// Unix fds, and CRT writes on console handles are a separate world).

/// Reads one chunk from the real console's input buffer. Blocks until a
/// key arrives; 0 = the console is gone (loop stops polling stdin).
pub fn readStdin(buf: []u8) error{ReadFailed}!usize {
    if (buf.len == 0) return 0;
    const input = GetStdHandle(STD_INPUT_HANDLE) orelse return error.ReadFailed;
    var got: windows.DWORD = 0;
    const want: windows.DWORD = @intCast(@min(buf.len, 1 << 30));
    if (!ReadFile(input, buf.ptr, want, &got, null).toBool()) return error.ReadFailed;
    return got;
}

/// Blocking console write (stdout/stderr). KEY: GetStdHandle takes the
/// pseudo-constants, NOT Unix fds.
pub fn writeConsole(fd: i32, bytes: []const u8) void {
    const which: windows.DWORD = if (fd == 1) STD_OUTPUT_HANDLE else 0xFFFFFFF4; // -12
    const h = GetStdHandle(which) orelse return;
    var off: usize = 0;
    while (off < bytes.len) {
        var n: windows.DWORD = 0;
        const want: windows.DWORD = @intCast(@min(bytes.len - off, 1 << 30));
        if (!WriteFile(h, bytes.ptr + off, want, &n, null).toBool() or n == 0) return;
        off += n;
    }
}

/// The parent environment, one `KEY=VALUE` UTF-8 entry at a time (posix:
/// c.environ). Allocations are the caller's problem.
pub fn environAlloc(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged([]const u8)) !void {
    const env = windows.peb().ProcessParameters.Environment;
    var i: usize = 0;
    while (env[i] != 0) {
        var end = i;
        while (env[end] != 0) : (end += 1) {}
        const entry16 = env[i..end];
        const entry8 = try std.unicode.utf16LeToUtf8Alloc(allocator, entry16);
        try out.append(allocator, entry8);
        i = end + 1;
    }
}

/// getenv for the parent's environment, allocation-free: the value is
/// copied into `out_buf` and returned as a slice of it. Null when unset,
/// invalid UTF-8, or the buffer is too small. (Session callers treat the
/// result as transient; `getEnvAlloc` is the owned variant.)
pub fn getEnvBuf(name: []const u8, out_buf: []u8) ?[]const u8 {
    const env = windows.peb().ProcessParameters.Environment;
    var name16_buf: [64]u16 = undefined;
    if (name.len * 2 > name16_buf.len) return null;
    const name_len = std.unicode.utf8ToUtf16Le(name16_buf[0..], name) catch return null;
    const name16 = name16_buf[0..name_len];
    var i: usize = 0;
    while (env[i] != 0) {
        var end = i;
        while (env[end] != 0) : (end += 1) {}
        const entry = env[i..end];
        if (entry.len > name_len and windows.eqlIgnoreCaseWtf16(entry[0..name_len], name16) and entry[name_len] == '=') {
            const value = entry[name_len + 1 ..];
            // KEY: utf16LeToUtf8 does not bounds-check `out_buf` (release
            // builds write past it, safe builds panic), so the size is
            // checked first — that is what makes "null when too small" true.
            if (std.unicode.calcWtf8Len(value) > out_buf.len) return null;
            const need = std.unicode.utf16LeToUtf8(out_buf, value) catch return null;
            return out_buf[0..need];
        }
        i = end + 1;
    }
    return null;
}

/// Opens (or creates) an append-mode debug log file. The session keeps
/// this handle open for its whole lifetime, like the posix open(2) path.
pub fn openAppend(allocator: std.mem.Allocator, path: []const u8) error{ OutOfMemory, InvalidUtf8, NameTooLong, OpenFailed }!windows.HANDLE {
    const path16 = std.unicode.utf8ToUtf16LeAllocZ(allocator, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUtf8 => return error.InvalidUtf8,
    };
    defer allocator.free(path16);
    const h = CreateFileW(
        path16.ptr,
        GENERIC_WRITE | FILE_APPEND_DATA,
        FILE_SHARE_READ,
        null,
        OPEN_ALWAYS,
        FILE_ATTRIBUTE_NORMAL,
        null,
    );
    if (h == INVALID_HANDLE_VALUE) return error.OpenFailed;
    return h;
}

/// One debug-line append write on a FILE_APPEND_DATA handle.
pub fn writeAppend(h: windows.HANDLE, bytes: []const u8) void {
    var n: windows.DWORD = 0;
    const want: windows.DWORD = @intCast(@min(bytes.len, 1 << 30));
    if (!WriteFile(h, bytes.ptr, want, &n, null).toBool()) return;
}

/// Milliseconds since boot — the echo-gate monotonic clock (posix:
/// CLOCK_MONOTONIC; GetTickCount64 is the documented tick counterpart).
pub fn monoMs() i64 {
    return @intCast(GetTickCount64());
}

/// One 8 ms loop tick (posix: the poll timeout). Sleep is the documented
/// console-safe delay; the loop's cadence, not its precision, matters.
pub fn sleepTick() void {
    Sleep(8);
}

/// The session loop's wake-up: reader threads, the exit waiter and the
/// completion worker signal the event; the loop sleeps on it instead of
/// polling. KEY: Sleep and plain wait timeouts round up to the system
/// timer step (~15.6 ms), and a keystroke crosses the loop three times
/// (key, echo, result), so polling cost ~46 ms per key. The deadline comes
/// from a high-resolution waitable timer, so short waits stay short.
const LoopWaker = struct { event: windows.HANDLE, timer: windows.HANDLE };
var loop_waker: ?LoopWaker = null;

pub fn initLoopWaker() void {
    const event = CreateEventW(null, .FALSE, .FALSE, null) orelse return;
    const high_resolution: windows.DWORD = 0x2; // CREATE_WAITABLE_TIMER_HIGH_RESOLUTION (Windows 10 1803+)
    const timer_all_access: windows.DWORD = 0x1F0003;
    const timer = CreateWaitableTimerExW(null, null, high_resolution, timer_all_access) orelse
        CreateWaitableTimerExW(null, null, 0, timer_all_access) orelse {
        _ = CloseHandle(event);
        return;
    };
    loop_waker = .{ .event = event, .timer = timer };
}

/// Wakes the loop (any thread).
pub fn wakeLoop() void {
    if (loop_waker) |w| _ = SetEvent(w.event);
}

/// Starts the deadline that waitLoopArmed ends at.
pub fn armLoop(ms: u32) void {
    const w = loop_waker orelse return;
    const due: i64 = -@as(i64, ms) * 10_000; // relative, 100 ns units
    _ = SetWaitableTimer(w.timer, &due, 0, null, null, .FALSE);
}

/// Sleeps until wakeLoop or the armed deadline; true when the deadline
/// passed. Without a waker it falls back to the old tick.
pub fn waitLoopArmed() bool {
    const w = loop_waker orelse {
        Sleep(8);
        return true;
    };
    const handles = [2]windows.HANDLE{ w.event, w.timer };
    const r = WaitForMultipleObjects(2, &handles, .FALSE, 0xFFFFFFFF);
    if (r == 0) return false;
    if (r != 1) Sleep(8); // WAIT_FAILED: never spin
    return true;
}

/// Sleeps until wakeLoop or ms pass.
pub fn waitLoop(ms: u32) void {
    armLoop(ms);
    _ = waitLoopArmed();
}

/// Closes a file/console handle (debug log teardown).
pub fn closeHandle(h: windows.HANDLE) void {
    _ = CloseHandle(h);
}

/// Milliseconds since the Unix epoch, for the debug log's time stamps.
pub fn realtimeMs() i64 {
    var now: std.os.windows.FILETIME = undefined;
    GetSystemTimeAsFileTime(&now);
    // FILETIME: 100-ns intervals since 1601-01-01; the Unix epoch is
    // 116444736000000000 intervals earlier (documented constant).
    const unix_offset: u64 = 116444736000000000;
    const intervals: u64 = (@as(u64, now.dwHighDateTime) << 32) | now.dwLowDateTime;
    if (intervals < unix_offset) return 0;
    return @intCast((intervals - unix_offset) / 10000);
}

extern "kernel32" fn GetSystemTimeAsFileTime(out: *std.os.windows.FILETIME) callconv(.winapi) void;
extern "kernel32" fn GetTempPathW(buf_len: windows.DWORD, buf: [*]u16) callconv(.winapi) windows.DWORD;

/// The user's temp dir (UTF-8, allocated): %TEMP%, %TMP, then the
/// documented fallback GetTempPathW (ANSI system default).
pub fn tempDirAlloc(allocator: std.mem.Allocator) error{ OutOfMemory }![]u8 {
    if (getEnvAlloc(allocator, "TEMP") catch null) |t| {
        if (t.len > 0) return t;
        allocator.free(t);
    }
    if (getEnvAlloc(allocator, "TMP") catch null) |t| {
        if (t.len > 0) return t;
        allocator.free(t);
    }
    const buf16 = allocator.alloc(u16, TEMP_PATH_WIDE) catch return error.OutOfMemory;
    defer allocator.free(buf16);
    const n = GetTempPathW(@intCast(buf16.len), buf16.ptr);
    if (n == 0 or n >= buf16.len) return allocator.dupe(u8, "\\temp") catch error.OutOfMemory;
    return std.unicode.utf16LeToUtf8Alloc(allocator, buf16[0..n]) catch error.OutOfMemory;
}

/// getenv, allocating the UTF-8 result (session envVal's Windows twin).
pub fn getEnvAlloc(allocator: std.mem.Allocator, name: []const u8) error{OutOfMemory}!?[]u8 {
    const env = windows.peb().ProcessParameters.Environment;
    var name16_buf: [64]u16 = undefined;
    if (name.len * 2 > name16_buf.len) return null;
    const name_len = std.unicode.utf8ToUtf16Le(name16_buf[0..], name) catch return null;
    const name16 = name16_buf[0..name_len];
    var i: usize = 0;
    while (env[i] != 0) {
        var end = i;
        while (env[end] != 0) : (end += 1) {}
        const entry = env[i..end];
        if (entry.len > name_len and windows.eqlIgnoreCaseWtf16(entry[0..name_len], name16) and entry[name_len] == '=') {
            const value = entry[name_len + 1 ..];
            return std.unicode.utf16LeToUtf8Alloc(allocator, value) catch error.OutOfMemory;
        }
        i = end + 1;
    }
    return null;
}

// ================= generator processes (gen.zig runCommand) =================

extern "kernel32" fn CreateJobObjectW(attrs: ?*windows.SECURITY_ATTRIBUTES, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn AssignProcessToJobObject(job: windows.HANDLE, process: windows.HANDLE) callconv(.winapi) windows.BOOL;
extern "kernel32" fn TerminateJobObject(job: windows.HANDLE, exit_code: windows.UINT) callconv(.winapi) windows.BOOL;
extern "kernel32" fn TerminateProcess(process: windows.HANDLE, exit_code: windows.UINT) callconv(.winapi) windows.BOOL;
extern "kernel32" fn ResumeThread(thread: windows.HANDLE) callconv(.winapi) windows.DWORD;
extern "kernel32" fn SetHandleInformation(handle: windows.HANDLE, mask: windows.DWORD, flags: windows.DWORD) callconv(.winapi) windows.BOOL;

const HANDLE_FLAG_INHERIT: windows.DWORD = 0x1;
const GENERIC_READ: windows.DWORD = 0x80000000;
const FILE_SHARE_WRITE: windows.DWORD = 0x00000002;
const OPEN_EXISTING: windows.DWORD = 3;
const PROC_THREAD_ATTRIBUTE_HANDLE_LIST: windows.DWORD_PTR = 0x00020002;

extern "kernel32" fn CancelSynchronousIo(thread: windows.HANDLE) callconv(.winapi) windows.BOOL;

fn openNul(access: windows.DWORD, sa: *windows.SECURITY_ATTRIBUTES) ?windows.HANDLE {
    const h = CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("NUL"), access, FILE_SHARE_READ | FILE_SHARE_WRITE, sa, OPEN_EXISTING, 0, null);
    return if (h == INVALID_HANDLE_VALUE) null else h;
}

fn msUntil(deadline: u64) windows.DWORD {
    const now = GetTickCount64();
    return if (now >= deadline) 0 else @intCast(@min(deadline - now, INFINITE - 1));
}

/// Drains a generator's stdout pipe until every writer closed it; past
/// max_out it keeps reading (the child must not block) but stores nothing.
const PipeReader = struct {
    allocator: std.mem.Allocator,
    pipe: windows.HANDLE,
    max_out: usize,
    buf: std.ArrayList(u8) = .empty,
    over: bool = false,
    oom: bool = false,

    fn run(r: *PipeReader) void {
        var chunk: [8192]u8 = undefined;
        while (true) {
            var got: windows.DWORD = 0;
            if (!ReadFile(r.pipe, &chunk, chunk.len, &got, null).toBool() or got == 0) return;
            if (r.over or r.oom) continue;
            if (r.buf.items.len + got > r.max_out) {
                r.over = true;
                continue;
            }
            r.buf.appendSlice(r.allocator, chunk[0..got]) catch {
                r.oom = true;
            };
        }
    }
};

/// lookPathExe resolves a generator's argv[0] like Go's exec.LookPath: a
/// name with a separator is used as-is; a bare name is searched on PATH
/// with the PATHEXT extensions (an extensionless file such as nodejs'
/// `npm` sh script cannot be started), never in the cwd — a repo could
/// plant a git.exe there.
fn lookPathExe(allocator: std.mem.Allocator, name: []const u8) ?[]u8 {
    if (std.mem.indexOfAny(u8, name, "/\\:") != null) {
        return if (fileExists(allocator, name)) allocator.dupe(u8, name) catch null else null;
    }
    const exts = [_][]const u8{ "", ".exe", ".com", ".bat", ".cmd" };
    const has_ext = std.mem.indexOfScalar(u8, name, '.') != null;
    const path_env = (getEnvAlloc(allocator, "PATH") catch return null) orelse return null;
    defer allocator.free(path_env);
    var it = std.mem.splitScalar(u8, path_env, ';');
    while (it.next()) |raw| {
        const dir = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " \""), "\\");
        if (dir.len == 0 or std.mem.eql(u8, dir, ".")) continue;
        for (exts) |ext| {
            if (ext.len == 0 and !has_ext) continue;
            const cand = std.fmt.allocPrint(allocator, "{s}\\{s}{s}", .{ dir, name, ext }) catch return null;
            if (fileExists(allocator, cand)) return cand;
            allocator.free(cand);
        }
    }
    return null;
}

/// runCaptured runs argv in cwd with stdin and stderr on NUL and returns
/// its stdout (caller frees), or null on any failure: not found, spawn,
/// non-zero exit, timeout, output over max_out — gen.zig runCommand's
/// contract (Go's cmd.Output()). KEY: the child starts suspended inside a
/// Job Object, so a timeout kills every process it started: Git's sh.exe
/// is a launcher, msys shells break the Windows parent chain, and a
/// backgrounded grandchild would otherwise hold the pipe open.
pub fn runCaptured(allocator: std.mem.Allocator, argv: []const []const u8, cwd: []const u8, timeout_ms: u64, max_out: usize) ?[]u8 {
    if (argv.len == 0) return null;
    const exe = lookPathExe(allocator, argv[0]) orelse return null;
    defer allocator.free(exe);
    const app_w = std.unicode.utf8ToUtf16LeAllocZ(allocator, exe) catch return null;
    defer allocator.free(app_w);
    const cmdline_w = buildCommandLine(allocator, argv) catch return null;
    defer allocator.free(cmdline_w);
    const cwd_w: ?[:0]u16 = if (cwd.len == 0) null else std.unicode.utf8ToUtf16LeAllocZ(allocator, cwd) catch return null;
    defer if (cwd_w) |w| allocator.free(w);

    const job = CreateJobObjectW(null, null) orelse return null;
    defer _ = CloseHandle(job);

    var sa: windows.SECURITY_ATTRIBUTES = .{
        .nLength = @sizeOf(windows.SECURITY_ATTRIBUTES),
        .lpSecurityDescriptor = null,
        .bInheritHandle = .TRUE,
    };
    var out_r: windows.HANDLE = undefined;
    var pi: windows.PROCESS.INFORMATION = undefined;
    {
        var out_w: windows.HANDLE = undefined;
        if (!CreatePipe(&out_r, &out_w, &sa, 0).toBool()) return null;
        defer _ = CloseHandle(out_w); // the child holds its own copy
        _ = SetHandleInformation(out_r, HANDLE_FLAG_INHERIT, 0); // ours alone
        // KEY: separate NUL handles for stdin and stderr, as Go opens them.
        // One shared handle made msys `sh -c "ls ..."` hang at exit until
        // the timeout, ~1 run in 50, its output already complete.
        const nul_in = openNul(GENERIC_READ, &sa) orelse {
            _ = CloseHandle(out_r);
            return null;
        };
        defer _ = CloseHandle(nul_in);
        const nul_err = openNul(GENERIC_WRITE, &sa) orelse {
            _ = CloseHandle(out_r);
            return null;
        };
        defer _ = CloseHandle(nul_err);
        // Hand down only these handles (Go does the same): not every
        // inheritable handle this process holds, nor a pipe another
        // generator thread is creating at the same moment.
        var inherit = [_]windows.HANDLE{ nul_in, out_w, nul_err };
        var attr_size: windows.SIZE_T = 0;
        _ = InitializeProcThreadAttributeList(null, 1, 0, &attr_size); // sizes only
        const attr_buf = allocator.alloc(usize, attr_size / @sizeOf(usize) + 1) catch {
            _ = CloseHandle(out_r);
            return null;
        };
        defer allocator.free(attr_buf);
        const attr: *PROC_THREAD_ATTRIBUTE_LIST = @ptrCast(attr_buf.ptr);
        if (!InitializeProcThreadAttributeList(attr, 1, 0, &attr_size).toBool()) {
            _ = CloseHandle(out_r);
            return null;
        }
        defer DeleteProcThreadAttributeList(attr);
        if (!UpdateProcThreadAttribute(attr, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, &inherit, @sizeOf(@TypeOf(inherit)), null, null).toBool()) {
            _ = CloseHandle(out_r);
            return null;
        }
        var siex: STARTUPINFOEXW = std.mem.zeroes(STARTUPINFOEXW);
        siex.StartupInfo.cb = @sizeOf(STARTUPINFOEXW);
        siex.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        siex.StartupInfo.hStdInput = nul_in;
        siex.StartupInfo.hStdOutput = out_w;
        siex.StartupInfo.hStdError = nul_err;
        siex.lpAttributeList = attr;
        if (!kernel32.CreateProcessW(
            app_w.ptr,
            cmdline_w.ptr,
            null,
            null,
            .TRUE,
            .{ .create_suspended = true, .extended_startupinfo_present = true },
            null,
            if (cwd_w) |w| w.ptr else null,
            @ptrCast(&siex),
            &pi,
        ).toBool()) {
            _ = CloseHandle(out_r);
            return null;
        }
    }
    defer _ = CloseHandle(out_r);
    defer _ = CloseHandle(pi.hThread);
    defer _ = CloseHandle(pi.hProcess);
    if (!AssignProcessToJobObject(job, pi.hProcess).toBool()) {
        _ = TerminateProcess(pi.hProcess, 1);
        return null;
    }
    _ = ResumeThread(pi.hThread);

    // A thread blocked in ReadFile, as Go reads it: no polling, and the end
    // of output is seen the moment the last writer closes.
    var reader: PipeReader = .{ .allocator = allocator, .pipe = out_r, .max_out = max_out };
    const thread = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, PipeReader.run, .{&reader}) catch {
        _ = TerminateJobObject(job, 1);
        return null;
    };
    const deadline = GetTickCount64() + timeout_ms;
    var failed = WaitForSingleObject(pi.hProcess, msUntil(deadline)) != WAIT_OBJECT_0;
    // The child exited: wait for end of output (a backgrounded survivor
    // may still hold the pipe) within the same deadline.
    if (!failed) failed = WaitForSingleObject(thread.getHandle(), msUntil(deadline)) != WAIT_OBJECT_0;
    if (failed) {
        _ = TerminateJobObject(job, 1); // closes every writer: ReadFile ends
        _ = CancelSynchronousIo(thread.getHandle()); // a writer outside the job
    }
    thread.join();
    var buf = reader.buf;
    if (reader.over or reader.oom) failed = true;
    var code: windows.DWORD = 1;
    if (!failed and (!GetExitCodeProcess(pi.hProcess, &code).toBool() or code != 0)) failed = true;
    if (failed) {
        buf.deinit(allocator);
        return null;
    }
    // Success leaves whatever the generator started running (an adb or
    // gradle daemon), as Go and the Unix path do.
    return buf.toOwnedSlice(allocator) catch {
        buf.deinit(allocator);
        return null;
    };
}
