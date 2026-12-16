//! wasm32-emscripten analysis probe for `Screenshot.writeBmp`
//! (labelle-gfx#372).
//!
//! `zig build wasm-check` compiles this for wasm32-emscripten next to
//! `tilemap/wasm_check.zig`. Nothing runs: the point is that `writeBmp`,
//! which a web build now reaches (it writes into MEMFS instead of returning
//! `FilesystemUnavailable`), analyses on that target. The root overrides are
//! the same three as the tilemap probe, for the same reason (see its module
//! doc): they keep std's default panic/log/debug-io chain, which reaches
//! `std.Io.Threaded` on its own, out of the probe.

const std = @import("std");
const window_utils = @import("window_utils.zig");

pub const panic = std.debug.no_panic;
pub const std_options_debug_io = std.Io.failing;
pub const std_options: std.Options = .{ .logFn = discardLog };

fn discardLog(
    comptime _: std.log.Level,
    comptime _: @TypeOf(.enum_literal),
    comptime _: []const u8,
    _: anytype,
) void {}

// Without this, re-adding `.emscripten` to the gate would turn the rest of
// `writeBmp` into dead code after its early `FilesystemUnavailable` return,
// and this probe would still compile without analysing the write path.
comptime {
    if (!window_utils.has_filesystem)
        @compileError("wasm32-emscripten must take the MEMFS write path of Screenshot.writeBmp (labelle-gfx#372)");
}

export fn labelle_screenshot_wasm_probe() bool {
    const px = [_]u8{ 255, 0, 0, 255 };
    // c_allocator, like every emcc-linked consumer: with libc linked,
    // emscripten's malloc owns the heap.
    window_utils.Screenshot.writeBmp(std.heap.c_allocator, "probe.bmp", &px, 1, 1) catch return false;
    return true;
}
