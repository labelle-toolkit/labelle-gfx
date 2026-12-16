//! Camera Module Tests
//!
//! BDD-style tests using zspec for camera types and behaviour.

const std = @import("std");
const zspec = @import("zspec");
const expect = zspec.expect;
const camera = @import("camera");

test {
    zspec.runAll(@This());
}

pub const ViewportRectTests = struct {
    test "containsPoint returns true for point inside" {
        const vp = camera.ViewportRect{ .x = 100, .y = 100, .width = 200, .height = 200 };
        try expect.toBeTrue(vp.containsPoint(200, 200));
    }

    test "containsPoint returns false for point outside" {
        const vp = camera.ViewportRect{ .x = 100, .y = 100, .width = 200, .height = 200 };
        try expect.toBeFalse(vp.containsPoint(50, 50));
    }

    test "containsPoint returns true for point at top-left edge" {
        const vp = camera.ViewportRect{ .x = 100, .y = 100, .width = 200, .height = 200 };
        try expect.toBeTrue(vp.containsPoint(100, 100));
    }

    test "containsPoint returns false for point at bottom-right edge" {
        const vp = camera.ViewportRect{ .x = 100, .y = 100, .width = 200, .height = 200 };
        try expect.toBeFalse(vp.containsPoint(300, 300));
    }

    test "overlapsRect returns true for overlapping rectangle" {
        const vp = camera.ViewportRect{ .x = 100, .y = 100, .width = 200, .height = 200 };
        try expect.toBeTrue(vp.overlapsRect(150, 150, 50, 50));
    }

    test "overlapsRect returns false for non-overlapping rectangle" {
        const vp = camera.ViewportRect{ .x = 100, .y = 100, .width = 200, .height = 200 };
        try expect.toBeFalse(vp.overlapsRect(400, 400, 50, 50));
    }

    test "overlapsRect returns false for edge-touching rectangle" {
        const vp = camera.ViewportRect{ .x = 100, .y = 100, .width = 200, .height = 200 };
        try expect.toBeFalse(vp.overlapsRect(300, 300, 50, 50));
    }
};

pub const ScreenViewportTests = struct {
    test "leftHalf covers left half of screen" {
        const vp = camera.ScreenViewport.leftHalf(800, 600);
        try std.testing.expectEqual(@as(i32, 0), vp.x);
        try std.testing.expectEqual(@as(i32, 0), vp.y);
        try std.testing.expectEqual(@as(i32, 400), vp.width);
        try std.testing.expectEqual(@as(i32, 600), vp.height);
    }

    test "rightHalf covers right half of screen" {
        const vp = camera.ScreenViewport.rightHalf(800, 600);
        try std.testing.expectEqual(@as(i32, 400), vp.x);
        try std.testing.expectEqual(@as(i32, 0), vp.y);
        try std.testing.expectEqual(@as(i32, 400), vp.width);
        try std.testing.expectEqual(@as(i32, 600), vp.height);
    }

    test "topHalf covers top half of screen" {
        const vp = camera.ScreenViewport.topHalf(800, 600);
        try std.testing.expectEqual(@as(i32, 0), vp.x);
        try std.testing.expectEqual(@as(i32, 0), vp.y);
        try std.testing.expectEqual(@as(i32, 800), vp.width);
        try std.testing.expectEqual(@as(i32, 300), vp.height);
    }

    test "bottomHalf covers bottom half of screen" {
        const vp = camera.ScreenViewport.bottomHalf(800, 600);
        try std.testing.expectEqual(@as(i32, 0), vp.x);
        try std.testing.expectEqual(@as(i32, 300), vp.y);
        try std.testing.expectEqual(@as(i32, 800), vp.width);
        try std.testing.expectEqual(@as(i32, 300), vp.height);
    }

    test "quadrant returns correct quadrant viewports" {
        const q0 = camera.ScreenViewport.quadrant(800, 600, 0);
        try std.testing.expectEqual(@as(i32, 0), q0.x);
        try std.testing.expectEqual(@as(i32, 0), q0.y);
        try std.testing.expectEqual(@as(i32, 400), q0.width);
        try std.testing.expectEqual(@as(i32, 300), q0.height);

        const q3 = camera.ScreenViewport.quadrant(800, 600, 3);
        try std.testing.expectEqual(@as(i32, 400), q3.x);
        try std.testing.expectEqual(@as(i32, 300), q3.y);
    }
};

