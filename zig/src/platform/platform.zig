//! Platform facade: compile-time dispatch to the OS backend.
//!
//! Both backends (posix.zig, windows.zig) expose identical `Terminal`,
//! `Child` and `SavedState` semantics; exactly one is analyzed per target.
//! The facade owns the target-independent vocabulary types (`ShellKind`,
//! `Size`) that the session layer uses.

const builtin = @import("builtin");

const impl = if (builtin.os.tag == .windows)
    @import("windows.zig")
else
    @import("posix.zig");

/// The wrapped shell, matching the Go reference's `history.Shell` set.
pub const ShellKind = enum { bash, zsh, fish, xonsh, nu, pwsh, powershell, cmd };

/// Terminal geometry in cells.
pub const Size = struct { rows: u16, cols: u16 };

/// State captured by `Terminal.enableRaw`, restored by `restore`.
pub const SavedState = impl.SavedState;

/// Raw-mode wrapper around the user's real terminal.
pub const Terminal = impl.Terminal;

/// True when stdin is attached to this platform's interactive terminal —
/// the session's startup check (posix: tcgetattr, windows: console mode).
pub const isInteractive = impl.Terminal.isInteractive;

/// The wrapped shell process, running under a PTY (posix) or pseudoconsole
/// (windows). The caller owns the argv/env composition (integration scripts,
/// marker env vars); the backend only supplies the process plumbing.
pub const Child = impl.Child;
