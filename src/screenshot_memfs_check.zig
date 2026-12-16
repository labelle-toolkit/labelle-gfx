//! wasm32-emscripten MEMFS runtime probe for `Screenshot.writeBmp`
//! (labelle-gfx#384).
//!
//! `zig build memfs-check` compiles this to a static library for
//! wasm32-emscripten, links it with `emcc`, runs the result under node and
//! expects exactly the sentinel line below on stdout. The compile-only
//! `screenshot_wasm_check.zig` proves `writeBmp` ANALYSES for emscripten;
//! this proves the write path (`std.Io.Threaded`, `Dir.createFile`, the
//! streaming write) really lands a file in MEMFS at runtime, and that the
//! bytes there are the BMP `encodeBmp` produced. The same kind of probe as
//! `tilemap/memfs_check.zig` (labelle-gfx#357).
//!
//! Needs `emcc` (emsdk) and `node` on PATH; CI's `memfs-check` job provides
//! both. Every failure prints a `MEMFS_CHECK_FAIL` line and exits non-zero,
//! so a missing sentinel never passes silently.

const std = @import("std");
const window_utils = @import("window_utils.zig");
const Screenshot = window_utils.Screenshot;

// Same root overrides as `screenshot_wasm_check.zig` and the tilemap probe:
// keep std's default panic / debug-io / log chain out of the wasm build, so
// only the screenshot path is exercised.
pub const panic = std.debug.no_panic;
pub const std_options_debug_io = std.Io.failing;
pub const std_options: std.Options = .{ .logFn = discardLog };

fn discardLog(
    comptime _: std.log.Level,
    comptime _: @TypeOf(.enum_literal),
    comptime _: []const u8,
    _: anytype,
) void {}

/// Printed on success, and nothing else. CI and the build step match it
/// exactly.
pub const sentinel = "MEMFS_CHECK_OK screenshot BMP written to and read back from MEMFS\n";

/// Relative on purpose: emscripten's cwd is `/`, and a relative path is how
/// a game names its screenshot.
const path = "probe.bmp";

/// A 3x2 RGBA image: an odd width, so each 9-byte BGR row needs 3 bytes of
/// padding, and two rows, so the bottom-up row order is checked too.
const width = 3;
const height = 2;
const pixels = [_]u8{
    255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, // red, green, blue
    255, 255, 255, 255, 0, 0, 0, 255, 10, 20, 30, 255, // white, black, (10,20,30)
};

fn say(msg: []const u8) void {
    _ = std.c.write(1, msg.ptr, msg.len);
}

fn fail(comptime what: []const u8) u8 {
    say("MEMFS_CHECK_FAIL: " ++ what ++ "\n");
    return 1;
}

pub fn main() u8 {
    const a = std.heap.c_allocator;
    Screenshot.writeBmp(a, path, &pixels, width, height) catch |err| {
        say("MEMFS_CHECK_FAIL: Screenshot.writeBmp(\"" ++ path ++ "\") returned error.");
        say(@errorName(err));
        say("\n");
        return 1;
    };

    // Read it back through the same std.Io path a game would use.
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const written = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 16)) catch |err| {
        say("MEMFS_CHECK_FAIL: reading \"" ++ path ++ "\" back returned error.");
        say(@errorName(err));
        say("\n");
        return 1;
    };
    defer a.free(written);

    const expected = Screenshot.encodeBmp(a, &pixels, width, height) catch return fail("encodeBmp out of memory");
    defer a.free(expected);

    // Header: "BM", the file size, and the pixel data size the padding implies.
    if (written.len < 54) return fail("file shorter than a BMP header");
    if (written[0] != 'B' or written[1] != 'M') return fail("no BM signature");
    const row_bytes = (width * 3 + 3) / 4 * 4; // 9 bytes of BGR padded to 12
    const file_size = std.mem.readInt(u32, written[2..6], .little);
    if (file_size != written.len) return fail("header file size != bytes in MEMFS");
    if (written.len != 54 + row_bytes * height) return fail("unexpected file size for a 3x2 24-bit BMP");
    if (std.mem.readInt(i32, written[18..22], .little) != width) return fail("header width != 3");
    if (@abs(std.mem.readInt(i32, written[22..26], .little)) != height) return fail("header height != 2");
    // And byte for byte what the host-tested encoder produces.
    if (!std.mem.eql(u8, written, expected)) return fail("bytes in MEMFS differ from encodeBmp");

    say(sentinel);
    return 0;
}