pub const BoundsTests = struct {
    test "default bounds are not enabled" {
        const bounds = camera.Bounds{};
        try expect.toBeFalse(bounds.isEnabled());
    }

    test "non-zero bounds are enabled" {
        const bounds = camera.Bounds{ .min_x = 0, .min_y = 0, .max_x = 800, .max_y = 600 };
        try expect.toBeTrue(bounds.isEnabled());
    }
};

pub const SplitScreenLayoutTests = struct {
    test "has all expected variants" {
        try std.testing.expectEqual(camera.SplitScreenLayout.single, camera.SplitScreenLayout.single);
        try std.testing.expectEqual(camera.SplitScreenLayout.vertical_split, camera.SplitScreenLayout.vertical_split);
        try std.testing.expectEqual(camera.SplitScreenLayout.horizontal_split, camera.SplitScreenLayout.horizontal_split);
        try std.testing.expectEqual(camera.SplitScreenLayout.quadrant, camera.SplitScreenLayout.quadrant);
    }
};

// Mock backend for Camera tests
const MockBackend = struct {
    pub const Camera2D = struct {
        offset: Vector2 = .{},
        target: Vector2 = .{},
        rotation: f32 = 0,
        zoom: f32 = 1,
    };
    pub const Vector2 = struct { x: f32 = 0, y: f32 = 0 };

    pub fn getScreenWidth() i32 {
        return 800;
    }
    pub fn getScreenHeight() i32 {
        return 600;
    }
    pub fn screenToWorld(pos: Vector2, _: Camera2D) Vector2 {
        return pos;
    }
    pub fn worldToScreen(pos: Vector2, _: Camera2D) Vector2 {
        return pos;
    }
    pub fn beginMode2D(_: Camera2D) void {}
    pub fn endMode2D() void {}
};

// Pillarboxing test backend — defines `screenToDesign` /
// `designToPhysical` so `framebufferToWorld` and `worldToFramebuffer`
// take their non-fallback paths. The transform mimics a letterboxing
// backend's fit: physical-px to design-px applies a 100-px horizontal bar
// offset on each side and a 50-px vertical bar, plus a 2× scale
// (i.e. design coords are (physical - bar) / 2). `designToPhysical`
// is the exact inverse. `screenToWorld`/`worldToScreen` stay identity
// so the camera→world step doesn't mask transform bugs.
const PillarboxBackend = struct {
    pub const Camera2D = struct {
        offset: Vector2 = .{},
        target: Vector2 = .{},
        rotation: f32 = 0,
        zoom: f32 = 1,
    };
    pub const Vector2 = struct { x: f32 = 0, y: f32 = 0 };

    pub fn getScreenWidth() i32 {
        return 800;
    }
    pub fn getScreenHeight() i32 {
        return 600;
    }
    pub fn screenToWorld(pos: Vector2, _: Camera2D) Vector2 {
        return pos;
    }
    pub fn worldToScreen(pos: Vector2, _: Camera2D) Vector2 {
        return pos;
    }
    pub fn screenToDesign(px: f32, py: f32) Vector2 {
        return .{ .x = (px - 100.0) / 2.0, .y = (py - 50.0) / 2.0 };
    }
    pub fn designToPhysical(pos: Vector2) Vector2 {
        return .{ .x = pos.x * 2.0 + 100.0, .y = pos.y * 2.0 + 50.0 };
    }
    pub fn beginMode2D(_: Camera2D) void {}
    pub fn endMode2D() void {}
};

