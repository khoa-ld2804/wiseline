//! Cross-compile smoke for the windows backend: references every public
//! entrypoint of the windows facade so each function body is analyzed when
//! building for x86_64-windows. Not wired into build.zig — build it with:
//!
//!   ~/.local/lib/zig-0.17.1/zig build-exe -target x86_64-windows \
//!       src/platform/windows_smoke.zig -femit-bin=/tmp/opencode/wis_smoke.exe

const platform = @import("platform.zig");
const windows_backend = @import("windows.zig");

comptime {
    _ = &platform.Terminal.enableRaw;
    _ = &platform.Terminal.restore;
    _ = &platform.Terminal.getSize;
    _ = &platform.Terminal.setSize;
    _ = &platform.isInteractive;

    _ = &platform.Child.spawn;
    _ = &platform.Child.read;
    _ = &platform.Child.write;
    _ = &platform.Child.wait;
    _ = &platform.Child.resize;
    _ = &platform.Child.close;
    _ = &windows_backend.findGitBash;
    _ = &windows_backend.fileExists;
    _ = &windows_backend.getLocalAppData;
    _ = &windows_backend.readStdin;
    _ = &windows_backend.writeConsole;
    _ = &windows_backend.environAlloc;
    _ = &windows_backend.getEnvBuf;
    _ = &windows_backend.getEnvAlloc;
    _ = &windows_backend.openAppend;
    _ = &windows_backend.writeAppend;
    _ = &windows_backend.closeHandle;
    _ = &windows_backend.monoMs;
    _ = &windows_backend.realtimeMs;
    _ = &windows_backend.sleepTick;
    _ = &windows_backend.tempDirAlloc;
    _ = &windows_backend.cmd_prompt_env_entry;
}

pub fn main() !void {}
