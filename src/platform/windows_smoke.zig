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

    _ = &platform.Child.spawn;
    _ = &platform.Child.read;
    _ = &platform.Child.write;
    _ = &platform.Child.wait;
    _ = &platform.Child.resize;
    _ = &platform.Child.close;
    _ = &windows_backend.findGitBash;
}

pub fn main() !void {}