// Resizable test backend for midgame resolution changes (labelle-gfx#249).
// Screen and design dimensions are mutable statics so a test can simulate an
// Android orientation flip / window resize between calls. Defines
// `getDesignWidth/Height` so `centerOnDesign` takes its non-fallback path and
// tracks the *current* design canvas.
const ResizableBackend = struct {
    pub const Camera2D = struct {
        offset: Vector2 = .{},
        target: Vector2 = .{},
        rotation: f32 = 0,
        zoom: f32 = 1,
    };
    pub const Vector2 = struct { x: f32 = 0, y: f32 = 0 };

    var screen_w: i32 = 800;
    var screen_h: i32 = 600;
    var design_w: i32 = 800;
    var design_h: i32 = 600;

    pub fn reset() void {
        screen_w = 800;
        screen_h = 600;
        design_w = 800;
        design_h = 600;
    }

    /// Simulate a framebuffer resolution change (orientation flip / resize).
    /// `design_follows_physical` mirrors the "design follows physical aspect"
    /// mode the engine handler would drive via `setDesignSize`.
    pub fn resize(w: i32, h: i32, design_follows_physical: bool) void {
        screen_w = w;
        screen_h = h;
        if (design_follows_physical) {
            design_w = w;
            design_h = h;
        }
    }

    /// Set the design canvas independently of the physical screen — lets a
    /// test grow the design past the camera's bounds while keeping the
    /// viewport (screen) small, so the bounds clamp genuinely constrains.
    pub fn setDesign(w: i32, h: i32) void {
        design_w = w;
        design_h = h;
    }

    pub fn getScreenWidth() i32 {
        return screen_w;
    }
    pub fn getScreenHeight() i32 {
        return screen_h;
    }
    pub fn getDesignWidth() i32 {
        return design_w;
    }
    pub fn getDesignHeight() i32 {
        return design_h;
    }
    pub fn screenToWorld(pos: Vector2, _: Camera2D) Vector2 {
        return pos;
    }
    pub fn worldToScreen(pos: Vector2, _: Camera2D) Vector2 {
        return pos;
    }
    pub fn beginMode2D(_: Camera2D) void {}
    pub fn endMode2D() void {}
};

