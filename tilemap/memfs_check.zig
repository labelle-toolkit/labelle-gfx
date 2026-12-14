//! wasm32-emscripten MEMFS runtime probe for the tilemap loader
//! (labelle-gfx#357).
//!
//! `zig build memfs-check` compiles this to a static library for
//! wasm32-emscripten, links it with `emcc`, bundles `test/memfs/` into
//! MEMFS at `/fixtures` with `--preload-file` (the way a web build ships
//! its assets), runs the result under node and expects exactly the
//! sentinel line below on stdout. `wasm-check` only proves the loader
//! ANALYSES for emscripten; this proves a path-based `TileMap.load` (the
//! `.tmx` and its external `.tsx`, both read through `std.Io.Dir`) really
//! reads MEMFS at runtime in an emcc-linked build.
//!
//! Needs `emcc` (emsdk) and `node` on PATH; CI's `memfs-check` job
//! provides both. Every failure prints a `MEMFS_CHECK_FAIL` line and
//! exits non-zero, so a missing sentinel never passes silently.

const std = @import("std");
const tilemap = @import("src/root.zig");

// Same root overrides as `wasm_check.zig` (and labelle-assembler's
// generated wasm `main.zig`): keep std's default panic / debug-io / log
// chain out of the wasm build, so only the loader is exercised.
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
pub const sentinel = "MEMFS_CHECK_OK tmx+tsx loaded from MEMFS\n";

/// Where `--preload-file test/memfs@/fixtures` puts the map. Relative on
/// purpose: emscripten's cwd is `/`, and a relative path is how a game
/// names its assets.
const map_path = "fixtures/map.tmx";

fn say(msg: []const u8) void {
    _ = std.c.write(1, msg.ptr, msg.len);
}

fn fail(comptime what: []const u8) u8 {
    say("MEMFS_CHECK_FAIL: " ++ what ++ "\n");
    return 1;
}

pub fn main() u8 {
    var map = tilemap.TileMap.load(std.heap.c_allocator, map_path) catch |err| {
        say("MEMFS_CHECK_FAIL: TileMap.load(\"" ++ map_path ++ "\") returned error.");
        say(@errorName(err));
        say("\n");
        return 1;
    };
    defer map.deinit();

    // The `.tsx` is only reachable through the on-disk fallback (no
    // resolver), so these prove the SECOND MEMFS read too.
    if (map.tilesets.len != 1) return fail("expected 1 tileset");
    const ts = map.tilesets[0];
    if (ts.firstgid != 17) return fail("tileset firstgid != 17");
    if (!std.mem.eql(u8, ts.name, "shared")) return fail("tileset name != shared (the .tsx was not read)");
    if (ts.tile_count != 8 or ts.columns != 4) return fail("tileset tilecount/columns mismatch");
    if (!std.mem.eql(u8, ts.image_source, "art/shared.png")) return fail("tileset image_source not rebased to art/shared.png");

    if (map.tile_layers.len != 1) return fail("expected 1 tile layer");
    const layer = map.tile_layers[0];
    if (!std.mem.eql(u32, layer.data, &[_]u32{ 17, 18, 19, 20 })) return fail("layer data != 17,18,19,20");

    say(sentinel);
    return 0;
}
