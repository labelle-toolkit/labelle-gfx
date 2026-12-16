const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const core_dep = b.dependency("labelle_core", .{ .target = target, .optimize = optimize });
    const core_module = core_dep.module("labelle-core");

    const spatial_grid_dep = b.dependency("spatial_grid", .{ .target = target, .optimize = optimize });
    const spatial_grid_module = spatial_grid_dep.module("spatial_grid");

    const tilemap_dep = b.dependency("tilemap", .{ .target = target, .optimize = optimize });
    const tilemap_module = tilemap_dep.module("tilemap");

    const camera_dep = b.dependency("camera", .{ .target = target, .optimize = optimize });
    const camera_module = camera_dep.module("camera");

    // Unify `labelle-core` across gfx and its `camera` sub-package. The camera
    // sub-package pins its OWN `labelle-core` tarball (camera/build.zig.zon).
    // gfx#276 threads the project `y_axis` (a `core.YAxis`) from gfx's renderer
    // into `camera.CameraWith(..., y_axis)`, so the camera module's core MUST
    // be the SAME module instance as gfx's `core_module` — otherwise two
    // distinct `core.YAxis` enums fail to unify ("expected 'YAxis', found
    // 'YAxis'") in any consumer's composed build graph (e.g. the assembler's
    // generated example build). Override camera's `labelle-core` onto gfx's.
    // (Idempotent: `addImport` replaces the existing entry by name.)
    camera_module.addImport("labelle-core", core_module);

    const gfx_module = b.addModule("labelle-gfx", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    gfx_module.addImport("labelle-core", core_module);
    gfx_module.addImport("spatial_grid", spatial_grid_module);
    gfx_module.addImport("tilemap", tilemap_module);
    gfx_module.addImport("camera", camera_module);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "labelle-core", .module = core_module },
                .{ .name = "spatial_grid", .module = spatial_grid_module },
                .{ .name = "tilemap", .module = tilemap_module },
                .{ .name = "camera", .module = camera_module },
            },
        }),
    });

    const root_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/root_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "labelle-core", .module = core_module },
                .{ .name = "labelle-gfx", .module = gfx_module },
            },
        }),
    });

    // The tilemap sub-package's own spec suite (parser hardening, culling
    // math, draw pass). Compiled from the in-repo path so the root
    // `zig build test` — the only step CI runs — exercises it too.
    const zspec_dep = b.dependency("zspec", .{ .target = target, .optimize = optimize });
    const tilemap_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tilemap/test/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "tilemap", .module = tilemap_module },
                .{ .name = "zspec", .module = zspec_dep.module("zspec") },
            },
        }),
        .test_runner = .{ .path = zspec_dep.path("src/runner.zig"), .mode = .simple },
    });

    // The camera sub-package's own BDD spec suite (viewport math, split-screen,
    // design-canvas centering, and the midgame-resolution reaction in
    // labelle-gfx#249). Compiled from the in-repo path so the root
    // `zig build test` — the only step CI runs — exercises it too, mirroring
    // how the tilemap sub-package suite is folded in above.
    const camera_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("camera/test/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "camera", .module = camera_module },
                .{ .name = "zspec", .module = zspec_dep.module("zspec") },
            },
        }),
        .test_runner = .{ .path = zspec_dep.path("src/runner.zig"), .mode = .simple },
    });

    // wasm32-emscripten analysis probe for the tilemap module (labelle-gfx#355).
    // Compiles tilemap/wasm_check.zig as an object for emscripten — no emsdk
    // and no link step needed, semantic analysis is the whole check. Catches
    // any std symbol reachable from the loader that fails to analyse only on
    // that target (Zig 0.16.0's `std.Io.Threaded`), which the host test
    // suite cannot see.
    const wasm_check_obj = b.addObject(.{
        .name = "tilemap-wasm-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tilemap/wasm_check.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .emscripten }),
            .optimize = .debug,
            // The real web build links libc (emcc); without it std fails
            // earlier on unrelated missing posix symbols and masks #355.
            .link_libc = true,
        }),
    });
    const wasm_check_step = b.step(
        "wasm-check",
        "Analyse the tilemap loader (labelle-gfx#355) and Screenshot.writeBmp (labelle-gfx#372) for wasm32-emscripten",
    );
    wasm_check_step.dependOn(&wasm_check_obj.step);

    // Same analysis probe for `Screenshot.writeBmp` (labelle-gfx#372): web
    // builds now write the capture into MEMFS instead of refusing, so the
    // write path has to analyse for wasm32-emscripten too.
    const screenshot_wasm_check_obj = b.addObject(.{
        .name = "screenshot-wasm-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/screenshot_wasm_check.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .emscripten }),
            .optimize = .debug,
            .link_libc = true,
        }),
    });
    wasm_check_step.dependOn(&screenshot_wasm_check_obj.step);

    // wasm32-emscripten MEMFS runtime probe for the tilemap loader
    // (labelle-gfx#357). `wasm-check` above only proves the loader analyses;
    // this links tilemap/memfs_check.zig with emcc, bundles the fixtures in
    // tilemap/test/memfs/ into MEMFS with `--preload-file` (as a web build
    // ships its assets), runs it under node and expects the sentinel line —
    // i.e. a path-based `TileMap.load` of a `.tmx` + external `.tsx` really
    // reads MEMFS. Needs `emcc` and `node` on PATH, so it is NOT part of
    // `test`; CI's `memfs-check` job runs it. Artifacts are installed to
    // zig-out/memfs-check/ for a manual `node memfs_check.js` re-run.
    const memfs_lib = b.addLibrary(.{
        .name = "tilemap-memfs-check",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("tilemap/memfs_check.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .emscripten }),
            .optimize = .ReleaseSafe,
            .link_libc = true,
        }),
    });
    const memfs_emcc = b.addSystemCommand(&.{ "emcc", "-O1" });
    memfs_emcc.addArgs(&.{
        "-sENVIRONMENT=node",
        // Propagate main's return code to node's exit status.
        "-sEXIT_RUNTIME=1",
        "-sALLOW_MEMORY_GROWTH=1",
        "-sSTACK_SIZE=524288",
        "-sASSERTIONS=1",
        "--preload-file",
    });
    memfs_emcc.addDirectoryArg2(b.path("tilemap/test/memfs"), .{ .suffix = "@/fixtures" });
    // A directory arg is cached by its path only, not its contents: list
    // every fixture so editing one re-runs emcc instead of reusing a stale
    // .data package. A new fixture must be added to this list too.
    for ([_][]const u8{ "map.tmx", "tilesets/shared.tsx" }) |fixture| {
        memfs_emcc.addFileInput(b.path(b.fmt("tilemap/test/memfs/{s}", .{fixture})));
    }
    memfs_emcc.addArtifactArg(memfs_lib);
    memfs_emcc.addArg("-o");
    // emcc writes memfs_check.{js,wasm,data} next to the .js.
    const memfs_js = memfs_emcc.addOutputFileArg("memfs_check.js");
    const memfs_install = b.addInstallDirectory(.{
        .source_dir = memfs_js.dirname(),
        .install_dir = .prefix,
        .install_subdir = "memfs-check",
    });
    const memfs_run = b.addSystemCommand(&.{"node"});
    memfs_run.addFileArg(memfs_js);
    // Under node, emscripten's preload code reads `memfs_check.data` relative
    // to the process cwd (not the .js), so run from the directory holding it.
    memfs_run.setCwd(memfs_js.dirname());
    // Kept in sync with `sentinel` in tilemap/memfs_check.zig.
    memfs_run.expectStdOutEqual("MEMFS_CHECK_OK tmx+tsx loaded from MEMFS\n");
    memfs_run.step.dependOn(&memfs_install.step);
    const memfs_check_step = b.step(
        "memfs-check",
        "Link the tilemap loader and Screenshot.writeBmp with emcc and exercise MEMFS under node (labelle-gfx#357, #384; needs emcc + node)",
    );
    memfs_check_step.dependOn(&memfs_run.step);

    // The same runtime probe for `Screenshot.writeBmp` (labelle-gfx#384):
    // `wasm-check` only proves it analyses for emscripten; this writes a BMP
    // into MEMFS through the real `std.Io` path in an emcc-linked build,
    // reads it back and compares it with `encodeBmp`. Nothing to preload: the
    // probe creates its own file. Installed to zig-out/screenshot-memfs-check/.
    const shot_memfs_lib = b.addLibrary(.{
        .name = "screenshot-memfs-check",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/screenshot_memfs_check.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .emscripten }),
            .optimize = .ReleaseSafe,
            .link_libc = true,
        }),
    });
    const shot_memfs_emcc = b.addSystemCommand(&.{ "emcc", "-O1" });
    shot_memfs_emcc.addArgs(&.{
        "-sENVIRONMENT=node",
        // Propagate main's return code to node's exit status.
        "-sEXIT_RUNTIME=1",
        "-sALLOW_MEMORY_GROWTH=1",
        "-sSTACK_SIZE=524288",
        "-sASSERTIONS=1",
    });
    shot_memfs_emcc.addArtifactArg(shot_memfs_lib);
    shot_memfs_emcc.addArg("-o");
    const shot_memfs_js = shot_memfs_emcc.addOutputFileArg("screenshot_memfs_check.js");
    const shot_memfs_install = b.addInstallDirectory(.{
        .source_dir = shot_memfs_js.dirname(),
        .install_dir = .prefix,
        .install_subdir = "screenshot-memfs-check",
    });
    const shot_memfs_run = b.addSystemCommand(&.{"node"});
    shot_memfs_run.addFileArg(shot_memfs_js);
    shot_memfs_run.setCwd(shot_memfs_js.dirname());
    // Kept in sync with `sentinel` in src/screenshot_memfs_check.zig.
    shot_memfs_run.expectStdOutEqual("MEMFS_CHECK_OK screenshot BMP written to and read back from MEMFS\n");
    shot_memfs_run.step.dependOn(&shot_memfs_install.step);
    memfs_check_step.dependOn(&shot_memfs_run.step);

    const run_tests = b.addRunArtifact(tests);
    const run_root_tests = b.addRunArtifact(root_tests);
    const run_tilemap_tests = b.addRunArtifact(tilemap_tests);
    const run_camera_tests = b.addRunArtifact(camera_tests);
    const test_step = b.step("test", "Run labelle-gfx tests");
    const shader_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("test/shader_material_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "labelle-core", .module = core_module }, .{ .name = "labelle-gfx", .module = gfx_module } },
    }) });
    const run_shader_tests = b.addRunArtifact(shader_tests);
    test_step.dependOn(&run_shader_tests.step);
    b.step("test-shader-material", "Execute generic shader facade tests").dependOn(&run_shader_tests.step);

    test_step.dependOn(&run_tests.step);
    test_step.dependOn(&run_root_tests.step);
    test_step.dependOn(&run_tilemap_tests.step);
    test_step.dependOn(&run_camera_tests.step);
}