pub const ResizeTests = struct {
    test "onFramebufferResize recomputes centerOnDesign for auto_recenter camera" {
        ResizableBackend.reset();
        const Cam = camera.Camera(ResizableBackend);
        var cam = Cam.init();
        cam.setAutoRecenter(true);
        cam.centerOnDesign();
        // 800x600 design → centered at (400, 300).
        try std.testing.expectEqual(@as(f32, 400), cam.x);
        try std.testing.expectEqual(@as(f32, 300), cam.y);

        // Orientation flip to portrait with design-follows-physical: the
        // design canvas becomes 600x800.
        ResizableBackend.resize(600, 800, true);
        cam.onFramebufferResize();
        // Recomputed center = (300, 400): the transform actually changed.
        try std.testing.expectEqual(@as(f32, 300), cam.x);
        try std.testing.expectEqual(@as(f32, 400), cam.y);
    }

    test "onFramebufferResize leaves a manually positioned camera untouched" {
        ResizableBackend.reset();
        const Cam = camera.Camera(ResizableBackend);
        var cam = Cam.init();
        // auto_recenter defaults off; the game placed this camera by hand.
        cam.setPosition(123, 456);
        ResizableBackend.resize(600, 800, true);
        cam.onFramebufferResize();
        try std.testing.expectEqual(@as(f32, 123), cam.x);
        try std.testing.expectEqual(@as(f32, 456), cam.y);
    }

    test "onFramebufferResize keeps an auto_recenter camera inside its bounds" {
        ResizableBackend.reset();
        // Small physical viewport (400x300 → half-extents 200x150) so a bounds
        // clamp with room to spare actually constrains the recenter.
        ResizableBackend.resize(400, 300, false);
        const Cam = camera.Camera(ResizableBackend);
        var cam = Cam.init();
        cam.setAutoRecenter(true);
        // Bounds (0,0 .. 800,600): valid center range is x∈[200,600], y∈[150,450].
        cam.setBounds(0, 0, 800, 600);
        cam.centerOnDesign(); // design still 800x600 → (400,300), inside bounds
        try std.testing.expectEqual(@as(f32, 400), cam.x);
        try std.testing.expectEqual(@as(f32, 300), cam.y);

        // Grow the design canvas past the bounds (physical viewport unchanged).
        // Unclamped centerOnDesign would jump to (800, 600) — outside the
        // bounds' valid center range.
        ResizableBackend.setDesign(1600, 1200);
        cam.onFramebufferResize();

        // Re-applied clamp keeps the recentered camera at the bounds edge
        // (600, 450), not the drifted (800, 600).
        try std.testing.expectEqual(@as(f32, 600), cam.x);
        try std.testing.expectEqual(@as(f32, 450), cam.y);
    }

    test "manager onFramebufferResize recenters opted-in cameras and re-fits split viewports" {
        ResizableBackend.reset();
        const Mgr = camera.CameraManager(ResizableBackend);
        var mgr = Mgr.init();
        mgr.getCamera(0).setAutoRecenter(true);
        mgr.getCamera(0).centerOnDesign();
        try std.testing.expectEqual(@as(f32, 400), mgr.getCamera(0).x);

        // Landscape vertical split: slot 0 covers the left half (width 400).
        mgr.setupSplitScreen(.vertical_split);
        mgr.getCamera(1).setAutoRecenter(true);
        try std.testing.expectEqual(@as(i32, 400), mgr.getCamera(0).screen_viewport.?.width);

        // Flip to portrait 600x800 (design follows physical).
        ResizableBackend.resize(600, 800, true);
        mgr.onFramebufferResize();

        // Split viewports re-fit to the new width (left half is now 300).
        try std.testing.expectEqual(@as(i32, 300), mgr.getCamera(0).screen_viewport.?.width);
        // Both opted-in cameras recentered onto the re-fitted 600x800 design.
        try std.testing.expectEqual(@as(f32, 300), mgr.getCamera(0).x);
        try std.testing.expectEqual(@as(f32, 400), mgr.getCamera(0).y);
        try std.testing.expectEqual(@as(f32, 300), mgr.getCamera(1).x);
        try std.testing.expectEqual(@as(f32, 400), mgr.getCamera(1).y);
    }

    test "a resize in .single keeps engine-seeded secondary cameras active, with their viewports (gfx#387)" {
        ResizableBackend.reset();
        const Mgr = camera.CameraManager(ResizableBackend);
        var mgr = Mgr.init();
        // What the engine's camera seed does for a scene minimap Camera,
        // plus an authored main viewport.
        mgr.setActive(1, true);
        mgr.setTag(1, "minimap");
        mgr.getCamera(1).screen_viewport = .{ .x = 600, .y = 0, .width = 200, .height = 150 };
        mgr.getCamera(0).screen_viewport = .{ .x = 0, .y = 0, .width = 600, .height = 600 };

        ResizableBackend.resize(1024, 768, true);
        mgr.onFramebufferResize();

        try std.testing.expect(mgr.isActive(0));
        try std.testing.expect(mgr.isActive(1));
        try std.testing.expect(mgr.getCamera(1).hasTag("minimap"));
        try std.testing.expectEqual(@as(i32, 200), mgr.getCamera(1).screen_viewport.?.width);
        try std.testing.expectEqual(@as(i32, 600), mgr.getCamera(0).screen_viewport.?.width);
    }

    test "a resize in a split keeps a seeded camera outside the split's slots (gfx#387)" {
        ResizableBackend.reset();
        const Mgr = camera.CameraManager(ResizableBackend);
        var mgr = Mgr.init();
        mgr.setupSplitScreen(.vertical_split);
        mgr.setActive(2, true);
        mgr.setTag(2, "minimap");
        mgr.getCamera(2).screen_viewport = .{ .x = 10, .y = 10, .width = 100, .height = 100 };

        ResizableBackend.resize(600, 800, true);
        mgr.onFramebufferResize();

        // The split halves re-fit; slot 2 stays active with its viewport.
        try std.testing.expectEqual(@as(i32, 300), mgr.getCamera(0).screen_viewport.?.width);
        try std.testing.expectEqual(@as(i32, 300), mgr.getCamera(1).screen_viewport.?.width);
        try std.testing.expect(mgr.isActive(2));
        try std.testing.expectEqual(@as(i32, 100), mgr.getCamera(2).screen_viewport.?.width);
    }

    test "a split slot switched off during a resize comes back with the new size (gfx#387)" {
        ResizableBackend.reset();
        const Mgr = camera.CameraManager(ResizableBackend);
        var mgr = Mgr.init();
        mgr.setupSplitScreen(.vertical_split);
        mgr.setActive(1, false);

        ResizableBackend.resize(600, 800, true);
        mgr.onFramebufferResize();
        try std.testing.expect(!mgr.isActive(1)); // the resize doesn't turn it on

        mgr.setActive(1, true);
        const vp = mgr.getCamera(1).screen_viewport.?;
        try std.testing.expectEqual(@as(i32, 300), vp.x);
        try std.testing.expectEqual(@as(i32, 300), vp.width);
        try std.testing.expectEqual(@as(i32, 800), vp.height);
    }
};

pub const CameraTests = struct {
    test "init creates camera at origin" {
        const Cam = camera.Camera(MockBackend);
        const cam = Cam.init();
        try std.testing.expectEqual(@as(f32, 0), cam.x);
        try std.testing.expectEqual(@as(f32, 0), cam.y);
        try std.testing.expectEqual(@as(f32, 1.0), cam.zoom);
    }

    test "initCentered creates camera at screen center" {
        const Cam = camera.Camera(MockBackend);
        const cam = Cam.initCentered();
        try std.testing.expectEqual(@as(f32, 400), cam.x);
        try std.testing.expectEqual(@as(f32, 300), cam.y);
    }

    test "setPosition updates coordinates" {
        const Cam = camera.Camera(MockBackend);
        var cam = Cam.init();
        cam.setPosition(100, 200);
        try std.testing.expectEqual(@as(f32, 100), cam.x);
        try std.testing.expectEqual(@as(f32, 200), cam.y);
    }

    test "pan adjusts position by delta scaled by zoom" {
        const Cam = camera.Camera(MockBackend);
        var cam = Cam.init();
        cam.zoom = 2.0;
        cam.pan(100, 200);
        try std.testing.expectEqual(@as(f32, 50), cam.x);
        try std.testing.expectEqual(@as(f32, 100), cam.y);
    }

    test "setZoom clamps to min and max" {
        const Cam = camera.Camera(MockBackend);
        var cam = Cam.init();
        cam.setZoom(0.01);
        try std.testing.expectEqual(@as(f32, 0.1), cam.zoom);
        cam.setZoom(10.0);
        try std.testing.expectEqual(@as(f32, 3.0), cam.zoom);
    }

    test "getViewport calculates correct world rect" {
        const Cam = camera.Camera(MockBackend);
        var cam = Cam.init();
        cam.x = 400;
        cam.y = 300;
        const vp = cam.getViewport();
        try std.testing.expectEqual(@as(f32, 0), vp.x);
        try std.testing.expectEqual(@as(f32, 0), vp.y);
        try std.testing.expectEqual(@as(f32, 800), vp.width);
        try std.testing.expectEqual(@as(f32, 600), vp.height);
    }

    test "zoom affects viewport size" {
        const Cam = camera.Camera(MockBackend);
        var cam = Cam.init();
        cam.x = 400;
        cam.y = 300;
        cam.setZoom(2.0);
        const vp = cam.getViewport();
        try std.testing.expect(std.math.approxEqAbs(f32, 400.0, vp.width, 0.1));
        try std.testing.expect(std.math.approxEqAbs(f32, 300.0, vp.height, 0.1));
    }

    test "worldToFramebuffer falls back to worldToScreen when backend has no designToPhysical" {
        const Cam = camera.Camera(MockBackend);
        const cam = Cam.init();
        const sc = cam.worldToScreen(123.0, 45.0);
        const fb = cam.worldToFramebuffer(123.0, 45.0);
        // MockBackend doesn't define `designToPhysical`, so the
        // backend wrapper's `@hasDecl` fallback returns the
        // identity transform — `worldToFramebuffer` collapses to
        // `worldToScreen`. Backend-side transform coverage lives in
        // `labelle-cli/test/imgui-anchor-test` (visual repro) since
        // backend internals (`fit_scale_*`, `bar_*`) aren't reachable
        // from this test harness.
        try std.testing.expectEqual(sc.x, fb.x);
        try std.testing.expectEqual(sc.y, fb.y);
    }

    test "framebufferToWorld falls back to screenToWorld when backend has no screenToDesign" {
        const Cam = camera.Camera(MockBackend);
        const cam = Cam.init();
        // Mirror of the `worldToFramebuffer` fallback test: MockBackend
        // doesn't define `screenToDesign`, so the camera's `@hasDecl`
        // guard skips the physical→design pre-step and the function
        // collapses to `screenToWorld`. Pillarboxed-backend coverage
        // lives in `labelle-cli/test/imgui-anchor-test`.
        const sw = cam.screenToWorld(50.0, 60.0);
        const w = cam.framebufferToWorld(50.0, 60.0);
        try std.testing.expectEqual(sw.x, w.x);
        try std.testing.expectEqual(sw.y, w.y);
    }

    test "framebufferToWorld is the inverse of worldToFramebuffer (identity backend)" {
        const Cam = camera.Camera(MockBackend);
        const cam = Cam.init();
        // On MockBackend (no pillarbox), the round-trip is exact.
        // The pillarboxed-backend round-trip is exercised in the next
        // test; this one guards the identity fallback path.
        const fb = cam.worldToFramebuffer(123.0, 45.0);
        const w = cam.framebufferToWorld(fb.x, fb.y);
        try std.testing.expectApproxEqAbs(@as(f32, 123.0), w.x, 1e-3);
        try std.testing.expectApproxEqAbs(@as(f32, 45.0), w.y, 1e-3);
    }

    test "framebufferToWorld applies backend screenToDesign before screenToWorld" {
        // PillarboxBackend's `screenToDesign` undoes a 100-px horizontal
        // bar (each side), 50-px vertical bar, and a 2× scale — the
        // shape a letterboxing backend uses on Android. Physical (110, 70) maps to
        // design (5, 10); the camera's `screenToWorld` then Y-flips
        // (Y-up world over a 600-px backend height) to produce world
        // (5, 590). Without the `screenToDesign` pre-step the result
        // would collapse to world (110, 530) — the regression this
        // guards.
        const Cam = camera.Camera(PillarboxBackend);
        const cam = Cam.init();
        const w = cam.framebufferToWorld(110.0, 70.0);
        try std.testing.expectApproxEqAbs(@as(f32, 5.0), w.x, 1e-3);
        try std.testing.expectApproxEqAbs(@as(f32, 590.0), w.y, 1e-3);
    }

    test "framebufferToWorld is the inverse of worldToFramebuffer (pillarboxed backend)" {
        // End-to-end round-trip with both transform hooks active.
        // World (123, 45) → screen (123, 555) via Y-flip → physical
        // (346, 1160) via `designToPhysical` → back to world
        // (123, 45) via `framebufferToWorld`. The intermediate
        // physical point is non-trivially different from the world
        // point (different by the 200/100 bar offsets, 2× scale,
        // and Y-flip), so this catches direction mismatches that the
        // identity-backend test cannot.
        const Cam = camera.Camera(PillarboxBackend);
        const cam = Cam.init();
        const fb = cam.worldToFramebuffer(123.0, 45.0);
        try std.testing.expectApproxEqAbs(@as(f32, 346.0), fb.x, 1e-3);
        try std.testing.expectApproxEqAbs(@as(f32, 1160.0), fb.y, 1e-3);
        const w = cam.framebufferToWorld(fb.x, fb.y);
        try std.testing.expectApproxEqAbs(@as(f32, 123.0), w.x, 1e-3);
        try std.testing.expectApproxEqAbs(@as(f32, 45.0), w.y, 1e-3);
    }

    test "bounds clamping prevents moving outside bounds" {
        const Cam = camera.Camera(MockBackend);
        var cam = Cam.init();
        cam.setBounds(0, 0, 800, 600);
        cam.setPosition(-100, -100);
        try std.testing.expect(cam.x >= 0);
        try std.testing.expect(cam.y >= 0);
    }

    test "clearBounds disables clamping" {
        const Cam = camera.Camera(MockBackend);
        var cam = Cam.init();
        cam.setBounds(0, 0, 800, 600);
        cam.clearBounds();
        try expect.toBeFalse(cam.bounds.isEnabled());
    }

    test "screen viewport overrides backend dimensions" {
        const Cam = camera.Camera(MockBackend);
        var cam = Cam.init();
        cam.screen_viewport = .{ .x = 0, .y = 0, .width = 400, .height = 300 };
        const dims = cam.getViewportDimensions();
        try std.testing.expectEqual(@as(f32, 400), dims.width);
        try std.testing.expectEqual(@as(f32, 300), dims.height);
    }
};

pub const CameraManagerTests = struct {
    test "init creates single active camera" {
        const Mgr = camera.CameraManager(MockBackend);
        const mgr = Mgr.init();
        try std.testing.expectEqual(@as(u3, 1), mgr.activeCount());
        try expect.toBeTrue(mgr.isActive(0));
        try expect.toBeFalse(mgr.isActive(1));
    }

    test "setupSplitScreen vertical activates two cameras" {
        const Mgr = camera.CameraManager(MockBackend);
        var mgr = Mgr.init();
        mgr.setupSplitScreen(.vertical_split);
        try std.testing.expectEqual(@as(u3, 2), mgr.activeCount());
        try expect.toBeTrue(mgr.isActive(0));
        try expect.toBeTrue(mgr.isActive(1));
        try expect.toBeFalse(mgr.isActive(2));
    }

    test "setupSplitScreen quadrant activates four cameras" {
        const Mgr = camera.CameraManager(MockBackend);
        var mgr = Mgr.init();
        mgr.setupSplitScreen(.quadrant);
        try std.testing.expectEqual(@as(u3, 4), mgr.activeCount());
    }

    test "activeIterator iterates only active cameras" {
        const Mgr = camera.CameraManager(MockBackend);
        var mgr = Mgr.init();
        mgr.setupSplitScreen(.vertical_split);
        var it = mgr.activeIterator();
        var count: u32 = 0;
        while (it.next()) |_| count += 1;
        try std.testing.expectEqual(@as(u32, 2), count);
    }

    test "setActive toggles camera activation" {
        const Mgr = camera.CameraManager(MockBackend);
        var mgr = Mgr.init();
        mgr.setActive(2, true);
        try expect.toBeTrue(mgr.isActive(2));
        mgr.setActive(2, false);
        try expect.toBeFalse(mgr.isActive(2));
    }

    test "setPrimaryCamera changes primary index" {
        const Mgr = camera.CameraManager(MockBackend);
        var mgr = Mgr.init();
        mgr.setPrimaryCamera(2);
        try std.testing.expectEqual(@as(u2, 2), mgr.primary_index);
    }

    // ── Regression: labelle-gfx#226 ─────────────────────────────
    // High-level setters / follow / pan / bounds must target the
    // *selected* camera, not always the primary one.

    test "selected camera defaults to camera 0" {
        const Mgr = camera.CameraManager(MockBackend);
        var mgr = Mgr.init();
        try std.testing.expectEqual(@as(u2, 0), mgr.selectedCamera());
        try std.testing.expectEqual(&mgr.cameras[0], mgr.getSelectedCamera());
    }

    test "selectCamera routes getSelectedCamera to a non-primary camera" {
        const Mgr = camera.CameraManager(MockBackend);
        var mgr = Mgr.init();
        mgr.setupSplitScreen(.vertical_split);
        mgr.selectCamera(1);
        // The selected camera is camera 1, distinct from the primary.
        try std.testing.expectEqual(&mgr.cameras[1], mgr.getSelectedCamera());
        try std.testing.expectEqual(&mgr.cameras[0], mgr.getPrimaryCamera());
    }

    test "setters applied to the selected camera do not leak to others" {
        const Mgr = camera.CameraManager(MockBackend);
        var mgr = Mgr.init();
        mgr.setupSplitScreen(.vertical_split);

        mgr.selectCamera(1);
        mgr.getSelectedCamera().setPosition(500, 250);
        mgr.getSelectedCamera().setZoom(2.0);

        // Camera 1 moved...
        try std.testing.expectEqual(@as(f32, 500), mgr.cameras[1].x);
        try std.testing.expectEqual(@as(f32, 250), mgr.cameras[1].y);
        try std.testing.expectEqual(@as(f32, 2.0), mgr.cameras[1].zoom);
        // ...camera 0 (the primary) is untouched.
        try std.testing.expectEqual(@as(f32, 0), mgr.cameras[0].x);
        try std.testing.expectEqual(@as(f32, 0), mgr.cameras[0].y);
        try std.testing.expectEqual(@as(f32, 1.0), mgr.cameras[0].zoom);
    }

    test "selection survives independently of the primary index" {
        const Mgr = camera.CameraManager(MockBackend);
        var mgr = Mgr.init();
        mgr.setupSplitScreen(.quadrant);
        mgr.setPrimaryCamera(0);
        mgr.selectCamera(3);
        try std.testing.expectEqual(@as(u2, 0), mgr.primary_index);
        try std.testing.expectEqual(@as(u2, 3), mgr.selectedCamera());
    }
};
