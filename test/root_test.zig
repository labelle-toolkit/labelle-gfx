//! Tests extracted from src/root.zig
//!
//! Covers Backend validation, MockBackend behaviour, RetainedEngine CRUD,
//! EntityId, Pivot, DefaultLayers, VisualTypes, GfxRenderer, and SpriteComponent.

const std = @import("std");
const testing = std.testing;

const gfx = @import("labelle-gfx");
const core = @import("labelle-core");

const Backend = gfx.Backend;
const MockBackend = gfx.MockBackend;
const RetainedEngineWith = gfx.RetainedEngineWith;
const GfxRenderer = gfx.GfxRenderer;
const GfxRendererWith = gfx.GfxRendererWith;
const EntityId = gfx.EntityId;
const Pivot = gfx.Pivot;
const DefaultLayers = gfx.DefaultLayers;
const LayerConfig = gfx.LayerConfig;
const LayerSpace = gfx.LayerSpace;
const VisualTypes = gfx.VisualTypes;
const SpriteComponent = gfx.SpriteComponent;
const getSortedLayers = gfx.getSortedLayers;

test "retained layer interleaves fridge glass and citizens by depth with and without culling" {
    const Layers = enum {
        world,
        pub fn config(_: @This()) LayerConfig {
            return .{ .order = 0, .space = .world };
        }
    };
    const Engine = RetainedEngineWith(MockBackend, Layers);
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();
    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();
    const rgba: [4]u8 = @splat(255);
    const texture = try engine.createTextureFromPixels(1, 1, &rgba);
    // IDs deliberately conflict with depth; include a sprite and shape on
    // the same entity to check the deterministic kind tie-break as well.
    engine.createSprite(EntityId.from(30), .{ .texture = texture, .z_index = 5 }, .{ .x = 10, .y = 10 });
    engine.createShape(EntityId.from(20), .{ .shape = .{ .rectangle = .{ .width = 10, .height = 10 } }, .z_index = 4 }, .{ .x = 10, .y = 10 });
    engine.createSprite(EntityId.from(40), .{ .texture = texture, .z_index = 3 }, .{ .x = 10, .y = 10 });
    engine.createShape(EntityId.from(30), .{ .shape = .{ .rectangle = .{ .width = 10, .height = 10 } }, .z_index = 5 }, .{ .x = 10, .y = 10 });
    for ([_]bool{ false, true }) |culled| {
        if (culled) engine.setCullViewport(.{ .x = 0, .y = 0, .w = 100, .h = 100 });
        engine.renderLayer(.world);
        // This is the draw stream consumed by the retained renderer, not
        // separate per-kind lists: food, glass, citizen, same-depth shape.
        try testing.expectEqual(@as(usize, 4), engine.sort_scratch.items.len);
        for ([_]u32{ 40, 20, 30, 30 }, engine.sort_scratch.items) |key, entry|
            try testing.expectEqual(key, entry.key);
        try testing.expectEqual(.sprite, engine.sort_scratch.items[2].kind);
        try testing.expectEqual(.shape, engine.sort_scratch.items[3].kind);
    }
    try testing.expectEqual(@as(usize, 4), MockBackend.getDrawCallCount());
    try testing.expectEqual(@as(usize, 4), MockBackend.getShapeCalls().len);
    // The full-frame entry point must use the same ordering, not an old
    // per-kind path. One layer leaves the submitted draw stream observable.
    engine.render();
    try testing.expectEqual(@as(usize, 4), engine.sort_scratch.items.len);
    for ([_]u32{ 40, 20, 30, 30 }, engine.sort_scratch.items) |key, entry|
        try testing.expectEqual(key, entry.key);
    try testing.expectEqual(@as(usize, 6), MockBackend.getDrawCallCount());
    try testing.expectEqual(@as(usize, 6), MockBackend.getShapeCalls().len);
}

// ── Backend / MockBackend ──────────────────────────────────

test "Backend(MockBackend) validates successfully" {
    const B = Backend(MockBackend);
    // Type checks
    try testing.expect(@sizeOf(B.Texture) > 0);
    try testing.expect(@sizeOf(B.Color) > 0);
    try testing.expect(@sizeOf(B.Rectangle) > 0);
    try testing.expect(@sizeOf(B.Vector2) > 0);
    try testing.expect(@sizeOf(B.Camera2D) > 0);
    // Color constants
    try testing.expect(B.white.r == 255);
    try testing.expect(B.black.r == 0);
}

test "MockBackend: records draw calls" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    try testing.expectEqual(0, MockBackend.getDrawCallCount());

    MockBackend.drawTexturePro(
        .{ .id = 1, .width = 64, .height = 64 },
        .{ .x = 0, .y = 0, .width = 64, .height = 64 },
        .{ .x = 100, .y = 200, .width = 64, .height = 64 },
        .{ .x = 0, .y = 0 },
        0,
        MockBackend.white,
    );

    try testing.expectEqual(1, MockBackend.getDrawCallCount());
    const calls = MockBackend.getDrawCalls();
    try testing.expectEqual(1, calls[0].texture_id);
    try testing.expectEqual(100.0, calls[0].dest.x);
}

test "MockBackend: camera mode tracking" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    try testing.expect(!MockBackend.isInCameraMode());
    MockBackend.beginMode2D(.{});
    try testing.expect(MockBackend.isInCameraMode());
    MockBackend.endMode2D();
    try testing.expect(!MockBackend.isInCameraMode());
}

// ── decodeImage / uploadTexture (Asset Streaming Phase 1) ─────────────────

test "Backend: decode then upload round trip frees decoded pixels" {
    const B = Backend(MockBackend);
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    // Worker-thread step: decode into an allocator-owned buffer.
    const decoded = try B.decodeImage("png", &[_]u8{}, testing.allocator);
    // Stub mock backend always returns 1x1 RGBA8.
    try testing.expectEqual(@as(u32, 1), decoded.width);
    try testing.expectEqual(@as(u32, 1), decoded.height);
    try testing.expectEqual(@as(usize, 4), decoded.pixels.len);

    // Main/GL-thread step: upload. Must NOT free decoded.pixels.
    const tex = try B.uploadTexture(decoded);
    try testing.expect(tex.id != 0);
    try testing.expectEqual(@as(i32, 1), tex.width);
    try testing.expectEqual(@as(i32, 1), tex.height);

    // Caller frees the pixel buffer on the success path.
    testing.allocator.free(decoded.pixels);
}

test "Backend: discard path frees decoded pixels without uploadTexture" {
    const B = Backend(MockBackend);
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    // Simulate the asset catalog: decode runs on a worker, then the refcount
    // hits zero before uploadTexture is called. The catalog must be able to
    // free the buffer via the same allocator with no GPU-side state to undo.
    const decoded = try B.decodeImage("png", &[_]u8{}, testing.allocator);

    // Discard without uploading. testing.allocator (a GPA) will assert on any
    // leak or double-free — proves uploadTexture does not own decoded.pixels.
    testing.allocator.free(decoded.pixels);
}

test "Backend: loadTextureFromMemory wrapper still works (no caller break)" {
    const B = Backend(MockBackend);
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    // The convenience wrapper preserves the pre-RFC contract: same signature,
    // same error set. Existing renderer / retained-engine callers stay green.
    const tex = try B.loadTextureFromMemory("png", &[_]u8{});
    try testing.expect(tex.id != 0);
}

// ── decodeFont / uploadFontAtlas / unloadFontAtlas (Phase 4, #448) ────────

// ── Shape draw: triangle fill (labelle-toolkit/labelle-gfx#272) ──────────

test "RetainedEngine: filled triangle takes drawTriangle, outline takes drawLine" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    const Position = gfx.Position;

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    // Filled triangle (the default fill) → one drawTriangle, no lines.
    engine.createShape(
        EntityId.from(1),
        .{ .shape = .{ .triangle = .{
            .p2 = .{ .x = 10, .y = 0 },
            .p3 = .{ .x = 0, .y = 10 },
            .fill = .filled,
        } } },
        Position{ .x = 100, .y = 100 },
    );
    engine.render();

    try testing.expectEqual(@as(usize, 1), MockBackend.getTriangleCallCount());
    try testing.expectEqual(@as(usize, 0), MockBackend.getLineCallCount());

    // Outline triangle → three drawLine segments, no drawTriangle.
    MockBackend.resetMock();
    engine.removeShape(EntityId.from(1));
    engine.createShape(
        EntityId.from(2),
        .{ .shape = .{ .triangle = .{
            .p2 = .{ .x = 10, .y = 0 },
            .p3 = .{ .x = 0, .y = 10 },
            .fill = .outline,
        } } },
        Position{ .x = 100, .y = 100 },
    );
    engine.render();

    try testing.expectEqual(@as(usize, 0), MockBackend.getTriangleCallCount());
    try testing.expectEqual(@as(usize, 3), MockBackend.getLineCallCount());
}

// ── Surface-loss lifecycle for minted keys (labelle-engine#820) ──────────
//
// A direct upload (`loadTextureFromMemory`) mints a key the caller keeps
// for the life of the game. Across an Android surface loss the engine
// needs to (1) declare the backend handle dead WITHOUT freeing it and
// (2) re-upload under the SAME key, so the game's `u32` stays valid.

test "RetainedEngine: invalidateTexture keeps the key but resolves it to nothing (#820)" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    const id = try engine.loadTextureFromMemory("png", &[_]u8{});
    try testing.expect(engine.getTextureInfo(id) != null);
    try testing.expect(engine.nativeTextureId(id) != null);

    engine.invalidateTexture(id);

    // Registered, but every GPU-facing lookup treats it as absent.
    try testing.expect(engine.textures.contains(id));
    try testing.expect(engine.getTextureInfo(id) == null);
    try testing.expect(engine.nativeTextureId(id) == null);

    // Draw paths no-op instead of sampling the dead handle.
    engine.drawScreenTexture(id, 0, 0, 1, 1, 0, 0, 1, 1, 255, 255, 255, 255);
    try testing.expectEqual(@as(usize, 0), MockBackend.getDrawCallCount());
    const positions = [_]f32{ 0, 0, 10, 0, 10, 10 };
    const uvs = [_]f32{ 0, 0, 1, 0, 1, 1 };
    const colors = [_]u32{ 0xffffffff, 0xffffffff, 0xffffffff };
    const indices = [_]u16{ 0, 1, 2 };
    engine.drawMesh(id, &positions, &uvs, &colors, &indices, .normal);
    try testing.expectEqual(@as(usize, 0), MockBackend.getMeshCallCount());

    // Idempotent, and an unknown id is a no-op too.
    engine.invalidateTexture(id);
    engine.invalidateTexture(@fromBackingInt(123_456));

    // A sprite bound to the invalidated key draws nothing (the minted-key
    // draw-nothing branch, gfx#324) rather than fabricating a texture.
    engine.createSprite(EntityId.from(1), .{ .texture = id, .pivot = .center }, gfx.Position{ .x = 10, .y = 10 });
    engine.render();
    try testing.expectEqual(@as(usize, 0), MockBackend.getDrawCallCount());

    // Releasing an invalidated key drops the entry (no backend free, which
    // the mock cannot observe — the point is that it doesn't trap/UB).
    engine.unloadTexture(id);
    try testing.expect(!engine.textures.contains(id));
}

test "RetainedEngine: reuploadTextureFromMemory re-arms the SAME key with a fresh backend texture (#820)" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    const id = try engine.loadTextureFromMemory("png", &[_]u8{});
    const before = engine.getTextureInfo(id).?.backend_texture.id;
    engine.invalidateTexture(id);
    try testing.expect(engine.getTextureInfo(id) == null);

    try engine.reuploadTextureFromMemory(id, "png", &[_]u8{});

    // Same public key, new backend handle (the mock mints monotonically),
    // resident again: draws reach the backend.
    const after = engine.getTextureInfo(id).?.backend_texture.id;
    try testing.expect(after != before);
    try testing.expect(engine.nativeTextureId(id) != null);
    engine.drawScreenTexture(id, 0, 0, 1, 1, 0, 0, 1, 1, 255, 255, 255, 255);
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());

    // No new key was minted — the registry has exactly the one entry.
    try testing.expectEqual(@as(u32, 1), engine.textures.count());

    // A content swap on a LIVE key works too (frees the old, keeps the key).
    try engine.reuploadTextureFromMemory(id, "png", &[_]u8{});
    try testing.expect(engine.getTextureInfo(id).?.backend_texture.id != after);
    try testing.expectEqual(@as(u32, 1), engine.textures.count());
}

test "RetainedEngine: replaceTexture / reupload on an unknown key fail without minting (#820)" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    const id = try engine.loadTextureFromMemory("png", &[_]u8{});
    engine.unloadTexture(id);

    // Released in the meantime → the caller's key means nothing; neither
    // path may resurrect it under a new backend texture.
    try testing.expectError(error.TextureNotRegistered, engine.reuploadTextureFromMemory(id, "png", &[_]u8{}));
    const stray = try Engine.BackendType.loadTextureFromMemory("png", &[_]u8{});
    try testing.expectError(error.TextureNotRegistered, engine.replaceTexture(id, stray));
    try testing.expectEqual(@as(u32, 0), engine.textures.count());
}

test "RetainedEngine: the lifecycle seams ignore catalog (sub-base) keys — they are the catalog's lifecycle (#820)" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    // A catalog slot handle, registered the way the assembler-emitted
    // ImageBackendAdapter does it. The adapter's slot table owns the upload.
    const slot: u32 = 7;
    const slot_id: gfx.TextureId = @fromBackingInt(slot);
    const slot_tex = try MockBackend.loadTexture("slot.png");
    engine.registerCatalogTexture(slot, slot_tex);

    // invalidateTexture must NOT mark it: a non-resident sub-base entry
    // would send the sprite draw into the pre-upload fallback, which
    // fabricates a backend texture from the handle.
    engine.invalidateTexture(slot_id);
    try testing.expectEqual(slot_tex.id, engine.getTextureInfo(slot_id).?.backend_texture.id);
    engine.createSprite(EntityId.from(1), .{ .texture = slot_id, .pivot = .center }, gfx.Position{ .x = 10, .y = 10 });
    engine.render();
    // The one draw call sampled the REGISTERED texture, not a fabricated one.
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());
    try testing.expectEqual(slot_tex.id, MockBackend.getDrawCalls()[0].texture_id);

    // replace / reupload refuse it too (and give the stray upload back).
    const stray = try MockBackend.loadTexture("stray.png");
    try testing.expectError(error.NotAMintedKey, engine.replaceTexture(slot_id, stray));
    try testing.expectError(error.NotAMintedKey, engine.reuploadTextureFromMemory(slot_id, "png", &[_]u8{}));
    try testing.expectEqual(slot_tex.id, engine.getTextureInfo(slot_id).?.backend_texture.id);
    try testing.expectEqual(@as(u32, 1), engine.textures.count());
}

// Same shape as the gfx#291 guard above: the engine holds `GfxRenderer`,
// not `RetainedEngine`, and gates on `@hasDecl(Renderer, ...)` — a seam
// missing from the wrapper is a silent no-op through the real stack.
test "GfxRenderer: invalidateTexture / reuploadTextureFromMemory / replaceTexture forward through the wrapper (#820)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const id = try renderer.loadTextureFromMemory("png", &[_]u8{});
    const before = renderer.getTextureInfo(id).?.backend_texture.id;

    renderer.invalidateTexture(id);
    try testing.expect(renderer.getTextureInfo(id) == null);

    try renderer.reuploadTextureFromMemory(id, "png", &[_]u8{});
    const after = renderer.getTextureInfo(id).?.backend_texture.id;
    try testing.expect(after != before);

    const fresh = try MockBackend.loadTexture("fresh.png");
    try renderer.replaceTexture(id, fresh);
    try testing.expectEqual(fresh.id, renderer.getTextureInfo(id).?.backend_texture.id);
}

// ── Screen-space UI primitives (labelle-engine#771) ──────────────────────

test "RetainedEngine: createTextureFromPixels registers a drawable screen texture" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    // Upload a 2x2 RGBA atlas and register it — the `try put` success path.
    const rgba: [2 * 2 * 4]u8 = @splat(0xFF);
    const id = try engine.createTextureFromPixels(2, 2, &rgba);

    // A screen texture draw resolves the handle and reaches drawTexturePro
    // (getDrawCallCount tracks drawTexturePro).
    try testing.expectEqual(@as(usize, 0), MockBackend.getDrawCallCount());
    engine.drawScreenTexture(id, 0, 0, 2, 2, 10, 20, 32, 32, 255, 255, 255, 255);
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());

    // A solid screen rect reaches drawRectangleRec (tracked as a shape call).
    try testing.expectEqual(@as(usize, 0), MockBackend.getShapeCallCount());
    engine.drawScreenRect(5, 5, 40, 12, 20, 30, 40, 255);
    try testing.expectEqual(@as(usize, 1), MockBackend.getShapeCallCount());

    // An unknown handle is a no-op (does NOT reach the backend), so a
    // mis-resolved UI quad silently skips rather than drawing garbage.
    engine.drawScreenTexture(@as(gfx.TextureId, @fromBackingInt(999_999)), 0, 0, 1, 1, 0, 0, 1, 1, 255, 255, 255, 255);
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());
}

test "RetainedEngine: drawMesh resolves TextureId and reaches the backend with the mesh data" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    // Load a texture so the TextureId resolves to a real backend texture.
    const tex_id = try engine.loadTexture("mesh.png");

    // A textured quad: 4 vertices (xy + uv + one packed RGBA8 each), two
    // triangles (6 indices).
    const positions = [_]f32{ 0, 0, 10, 0, 10, 10, 0, 10 };
    const uvs = [_]f32{ 0, 0, 1, 0, 1, 1, 0, 1 };
    const colors = [_]u32{ 0xffffffff, 0xffffffff, 0xffffffff, 0xffffffff };
    const indices = [_]u16{ 0, 1, 2, 0, 2, 3 };

    engine.drawMesh(tex_id, &positions, &uvs, &colors, &indices, .additive);

    const mesh_calls = MockBackend.getMeshCalls();
    try testing.expectEqual(@as(usize, 1), mesh_calls.len);
    // The backend is handed the resolved BACKEND texture, not the engine
    // key — two different numbers now that gfx mints its own keys
    // (engine#813). Asserting `tex_id.toInt()` here would only be
    // re-testing that the two happen to be equal, which is the very
    // conflation that caused the collision.
    try testing.expectEqual(engine.getTextureInfo(tex_id).?.backend_texture.id, mesh_calls[0].texture_id);
    try testing.expectEqual(@as(usize, 4), mesh_calls[0].vertex_count);
    try testing.expectEqual(@as(usize, 6), mesh_calls[0].index_count);
    try testing.expectEqual(MockBackend.BlendMode.additive, mesh_calls[0].blend);

    // An unknown TextureId is a no-op — no extra mesh submission.
    engine.drawMesh(@as(gfx.TextureId, @fromBackingInt(9999)), &positions, &uvs, &colors, &indices, .normal);
    try testing.expectEqual(@as(usize, 1), MockBackend.getMeshCallCount());
}

// Regression guard for gfx#291: `RetainedEngine.drawMesh` existed but
// `GfxRenderer` — the wrapper the engine actually holds — never forwarded it,
// so `game.drawMesh` was a silent no-op through the real gfx stack. The
// RetainedEngine test above passes even with that gap because it bypasses the
// wrapper. This test drives `drawMesh` THROUGH `GfxRenderer` and asserts the
// call reaches the backend, proving the forwarder is wired (not a no-op).
test "GfxRenderer: drawMesh forwards through the wrapper to the backend (gfx#291)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    // Load a texture through the wrapper; `game.drawMesh` passes the
    // `TextureId` it got back straight through (#328 phase 4).
    const tex_id = try renderer.loadTexture("mesh.png");

    const positions = [_]f32{ 0, 0, 10, 0, 10, 10, 0, 10 };
    const uvs = [_]f32{ 0, 0, 1, 0, 1, 1, 0, 1 };
    const colors = [_]u32{ 0xffffffff, 0xffffffff, 0xffffffff, 0xffffffff };
    const indices = [_]u16{ 0, 1, 2, 0, 2, 3 };

    try testing.expectEqual(@as(usize, 0), MockBackend.getMeshCallCount());
    renderer.drawMesh(tex_id, &positions, &uvs, &colors, &indices, .additive);

    // The forwarder must have reached the backend with the mesh data. If
    // `GfxRenderer.drawMesh` were missing/a no-op this stays 0 — the bug.
    const mesh_calls = MockBackend.getMeshCalls();
    try testing.expectEqual(@as(usize, 1), mesh_calls.len);
    // Same as above: the wrapper resolves the engine key to a backend
    // texture before submitting, so compare against the backend id.
    try testing.expectEqual(renderer.getTextureInfo(tex_id).?.backend_texture.id, mesh_calls[0].texture_id);
    try testing.expectEqual(@as(usize, 4), mesh_calls[0].vertex_count);
    try testing.expectEqual(@as(usize, 6), mesh_calls[0].index_count);
    try testing.expectEqual(MockBackend.BlendMode.additive, mesh_calls[0].blend);
}

// #328 phase 4: the engine-facing screen-UI seam takes and returns the
// typed `TextureId` end to end through `GfxRenderer` — the wrapper the engine
// holds — with no `u32` hop. Driving it here also makes Zig analyse the
// wrapper's bodies, which no other test instantiates.
test "GfxRenderer: createTextureFromPixels and drawScreenTexture take TextureId end to end (#328)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const rgba: [2 * 2 * 4]u8 = @splat(0xFF);
    const id: gfx.TextureId = try renderer.createTextureFromPixels(2, 2, &rgba);
    try testing.expect(renderer.getTextureInfo(id) != null);

    try testing.expectEqual(@as(usize, 0), MockBackend.getDrawCallCount());
    renderer.drawScreenTexture(id, 0, 0, 2, 2, 10, 20, 32, 32, 255, 255, 255, 255);
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());

    // An unregistered id is still a no-op.
    renderer.drawScreenTexture(@as(gfx.TextureId, @fromBackingInt(999_999)), 0, 0, 1, 1, 0, 0, 1, 1, 255, 255, 255, 255);
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());
}

test "RetainedEngine: filled polygon takes drawPolygon (not drawCircle), outline takes drawLine" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    const Position = gfx.Position;

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    // Filled hexagon (the default fill) → one drawPolygon with 6 rim
    // verts, and crucially NOT a drawCircle (the old fake behaviour).
    engine.createShape(
        EntityId.from(1),
        .{ .shape = .{ .polygon = .{
            .sides = 6,
            .radius = 20,
            .fill = .filled,
        } } },
        Position{ .x = 100, .y = 100 },
    );
    engine.render();

    try testing.expectEqual(@as(usize, 1), MockBackend.getPolygonCallCount());
    try testing.expectEqual(@as(usize, 0), MockBackend.getCircleCallCount());
    try testing.expectEqual(@as(usize, 6), MockBackend.getPolygonCalls()[0].vertex_count);

    // Outline pentagon → five drawLine segments, no drawPolygon.
    MockBackend.resetMock();
    engine.removeShape(EntityId.from(1));
    engine.createShape(
        EntityId.from(2),
        .{ .shape = .{ .polygon = .{
            .sides = 5,
            .radius = 20,
            .fill = .outline,
        } } },
        Position{ .x = 100, .y = 100 },
    );
    engine.render();

    try testing.expectEqual(@as(usize, 0), MockBackend.getPolygonCallCount());
    try testing.expectEqual(@as(usize, 5), MockBackend.getLineCallCount());
}

test "RetainedEngine: filled arc fans through drawPolygon, outline strokes drawLine" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    const Position = gfx.Position;

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    // Filled arc: 8 segments → centre + 9 rim points = 10-vertex fan via
    // one drawPolygon, and crucially NOT a drawCircle.
    engine.createShape(
        EntityId.from(1),
        .{ .shape = .{ .arc = .{
            .radius = 20,
            .start_angle = 0,
            .sweep_angle = 3.14159265,
            .segments = 8,
            .fill = .filled,
        } } },
        Position{ .x = 100, .y = 100 },
    );
    engine.render();

    try testing.expectEqual(@as(usize, 1), MockBackend.getPolygonCallCount());
    try testing.expectEqual(@as(usize, 0), MockBackend.getCircleCallCount());
    // centre + (segments + 1) rim points.
    try testing.expectEqual(@as(usize, 10), MockBackend.getPolygonCalls()[0].vertex_count);

    // Outline arc: rim segments (= segments) + 2 radial edges = 10 lines,
    // no drawPolygon.
    MockBackend.resetMock();
    engine.removeShape(EntityId.from(1));
    engine.createShape(
        EntityId.from(2),
        .{ .shape = .{ .arc = .{
            .radius = 20,
            .start_angle = 0,
            .sweep_angle = 3.14159265,
            .segments = 8,
            .fill = .outline,
        } } },
        Position{ .x = 100, .y = 100 },
    );
    engine.render();

    try testing.expectEqual(@as(usize, 0), MockBackend.getPolygonCallCount());
    try testing.expectEqual(@as(usize, 10), MockBackend.getLineCallCount());
}

test "gfx#285: filled ring issues a triangle strip (2*segments triangles), never a drawCircle" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    const Position = gfx.Position;

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    // Filled full ring: 8 segments → a triangle strip of 2*8 = 16 triangles
    // (two per segment between the inner and outer rims), and crucially NOT a
    // drawCircle (the bgfx filled-disc fallback) or a drawPolygon.
    engine.createShape(
        EntityId.from(1),
        .{ .shape = .{ .ring = .{
            .inner_radius = 8,
            .outer_radius = 16,
            .segments = 8,
            .fill = .filled,
        } } },
        Position{ .x = 100, .y = 100 },
    );
    engine.render();

    try testing.expectEqual(@as(usize, 16), MockBackend.getTriangleCallCount());
    try testing.expectEqual(@as(usize, 0), MockBackend.getCircleCallCount());
    try testing.expectEqual(@as(usize, 0), MockBackend.getPolygonCallCount());
}

test "gfx#285: outline ring strokes inner + outer rim loops with drawLine, no fill" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    const Position = gfx.Position;

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    // Outline full ring (sweep >= tau): 8 segments → 8 inner-rim edges + 8
    // outer-rim edges = 16 drawLines, no radial end-caps (full ring), and no
    // triangles / drawCircle.
    engine.createShape(
        EntityId.from(1),
        .{ .shape = .{ .ring = .{
            .inner_radius = 8,
            .outer_radius = 16,
            .segments = 8,
            .fill = .outline,
        } } },
        Position{ .x = 100, .y = 100 },
    );
    engine.render();

    try testing.expectEqual(@as(usize, 16), MockBackend.getLineCallCount());
    try testing.expectEqual(@as(usize, 0), MockBackend.getTriangleCallCount());
    try testing.expectEqual(@as(usize, 0), MockBackend.getCircleCallCount());

    // Partial sweep (< tau): 8 inner + 8 outer rim edges + 2 radial end-caps
    // = 18 drawLines.
    MockBackend.resetMock();
    engine.removeShape(EntityId.from(1));
    engine.createShape(
        EntityId.from(2),
        .{
            .shape = .{
                .ring = .{
                    .inner_radius = 8,
                    .outer_radius = 16,
                    .start_angle = 0,
                    .sweep_angle = 3.14159265, // half ring
                    .segments = 8,
                    .fill = .outline,
                },
            },
        },
        Position{ .x = 100, .y = 100 },
    );
    engine.render();

    try testing.expectEqual(@as(usize, 18), MockBackend.getLineCallCount());
    try testing.expectEqual(@as(usize, 0), MockBackend.getTriangleCallCount());
}

test "gfx#285: outline circle strokes a line loop, not a filled drawCircle" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    const Position = gfx.Position;

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    // Outline circle: must stroke a closed line loop (not fall back to a
    // filled drawCircle via the backend's drawCircleLines shim, which is the
    // bug this fixes — on bgfx that fallback turned range rings into solid
    // discs). The loop uses a fixed 64-edge tessellation.
    engine.createShape(
        EntityId.from(1),
        .{ .shape = .{ .circle = .{
            .radius = 20,
            .fill = .outline,
        } } },
        Position{ .x = 100, .y = 100 },
    );
    engine.render();

    try testing.expectEqual(@as(usize, 64), MockBackend.getLineCallCount());
    // Crucially NOT a filled disc.
    try testing.expectEqual(@as(usize, 0), MockBackend.getCircleCallCount());

    // Sanity: a *filled* circle still issues exactly one drawCircle and no
    // lines (no regression to the non-outline path).
    MockBackend.resetMock();
    engine.removeShape(EntityId.from(1));
    engine.createShape(
        EntityId.from(2),
        .{ .shape = .{ .circle = .{
            .radius = 20,
            .fill = .filled,
        } } },
        Position{ .x = 100, .y = 100 },
    );
    engine.render();

    try testing.expectEqual(@as(usize, 1), MockBackend.getCircleCallCount());
    try testing.expectEqual(@as(usize, 0), MockBackend.getLineCallCount());
}

test "RetainedEngine: shapes on a layer draw in z_index order (lower first)" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    const Position = gfx.Position;

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    // Two overlapping filled rectangles on the same layer with different
    // z_index values. Hashmap iteration order is arbitrary (not insertion
    // order), so without sorting the draw order is undefined; the sort must
    // produce a deterministic low-z-first order regardless.
    const red = gfx.Color{ .r = 255, .g = 0, .b = 0, .a = 255 };
    const blue = gfx.Color{ .r = 0, .g = 0, .b = 255, .a = 255 };

    engine.createShape(
        EntityId.from(1),
        .{ .shape = .{ .rectangle = .{ .width = 10, .height = 10, .fill = .filled } }, .color = red, .z_index = 5 },
        Position{ .x = 100, .y = 100 },
    );
    engine.createShape(
        EntityId.from(2),
        .{ .shape = .{ .rectangle = .{ .width = 10, .height = 10, .fill = .filled } }, .color = blue, .z_index = -5 },
        Position{ .x = 100, .y = 100 },
    );
    engine.render();

    const shapes = MockBackend.getShapeCalls();
    try testing.expectEqual(@as(usize, 2), shapes.len);
    // Lower z_index (blue, -5) must be drawn first (behind), higher (red, 5) last.
    // ShapeCall records a MockBackend.Color, so compare channels directly.
    try testing.expectEqual(blue.b, shapes[0].color.b);
    try testing.expectEqual(@as(u8, 0), shapes[0].color.r);
    try testing.expectEqual(red.r, shapes[1].color.r);
    try testing.expectEqual(@as(u8, 0), shapes[1].color.b);
}

test "Backend: font bake → upload → unload round trip" {
    const B = Backend(MockBackend);
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const params: gfx.FontBakeParams = .{ .pixel_height = 16 };
    const decoded = try B.decodeFont("ttf", &[_]u8{}, params, testing.allocator);

    // Stub returns 1×1 alpha atlas with one glyph for the first codepoint
    // of the default ASCII printable range (0x20 — space).
    try testing.expectEqual(@as(u32, 1), decoded.width);
    try testing.expectEqual(@as(u32, 1), decoded.height);
    try testing.expectEqual(@as(usize, 1), decoded.bitmap.len);
    try testing.expectEqual(@as(usize, 1), decoded.glyphs.len);
    try testing.expectEqual(@as(u32, 0x20), decoded.codepoint_index[0].codepoint);
    try testing.expectEqual(@as(f32, 16), decoded.line_height);

    const atlas = try B.uploadFontAtlas(decoded);
    try testing.expect(atlas.id != 0);

    // Caller owns all four slices on the success path.
    testing.allocator.free(decoded.bitmap);
    testing.allocator.free(decoded.glyphs);
    testing.allocator.free(decoded.codepoint_index);
    testing.allocator.free(decoded.kerning);

    try testing.expectEqual(@as(u32, 0), MockBackend.getFontAtlasUnloadCalls());
    B.unloadFontAtlas(atlas);
    try testing.expectEqual(@as(u32, 1), MockBackend.getFontAtlasUnloadCalls());
}

test "Backend: font discard path frees decoded slices without uploadFontAtlas" {
    const B = Backend(MockBackend);
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const params: gfx.FontBakeParams = .{};
    const decoded = try B.decodeFont("ttf", &[_]u8{}, params, testing.allocator);

    // Refcount hit zero before the upload — the catalog frees the four owned
    // slices through the same allocator with no GPU-side state to undo.
    // testing.allocator is a GPA; it asserts on leaks or double-frees.
    testing.allocator.free(decoded.bitmap);
    testing.allocator.free(decoded.glyphs);
    testing.allocator.free(decoded.codepoint_index);
    testing.allocator.free(decoded.kerning);
}

test "Backend: decodeFont honours params.ranges first codepoint" {
    const B = Backend(MockBackend);
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const ranges = [_]gfx.CodepointRange{
        .{ .first = 0x41, .last = 0x5B }, // uppercase Latin
    };
    const params: gfx.FontBakeParams = .{ .ranges = &ranges, .pixel_height = 32 };
    const decoded = try B.decodeFont("ttf", &[_]u8{}, params, testing.allocator);
    defer {
        testing.allocator.free(decoded.bitmap);
        testing.allocator.free(decoded.glyphs);
        testing.allocator.free(decoded.codepoint_index);
        testing.allocator.free(decoded.kerning);
    }

    try testing.expectEqual(@as(u32, 0x41), decoded.codepoint_index[0].codepoint);
    try testing.expectEqual(@as(f32, 32), decoded.line_height);
}

// ── RetainedEngine ─────────────────────────────────────────

test "RetainedEngine: create and remove sprite" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    const eid = EntityId.from(1);
    engine.createSprite(eid, .{ .sprite_name = "player" }, .{ .x = 100, .y = 200 });

    try testing.expect(engine.hasEntity(eid));
    try testing.expectEqual(1, engine.spriteCount());

    const sprite = engine.getSprite(eid).?;
    try testing.expectEqualStrings("player", sprite.sprite_name);

    engine.removeSprite(eid);
    try testing.expect(!engine.hasEntity(eid));
    try testing.expectEqual(0, engine.spriteCount());
}

test "RetainedEngine: create and remove shape" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    const eid = EntityId.from(2);
    engine.createShape(eid, Engine.ShapeVisual.circle(25.0), .{ .x = 50, .y = 50 });

    try testing.expect(engine.hasEntity(eid));
    try testing.expectEqual(1, engine.shapeCount());

    engine.removeShape(eid);
    try testing.expect(!engine.hasEntity(eid));
}

test "RetainedEngine: update position" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    const eid = EntityId.from(3);
    engine.createSprite(eid, .{ .sprite_name = "npc" }, .{ .x = 0, .y = 0 });

    engine.updatePosition(eid, .{ .x = 300, .y = 400 });

    // Verify position was updated by rendering and checking draw calls
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    engine.render();

    const calls = MockBackend.getDrawCalls();
    try testing.expectEqual(1, calls.len);
    try testing.expectEqual(300.0, calls[0].dest.x);
    try testing.expectEqual(400.0, calls[0].dest.y);
}

test "RetainedEngine: render produces draw calls" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    engine.createSprite(EntityId.from(1), .{ .sprite_name = "a" }, .{ .x = 10, .y = 20 });
    engine.createSprite(EntityId.from(2), .{ .sprite_name = "b" }, .{ .x = 30, .y = 40 });

    engine.render();

    try testing.expectEqual(2, MockBackend.getDrawCallCount());
}

// ── Material seam (labelle-gfx#305) ────────────────────────

// No-material-backend degrade proof + batching-cost measurement (v1 acceptance).
comptime {
    _ = @import("material_batch_cost.zig");
}

test "Material: a flash sprite routes through drawTextureProMaterial with exact uniforms" {
    // A non-`.none` material the backend supports (mock advertises flash) is
    // forwarded to `drawTextureProMaterial`; the mock records the exact effect
    // + uniform block. A `.none` sprite in the same render takes the plain
    // `drawTexturePro` path (never the material path).
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    engine.createSprite(EntityId.from(1), .{
        .sprite_name = "flasher",
        .material = .{ .effect = .flash, .uniforms = .{ .r = 1, .g = 1, .b = 1, .a = 1, .scalar0 = 0.5 } },
    }, .{ .x = 10, .y = 20 });
    engine.createSprite(EntityId.from(2), .{ .sprite_name = "plain" }, .{ .x = 30, .y = 40 });

    engine.render();

    // One material draw (the flash), one plain draw (the .none sprite).
    try testing.expectEqual(@as(usize, 1), MockBackend.getMaterialCallCount());
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());

    const mats = MockBackend.getMaterialCalls();
    try testing.expectEqual(core.MaterialEffect.flash, mats[0].material.effect);
    try testing.expectEqual(@as(f32, 0.5), mats[0].material.uniforms.scalar0);
    try testing.expectEqual(@as(f32, 1), mats[0].material.uniforms.a);
}

test "Material: SpriteComponent.toVisual carries the material through to SpriteVisual" {
    // The game-facing SpriteComponent (what engine's Game.setMaterial writes,
    // see labelle-engine#790) must propagate its material to the render-side
    // SpriteVisual via toVisual — otherwise a set material never reaches the
    // draw path (labelle-gfx#789).
    const Sprite = SpriteComponent(DefaultLayers);

    // Default: no-effect material, byte-identical to pre-#789 behaviour.
    const plain = (Sprite{ .sprite_name = "plain" }).toVisual();
    try testing.expectEqual(core.MaterialEffect.none, plain.material.effect);

    // A flash material set on the component reaches the visual intact.
    const flashed = (Sprite{
        .sprite_name = "flasher",
        .material = .{ .effect = .flash, .uniforms = .{ .scalar0 = 0.5, .a = 1 } },
    }).toVisual();
    try testing.expectEqual(core.MaterialEffect.flash, flashed.material.effect);
    try testing.expectEqual(@as(f32, 0.5), flashed.material.uniforms.scalar0);
    try testing.expectEqual(@as(f32, 1), flashed.material.uniforms.a);
}

test "Material: an unsupported effect degrades to a plain sprite draw" {
    // The mock declines `outline`, so the renderer's material branch falls back
    // to `drawTexturePro` — the sprite still draws (no MaterialCall), a graceful
    // degradation. warn-once fires (visible in the log; not asserted here).
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    engine.createSprite(EntityId.from(1), .{
        .sprite_name = "outlined",
        .material = .{ .effect = .outline, .uniforms = .{ .r = 1, .scalar0 = 2 } },
    }, .{ .x = 0, .y = 0 });

    engine.render();

    try testing.expectEqual(@as(usize, 0), MockBackend.getMaterialCallCount());
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());
}

test "Material: distinct materials break the batch; two .none sprites share the plain path" {
    // Batching happens inside the backend (immediate submits in gfx). Two
    // sprites carrying DIFFERENT supported materials each issue their own
    // material submit (the batch can't merge across a program/uniform switch —
    // RFC §1.4), while two `.none` sprites both take the fully-batchable plain
    // path. This test pins those two counts.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    // Two different supported materials → two distinct material submits.
    engine.createSprite(EntityId.from(1), .{
        .sprite_name = "a",
        .z_index = 0,
        .material = .{ .effect = .flash, .uniforms = .{ .scalar0 = 0.3 } },
    }, .{ .x = 0, .y = 0 });
    engine.createSprite(EntityId.from(2), .{
        .sprite_name = "b",
        .z_index = 1,
        .material = .{ .effect = .palette_swap, .uniforms = .{ .aux_texture = 7, .aux_count = 4 } },
    }, .{ .x = 0, .y = 0 });
    // Two plain sprites → two plain (batchable) draws.
    engine.createSprite(EntityId.from(3), .{ .sprite_name = "c", .z_index = 2 }, .{ .x = 0, .y = 0 });
    engine.createSprite(EntityId.from(4), .{ .sprite_name = "d", .z_index = 3 }, .{ .x = 0, .y = 0 });

    engine.render();

    try testing.expectEqual(@as(usize, 2), MockBackend.getMaterialCallCount());
    try testing.expectEqual(@as(usize, 2), MockBackend.getDrawCallCount());

    const mats = MockBackend.getMaterialCalls();
    try testing.expectEqual(core.MaterialEffect.flash, mats[0].material.effect);
    try testing.expectEqual(core.MaterialEffect.palette_swap, mats[1].material.effect);
    try testing.expectEqual(@as(u32, 7), mats[1].material.uniforms.aux_texture);
}

test "Material: gfx re-exports the core types + capability helper" {
    // The seam types are reachable through gfx alongside BlendMode (RFC §1.3).
    try testing.expectEqual(core.Material, gfx.Material);
    try testing.expectEqual(core.MaterialEffect, gfx.MaterialEffect);
    try testing.expectEqual(core.MaterialUniforms, gfx.MaterialUniforms);

    // A backend WITHOUT `drawTextureProMaterial` advertises nothing and the
    // wrapper degrades every material at zero cost (comptime-gated) — proven
    // through gfx's re-exported helper so the renderer path compiles for a
    // materialless backend too.
    const NoMaterial = struct {
        pub const Texture = struct { id: u32 };
        pub const Color = struct { r: u8, g: u8, b: u8, a: u8 };
        pub const Rectangle = struct { x: f32, y: f32, width: f32, height: f32 };
        pub const Vector2 = struct { x: f32, y: f32 };
        pub const Camera2D = struct { zoom: f32 = 1 };
        const C = @This().Color;

        pub const white = C{ .r = 255, .g = 255, .b = 255, .a = 255 };
        pub const black = C{ .r = 0, .g = 0, .b = 0, .a = 255 };
        pub const red = C{ .r = 255, .g = 0, .b = 0, .a = 255 };
        pub const green = C{ .r = 0, .g = 255, .b = 0, .a = 255 };
        pub const blue = C{ .r = 0, .g = 0, .b = 255, .a = 255 };
        pub const transparent = C{ .r = 0, .g = 0, .b = 0, .a = 0 };

        var draws: usize = 0;
        pub fn drawTexturePro(_: Texture, _: Rectangle, _: Rectangle, _: Vector2, _: f32, _: C) void {
            draws += 1;
        }
        pub fn drawRectangleRec(_: Rectangle, _: C) void {}
        pub fn drawCircle(_: f32, _: f32, _: f32, _: C) void {}
        pub fn drawTriangle(_: Vector2, _: Vector2, _: Vector2, _: C) void {}
        pub fn drawPolygon(_: []const Vector2, _: C) void {}
        pub fn drawLine(_: f32, _: f32, _: f32, _: f32, _: f32, _: C) void {}
        pub fn drawText(_: [:0]const u8, _: f32, _: f32, _: f32, _: C) void {}
        pub fn loadTexture(_: [:0]const u8) !Texture {
            return .{ .id = 1 };
        }
        pub fn decodeImage(_: [:0]const u8, _: []const u8, allocator: std.mem.Allocator) !core.DecodedImage {
            const pixels = try allocator.alloc(u8, 4);
            @memset(pixels, 0);
            return .{ .pixels = pixels, .width = 1, .height = 1 };
        }
        pub fn uploadTexture(_: core.DecodedImage) !Texture {
            return .{ .id = 2 };
        }
        pub fn unloadTexture(_: Texture) void {}
        pub fn beginMode2D(_: Camera2D) void {}
        pub fn endMode2D() void {}
        pub fn getScreenWidth() i32 {
            return 640;
        }
        pub fn getScreenHeight() i32 {
            return 480;
        }
        pub fn screenToWorld(pos: Vector2, _: Camera2D) Vector2 {
            return pos;
        }
        pub fn worldToScreen(pos: Vector2, _: Camera2D) Vector2 {
            return pos;
        }
        pub fn setDesignSize(_: i32, _: i32) void {}
    };

    const empty = comptime gfx.materialCapabilities(NoMaterial);
    try testing.expectEqual(@as(usize, 0), empty.effects.len);

    const B = Backend(NoMaterial);
    try testing.expect(!B.materialSupported(.flash));
    const tex = try B.loadTexture("x.png");
    const rect = NoMaterial.Rectangle{ .x = 0, .y = 0, .width = 1, .height = 1 };
    const origin = NoMaterial.Vector2{ .x = 0, .y = 0 };
    B.drawTextureProMaterial(tex, rect, rect, origin, 0, B.white, .{ .effect = .flash });
    try testing.expectEqual(@as(usize, 1), NoMaterial.draws);
}

// ── Post-fx stack driver (labelle-gfx#305, RFC §2.4) ───────────────────────

const PostFxDriver = gfx.PostFxDriver;
const PostPass = gfx.PostPass;

/// A full-contract render backend that implements NEITHER the render-target
/// sub-surface NOR `applyPostPass` — the whole-seam degradation fixture.
const NoPostFxBackend = struct {
    pub const Texture = struct { id: u32 };
    pub const Color = struct { r: u8, g: u8, b: u8, a: u8 };
    pub const Rectangle = struct { x: f32, y: f32, width: f32, height: f32 };
    pub const Vector2 = struct { x: f32, y: f32 };
    pub const Camera2D = struct { zoom: f32 = 1 };
    const C = @This().Color;

    pub const white = C{ .r = 255, .g = 255, .b = 255, .a = 255 };
    pub const black = C{ .r = 0, .g = 0, .b = 0, .a = 255 };
    pub const red = C{ .r = 255, .g = 0, .b = 0, .a = 255 };
    pub const green = C{ .r = 0, .g = 255, .b = 0, .a = 255 };
    pub const blue = C{ .r = 0, .g = 0, .b = 255, .a = 255 };
    pub const transparent = C{ .r = 0, .g = 0, .b = 0, .a = 0 };

    pub fn drawTexturePro(_: Texture, _: Rectangle, _: Rectangle, _: Vector2, _: f32, _: C) void {}
    pub fn drawRectangleRec(_: Rectangle, _: C) void {}
    pub fn drawCircle(_: f32, _: f32, _: f32, _: C) void {}
    pub fn drawTriangle(_: Vector2, _: Vector2, _: Vector2, _: C) void {}
    pub fn drawPolygon(_: []const Vector2, _: C) void {}
    pub fn drawLine(_: f32, _: f32, _: f32, _: f32, _: f32, _: C) void {}
    pub fn drawText(_: [:0]const u8, _: f32, _: f32, _: f32, _: C) void {}
    pub fn loadTexture(_: [:0]const u8) !Texture {
        return .{ .id = 1 };
    }
    pub fn decodeImage(_: [:0]const u8, _: []const u8, allocator: std.mem.Allocator) !core.DecodedImage {
        const pixels = try allocator.alloc(u8, 4);
        @memset(pixels, 0);
        return .{ .pixels = pixels, .width = 1, .height = 1 };
    }
    pub fn uploadTexture(_: core.DecodedImage) !Texture {
        return .{ .id = 2 };
    }
    pub fn unloadTexture(_: Texture) void {}
    pub fn beginMode2D(_: Camera2D) void {}
    pub fn endMode2D() void {}
    pub fn getScreenWidth() i32 {
        return 640;
    }
    pub fn getScreenHeight() i32 {
        return 480;
    }
    pub fn screenToWorld(pos: Vector2, _: Camera2D) Vector2 {
        return pos;
    }
    pub fn worldToScreen(pos: Vector2, _: Camera2D) Vector2 {
        return pos;
    }
    pub fn setDesignSize(_: i32, _: i32) void {}
};

test "PostFx: a [bloom, vignette] stack ping-pongs the two targets in order" {
    // The gfx driver owns the two-buffer ping-pong. Both passes are supported by
    // the mock, so each records an `applyPostPass` with correctly ALTERNATING
    // src/dst (target_a→target_b, then target_b→target_a).
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var driver = PostFxDriver(MockBackend){};
    defer driver.deinit();
    driver.setPostFx(&.{
        .{ .kind = .bloom, .uniforms = .{ .scalar0 = 0.8, .scalar1 = 0.6 } },
        .{ .kind = .vignette, .uniforms = .{ .scalar0 = 0.5 } },
    });

    try testing.expect(driver.active());
    try testing.expect(driver.begin(320, 240));
    // Exactly two ping-pong buffers were allocated (both distinct, non-zero).
    const targets = MockBackend.getRenderTargetCalls();
    try testing.expectEqual(@as(usize, 2), targets.len);
    const t_a = targets[0].id;
    const t_b = targets[1].id;
    try testing.expect(t_a != 0 and t_b != 0 and t_a != t_b);
    // The scene was redirected offscreen into target_a.
    try testing.expectEqual(t_a, MockBackend.getActiveRenderTarget());

    driver.resolve(320, 240);

    const passes = MockBackend.getPostPassCalls();
    try testing.expectEqual(@as(usize, 2), passes.len);
    // Order preserved.
    try testing.expectEqual(core.PostPassKind.bloom, passes[0].kind);
    try testing.expectEqual(core.PostPassKind.vignette, passes[1].kind);
    // Ping-pong: bloom reads a→writes b; vignette reads b→writes a.
    try testing.expectEqual(t_a, passes[0].src);
    try testing.expectEqual(t_b, passes[0].dst);
    try testing.expectEqual(t_b, passes[1].src);
    try testing.expectEqual(t_a, passes[1].dst);
    // Redirection ended (back to backbuffer) before the final blit.
    try testing.expectEqual(@as(u32, 0), MockBackend.getActiveRenderTarget());
}

test "PostFx: surface loss — invalidateTargets forgets without destroying, next begin re-creates (#364)" {
    // Android surface cycle: the backend drops its whole render-target pool
    // with the dead context. The driver must FORGET its ids (no destroy through
    // a dead context) and re-create on the next frame. The canvas size is
    // unchanged across the cycle, so without the invalidation `ensureTargets`
    // would keep the stale ids forever and post-fx would silently stop.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var driver = PostFxDriver(MockBackend){};
    defer driver.deinit();
    driver.setPostFx(&.{ .{ .kind = .bloom }, .{ .kind = .vignette } });

    try testing.expect(driver.begin(320, 240));
    driver.resolve(320, 240);
    try testing.expectEqual(@as(usize, 2), MockBackend.getRenderTargetCalls().len);

    // Control: a second frame at the SAME size re-uses the targets — this is
    // exactly why a surface cycle alone never triggers re-creation.
    try testing.expect(driver.begin(320, 240));
    driver.resolve(320, 240);
    try testing.expectEqual(@as(usize, 2), MockBackend.getRenderTargetCalls().len);

    const destroys_before = MockBackend.getRenderTargetDestroyCount();
    driver.invalidateTargets();
    // Forget, never destroy: the context that owned them is gone.
    try testing.expectEqual(destroys_before, MockBackend.getRenderTargetDestroyCount());
    // The stack survives the surface cycle.
    try testing.expect(driver.active());
    try testing.expectEqual(@as(usize, 2), driver.stack().len);

    // Same size again — this time the targets ARE re-created (the mechanism).
    try testing.expect(driver.begin(320, 240));
    const calls = MockBackend.getRenderTargetCalls();
    try testing.expectEqual(@as(usize, 4), calls.len);
    const new_a = calls[2].id;
    const new_b = calls[3].id;
    try testing.expect(new_a != 0 and new_b != 0 and new_a != new_b);
    // The scene is redirected into the NEW target, and the chain runs on them.
    try testing.expectEqual(new_a, MockBackend.getActiveRenderTarget());
    driver.resolve(320, 240);
    const passes = MockBackend.getPostPassCalls();
    const last = passes[passes.len - 2 ..];
    try testing.expectEqual(new_a, last[0].src);
    try testing.expectEqual(new_b, last[0].dst);
    try testing.expectEqual(new_b, last[1].src);
    try testing.expectEqual(new_a, last[1].dst);
}

test "PostFx: RetainedEngine.invalidatePostFxTargets reaches the driver (the seam the engine calls, #364)" {
    // `labelle-engine`'s `Game.surfaceLost` calls this through `renderer.inner`
    // behind an `@hasDecl` guard, so a rename would silently drop the call and
    // bring #364 back. Drive it for real: the engine's own driver must forget
    // its targets without destroying them, keep the stack, and re-create.
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();
    engine.setPostFx(&.{.{ .kind = .bloom }});

    try testing.expect(engine.post_fx.begin(320, 240));
    engine.post_fx.resolve(320, 240);
    try testing.expect(engine.post_fx.target_a != 0);

    const destroys_before = MockBackend.getRenderTargetDestroyCount();
    engine.invalidatePostFxTargets();
    try testing.expectEqual(@as(u32, 0), engine.post_fx.target_a);
    try testing.expectEqual(@as(u32, 0), engine.post_fx.target_b);
    try testing.expectEqual(destroys_before, MockBackend.getRenderTargetDestroyCount());
    try testing.expectEqual(@as(usize, 1), engine.post_fx.stack().len);

    try testing.expect(engine.post_fx.begin(320, 240));
    try testing.expectEqual(@as(usize, 4), MockBackend.getRenderTargetCalls().len);
    engine.post_fx.resolve(320, 240);
}

test "PostFx: an unsupported pass is skipped (warn-once) without breaking the chain" {
    // The mock declines `crt`. The driver skips it WITHOUT advancing the
    // ping-pong pair, warns once, and the surrounding supported passes still run.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var driver = PostFxDriver(MockBackend){};
    defer driver.deinit();
    driver.setPostFx(&.{
        .{ .kind = .bloom },
        .{ .kind = .crt }, // unsupported by the mock
        .{ .kind = .vignette },
    });

    try testing.expect(!driver.warnedFor(.crt));
    try testing.expect(driver.begin(64, 64));
    driver.resolve(64, 64);

    // crt dropped → only bloom + vignette applied.
    const passes = MockBackend.getPostPassCalls();
    try testing.expectEqual(@as(usize, 2), passes.len);
    try testing.expectEqual(core.PostPassKind.bloom, passes[0].kind);
    try testing.expectEqual(core.PostPassKind.vignette, passes[1].kind);
    // Contiguous ping-pong across the skip: bloom a→b, vignette b→a (the skipped
    // crt did NOT advance the pair, so vignette reads bloom's output).
    try testing.expectEqual(passes[0].dst, passes[1].src);
    try testing.expect(driver.warnedFor(.crt));

    // warn-once: a second frame re-skips crt but the guard is still latched
    // (only ever one log line).
    MockBackend.resetMock();
    _ = driver.begin(64, 64);
    driver.resolve(64, 64);
    try testing.expectEqual(@as(usize, 2), MockBackend.getPostPassCallCount());
    try testing.expect(driver.warnedFor(.crt));
}

test "PostFx: an empty stack allocates no targets and applies no passes (zero cost)" {
    // The default/empty stack must be byte-identical to no-post-fx: `active()`
    // false, `begin` returns false + allocates/binds NOTHING, `resolve` no-ops.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var driver = PostFxDriver(MockBackend){};
    defer driver.deinit();

    try testing.expect(!driver.active());
    try testing.expect(!driver.begin(320, 240));
    driver.resolve(320, 240);

    try testing.expectEqual(@as(usize, 0), MockBackend.getRenderTargetCallCount());
    try testing.expectEqual(@as(usize, 0), MockBackend.getPostPassCallCount());
    try testing.expectEqual(@as(u32, 0), MockBackend.getActiveRenderTarget());
}

test "PostFx: a backend without the render-target/post-fx seams degrades the whole stack" {
    // A full-contract backend that implements NEITHER the render-target
    // sub-surface NOR `applyPostPass`. `active()` is comptime-false, so the whole
    // stack is a no-op that still compiles at zero cost.
    var driver = PostFxDriver(NoPostFxBackend){};
    defer driver.deinit();
    driver.setPostFx(&.{ .{ .kind = .bloom }, .{ .kind = .vignette } });

    try testing.expect(!PostFxDriver(NoPostFxBackend).backendSupportsPostFx());
    try testing.expect(!driver.active());
    try testing.expect(!driver.begin(100, 100));
    driver.resolve(100, 100); // no-op, compiles
    // Stack still tracked (the game asked for it); it's just never driven.
    try testing.expectEqual(@as(usize, 2), driver.stack().len);
}

test "PostFx: setPostFx / pushPostPass / clearPostFx mutate the stack" {
    var driver = PostFxDriver(MockBackend){};
    defer driver.deinit();

    try testing.expectEqual(@as(usize, 0), driver.stack().len);

    driver.setPostFx(&.{ .{ .kind = .bloom }, .{ .kind = .crt } });
    try testing.expectEqual(@as(usize, 2), driver.stack().len);
    try testing.expectEqual(core.PostPassKind.bloom, driver.stack()[0].kind);

    driver.pushPostPass(.{ .kind = .vignette, .uniforms = .{ .scalar0 = 0.3 } });
    try testing.expectEqual(@as(usize, 3), driver.stack().len);
    try testing.expectEqual(core.PostPassKind.vignette, driver.stack()[2].kind);
    try testing.expectEqual(@as(f32, 0.3), driver.stack()[2].uniforms.scalar0);

    // setPostFx REPLACES (not appends).
    driver.setPostFx(&.{.{ .kind = .color_grade }});
    try testing.expectEqual(@as(usize, 1), driver.stack().len);
    try testing.expectEqual(core.PostPassKind.color_grade, driver.stack()[0].kind);

    driver.clearPostFx();
    try testing.expectEqual(@as(usize, 0), driver.stack().len);
}

test "PostFx: the engine runtime API drives the stack through render()" {
    // End-to-end through the retained engine surface: `setPostFx` + `render()`
    // redirects the scene offscreen and runs the ping-pong; `clearPostFx`
    // returns to the zero-cost straight-to-backbuffer path (no passes applied).
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    engine.createSprite(EntityId.from(1), .{ .sprite_name = "scene" }, .{ .x = 10, .y = 20 });

    engine.setPostFx(&.{ .{ .kind = .bloom }, .{ .kind = .vignette } });
    engine.render();
    try testing.expectEqual(@as(usize, 2), MockBackend.getRenderTargetCallCount());
    try testing.expectEqual(@as(usize, 2), MockBackend.getPostPassCallCount());
    // The sprite still drew (into the offscreen target).
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());

    // Clear → next frame allocates no NEW targets and applies no passes.
    MockBackend.resetMock();
    engine.clearPostFx();
    engine.render();
    try testing.expectEqual(@as(usize, 0), MockBackend.getRenderTargetCallCount());
    try testing.expectEqual(@as(usize, 0), MockBackend.getPostPassCallCount());
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());
}

test "PostFx: clearing the stack MID-frame still unbinds + composites (no lost frame)" {
    // gfx#309 Bug 1. A hook (`on_before_layers`/`on_after_layer`) clears the
    // post-fx stack AFTER `begin()` already redirected the scene into target_a.
    // The renderer snapshots `active()` ONCE, so `resolve()` still runs — and it
    // must gate on `redirected` (not `active()`): it MUST `endRenderTarget()`
    // (no leaked binding into the next frame) and composite target_a to the
    // backbuffer (no lost/black frame), even with an empty stack.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var driver = PostFxDriver(MockBackend){};
    defer driver.deinit();
    driver.setPostFx(&.{ .{ .kind = .bloom }, .{ .kind = .vignette } });

    try testing.expect(driver.begin(320, 240));
    const t_a = MockBackend.getRenderTargetCalls()[0].id;
    // begin() bound target_a offscreen.
    try testing.expectEqual(t_a, MockBackend.getActiveRenderTarget());

    // A mid-render hook empties the stack.
    driver.clearPostFx();
    try testing.expect(!driver.active());

    driver.resolve(320, 240);

    // THE discriminator: `endRenderTarget` ran, so the redirect is unbound
    // (active back to backbuffer 0). If `resolve()` were still gated on
    // `active()` this would FAIL — target_a would stay bound and leak into the
    // next frame. No passes ran (the stack was empty).
    try testing.expectEqual(@as(u32, 0), MockBackend.getActiveRenderTarget());
    try testing.expectEqual(@as(usize, 0), MockBackend.getPostPassCallCount());
    // No NEW targets allocated during resolve (the two from begin are reused).
    try testing.expectEqual(@as(usize, 2), MockBackend.getRenderTargetCallCount());

    // Never-redirected ⇒ resolve is a true no-op (redirected latch cleared).
    driver.resolve(320, 240);
    try testing.expectEqual(@as(u32, 0), MockBackend.getActiveRenderTarget());
}

/// A render backend that models the bgfx-style NESTING render-target stack
/// (`view_stack`) AND records the composite target of `drawRenderTarget`. The
/// core `MockBackend` is a FLAT recorder — `endRenderTarget` resets to the
/// backbuffer (0) with no stack, so it cannot express nesting — this local
/// fixture does, letting us assert (a) Bug 1's composite lands and (b) Bug 2's
/// post-fx nests inside a caller-bound (mirror/capture) target.
const StackRtBackend = struct {
    pub const Texture = struct { id: u32 };
    pub const Color = struct { r: u8, g: u8, b: u8, a: u8 };
    pub const Rectangle = struct { x: f32, y: f32, width: f32, height: f32 };
    pub const Vector2 = struct { x: f32, y: f32 };
    pub const Camera2D = struct { zoom: f32 = 1 };
    const C = @This().Color;

    pub const white = C{ .r = 255, .g = 255, .b = 255, .a = 255 };
    pub const black = C{ .r = 0, .g = 0, .b = 0, .a = 255 };
    pub const red = C{ .r = 255, .g = 0, .b = 0, .a = 255 };
    pub const green = C{ .r = 0, .g = 255, .b = 0, .a = 255 };
    pub const blue = C{ .r = 0, .g = 0, .b = 255, .a = 255 };
    pub const transparent = C{ .r = 0, .g = 0, .b = 0, .a = 0 };

    pub fn drawTexturePro(_: Texture, _: Rectangle, _: Rectangle, _: Vector2, _: f32, _: C) void {}
    pub fn drawRectangleRec(_: Rectangle, _: C) void {}
    pub fn drawCircle(_: f32, _: f32, _: f32, _: C) void {}
    pub fn drawTriangle(_: Vector2, _: Vector2, _: Vector2, _: C) void {}
    pub fn drawPolygon(_: []const Vector2, _: C) void {}
    pub fn drawLine(_: f32, _: f32, _: f32, _: f32, _: f32, _: C) void {}
    pub fn drawText(_: [:0]const u8, _: f32, _: f32, _: f32, _: C) void {}
    pub fn loadTexture(_: [:0]const u8) !Texture {
        return .{ .id = 1 };
    }
    pub fn decodeImage(_: [:0]const u8, _: []const u8, allocator: std.mem.Allocator) !core.DecodedImage {
        const pixels = try allocator.alloc(u8, 4);
        @memset(pixels, 0);
        return .{ .pixels = pixels, .width = 1, .height = 1 };
    }
    pub fn uploadTexture(_: core.DecodedImage) !Texture {
        return .{ .id = 2 };
    }
    pub fn unloadTexture(_: Texture) void {}
    pub fn beginMode2D(_: Camera2D) void {}
    pub fn endMode2D() void {}
    pub fn getScreenWidth() i32 {
        return 640;
    }
    pub fn getScreenHeight() i32 {
        return 480;
    }
    pub fn screenToWorld(pos: Vector2, _: Camera2D) Vector2 {
        return pos;
    }
    pub fn worldToScreen(pos: Vector2, _: Camera2D) Vector2 {
        return pos;
    }
    pub fn setDesignSize(_: i32, _: i32) void {}

    // ── Render-target sub-surface (NESTING, like bgfx's view_stack) ──────────
    const Composite = struct { src: u32, into: u32 };
    threadlocal var counter: u32 = 1;
    threadlocal var view_stack: [8]u32 = undefined;
    threadlocal var depth: usize = 0;
    threadlocal var active: u32 = 0; // 0 = backbuffer
    threadlocal var composites: [16]Composite = undefined;
    threadlocal var composite_count: usize = 0;
    threadlocal var post_pass_count: usize = 0;

    pub fn reset() void {
        counter = 1;
        depth = 0;
        active = 0;
        composite_count = 0;
        post_pass_count = 0;
    }
    pub fn currentTarget() u32 {
        return active;
    }
    pub fn compositeCalls() []const Composite {
        return composites[0..composite_count];
    }
    pub fn postPassCount() usize {
        return post_pass_count;
    }

    pub fn createRenderTarget(_: u16, _: u16) u32 {
        const id = counter;
        counter += 1;
        return id;
    }
    pub fn beginRenderTarget(id: u32) void {
        // Save the enclosing target, then switch — the nesting semantics bgfx's
        // `view_stack` implements and the contract documents ("restore to the
        // primary view OR an enclosing target").
        if (depth < view_stack.len) view_stack[depth] = active;
        depth += 1;
        active = id;
    }
    pub fn endRenderTarget() void {
        if (depth == 0) {
            active = 0;
            return;
        }
        depth -= 1;
        active = if (depth < view_stack.len) view_stack[depth] else 0;
    }
    pub fn drawRenderTarget(id: u32, _: Rectangle, _: C) void {
        // Composite into WHATEVER target is currently bound (the backbuffer, or
        // an enclosing caller-bound target).
        if (composite_count < composites.len) {
            composites[composite_count] = .{ .src = id, .into = active };
            composite_count += 1;
        }
    }
    pub fn destroyRenderTarget(_: u32) void {}
    pub fn applyPostPass(_: PostPass, _: u32, _: u32) void {
        // Balanced view save/restore (bgfx does `defer setActiveView(saved)`), so
        // the enclosing target stays active across the ping-pong chain.
        post_pass_count += 1;
    }
};

test "PostFx: Bug 1 — cleared mid-frame composites the scene to the backbuffer" {
    // Same Bug-1 scenario, but on the NESTING fixture so we can assert the
    // composite ACTUALLY happens: target_a is drawn into the backbuffer (0).
    StackRtBackend.reset();

    var driver = PostFxDriver(StackRtBackend){};
    defer driver.deinit();
    driver.setPostFx(&.{ .{ .kind = .bloom }, .{ .kind = .vignette } });

    try testing.expect(driver.begin(320, 240));
    driver.clearPostFx(); // hook empties the stack mid-frame
    driver.resolve(320, 240);

    // endRenderTarget unbound the redirect (back to the backbuffer).
    try testing.expectEqual(@as(u32, 0), StackRtBackend.currentTarget());
    // Zero passes ran, but the scene (target_a = id 1) WAS composited to the
    // backbuffer (into = 0) — no lost frame.
    try testing.expectEqual(@as(usize, 0), StackRtBackend.postPassCount());
    const comps = StackRtBackend.compositeCalls();
    try testing.expectEqual(@as(usize, 1), comps.len);
    try testing.expectEqual(@as(u32, 1), comps[0].src); // target_a
    try testing.expectEqual(@as(u32, 0), comps[0].into); // backbuffer
}

test "PostFx: Bug 2 — post-fx nests inside a caller-bound render target (mirror/capture)" {
    // gfx#309 Bug 2. A caller (headless capture / transport mirror) wraps the
    // camera-aware render in beginRenderTarget(capture)/endRenderTarget(). The
    // post-fx driver's begin/resolve run INSIDE that. With a nesting render-
    // target stack (bgfx's view_stack — the ONLY real backend implementing the
    // seam; others degrade), the post-fx'd result composites into the CALLER's
    // target, not the backbuffer, and the caller's target is restored afterward.
    StackRtBackend.reset();

    var driver = PostFxDriver(StackRtBackend){};
    defer driver.deinit();
    driver.setPostFx(&.{ .{ .kind = .bloom }, .{ .kind = .vignette } });

    // Caller binds its capture target (id 1 is the caller's; the driver's two
    // ping-pong targets are created lazily inside begin()).
    const capture = StackRtBackend.createRenderTarget(320, 240);
    StackRtBackend.beginRenderTarget(capture);
    try testing.expectEqual(capture, StackRtBackend.currentTarget());

    // The whole-frame post-fx render happens inside the caller's target.
    try testing.expect(driver.begin(320, 240));
    // Scene is now redirected into the driver's target_a (nested on top).
    try testing.expect(StackRtBackend.currentTarget() != capture);
    driver.resolve(320, 240);

    // After resolve the caller's target is restored (nesting popped correctly).
    try testing.expectEqual(capture, StackRtBackend.currentTarget());
    // Both passes ran, and the FINAL composite landed INTO the caller's capture
    // target — not the backbuffer. This is the "handled" outcome: post-fx-in-
    // mirror works because the render-target stack nests.
    try testing.expectEqual(@as(usize, 2), StackRtBackend.postPassCount());
    const comps = StackRtBackend.compositeCalls();
    try testing.expectEqual(@as(usize, 1), comps.len);
    try testing.expectEqual(capture, comps[0].into);

    // Caller unwinds back to the backbuffer.
    StackRtBackend.endRenderTarget();
    try testing.expectEqual(@as(u32, 0), StackRtBackend.currentTarget());
}

test "RetainedEngine: source_rect default uses width/height as display size" {
    // Legacy behavior — when display_width/height are 0, the renderer
    // falls back to source_rect.width/height for the destination size.
    // This must keep working for atlases where artwork is authored at
    // 1:1 with the texture (the common case).
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    engine.createSprite(EntityId.from(1), .{
        .sprite_name = "a",
        .pivot = .top_left,
        .source_rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 },
    }, .{ .x = 50, .y = 60 });

    engine.render();

    const calls = MockBackend.getDrawCalls();
    try testing.expectEqual(@as(usize, 1), calls.len);
    try testing.expectEqual(100.0, calls[0].dest.width);
    try testing.expectEqual(80.0, calls[0].dest.height);
}

test "RetainedEngine: source_rect display_width/height override frame size" {
    // The fix for labelle-toolkit/labelle-gfx#240. When the texture has
    // been downscaled relative to the original artwork, the atlas
    // loader puts the *physical* texture sub-rect in `width/height`
    // (smaller) and the *un-scaled* design-space dimensions in
    // `display_width/display_height`. The renderer uses the second
    // pair for the destination so the on-screen sprite size stays the
    // same regardless of texture resolution. Texture sub-rect (UV
    // sampling) still uses `width/height`.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    engine.createSprite(EntityId.from(1), .{
        .sprite_name = "a",
        .pivot = .top_left,
        .source_rect = .{
            .x = 0,
            .y = 0,
            .width = 50, // physical texture sub-rect (downscaled half)
            .height = 40,
            .display_width = 100, // intended on-screen size
            .display_height = 80,
        },
    }, .{ .x = 50, .y = 60 });

    engine.render();

    const calls = MockBackend.getDrawCalls();
    try testing.expectEqual(@as(usize, 1), calls.len);
    try testing.expectEqual(100.0, calls[0].dest.width);
    try testing.expectEqual(80.0, calls[0].dest.height);
}

// ── Trim offsets (pivot on the authored canvas) ─────────────
//
// A packer that trims a frame crops its transparent margin, so the
// stored sub-rect is smaller than the canvas the art was drawn on. The
// renderer used to pivot on that cropped rect, re-centring every frame
// on its own silhouette — and since each frame trims differently, the
// subject shifted from frame to frame. `SourceRect.trim_offset_*` +
// `canvas_*` restore the authored geometry.

/// `MockBackend` with the draw ORIGIN recorded — the core recorder keeps
/// only texture/dest/tint, which is precisely why nothing caught the
/// pivot bug. Everything but `drawTexturePro` forwards, so this stays a
/// spy on the real backend rather than a second implementation of it.
const OriginSpyBackend = struct {
    pub const Texture = MockBackend.Texture;
    pub const Color = MockBackend.Color;
    pub const Rectangle = MockBackend.Rectangle;
    pub const Vector2 = MockBackend.Vector2;
    pub const Camera2D = MockBackend.Camera2D;

    pub const white = MockBackend.white;
    pub const black = MockBackend.black;
    pub const red = MockBackend.red;
    pub const green = MockBackend.green;
    pub const blue = MockBackend.blue;
    pub const transparent = MockBackend.transparent;

    pub var last_origin: Vector2 = .{ .x = 0, .y = 0 };
    pub var last_src: Rectangle = .{ .x = 0, .y = 0, .width = 0, .height = 0 };

    pub fn drawTexturePro(t: Texture, src: Rectangle, dest: Rectangle, origin: Vector2, rot: f32, tint: Color) void {
        last_origin = origin;
        last_src = src;
        MockBackend.drawTexturePro(t, src, dest, origin, rot, tint);
    }

    pub fn drawRectangleRec(r: Rectangle, c: Color) void {
        MockBackend.drawRectangleRec(r, c);
    }
    pub fn drawCircle(x: f32, y: f32, radius: f32, c: Color) void {
        MockBackend.drawCircle(x, y, radius, c);
    }
    pub fn drawTriangle(a: Vector2, b: Vector2, c: Vector2, col: Color) void {
        MockBackend.drawTriangle(a, b, c, col);
    }
    pub fn drawPolygon(pts: []const Vector2, c: Color) void {
        MockBackend.drawPolygon(pts, c);
    }
    pub fn drawLine(x1: f32, y1: f32, x2: f32, y2: f32, thickness: f32, c: Color) void {
        MockBackend.drawLine(x1, y1, x2, y2, thickness, c);
    }
    pub fn drawText(txt: [:0]const u8, x: f32, y: f32, size: f32, c: Color) void {
        MockBackend.drawText(txt, x, y, size, c);
    }
    pub fn loadTexture(path: [:0]const u8) !Texture {
        return MockBackend.loadTexture(path);
    }
    pub fn decodeImage(path: [:0]const u8, bytes: []const u8, allocator: std.mem.Allocator) !core.DecodedImage {
        return MockBackend.decodeImage(path, bytes, allocator);
    }
    pub fn uploadTexture(img: core.DecodedImage) !Texture {
        return MockBackend.uploadTexture(img);
    }
    pub fn unloadTexture(t: Texture) void {
        MockBackend.unloadTexture(t);
    }
    pub fn beginMode2D(cam: Camera2D) void {
        MockBackend.beginMode2D(cam);
    }
    pub fn endMode2D() void {
        MockBackend.endMode2D();
    }
    pub fn getScreenWidth() i32 {
        return MockBackend.getScreenWidth();
    }
    pub fn getScreenHeight() i32 {
        return MockBackend.getScreenHeight();
    }
    pub fn screenToWorld(pos: Vector2, cam: Camera2D) Vector2 {
        return MockBackend.screenToWorld(pos, cam);
    }
    pub fn worldToScreen(pos: Vector2, cam: Camera2D) Vector2 {
        return MockBackend.worldToScreen(pos, cam);
    }
    pub fn setDesignSize(w: i32, h: i32) void {
        MockBackend.setDesignSize(w, h);
    }
};

/// A worker-shaped trimmed frame: authored on a 60x69 canvas, the packer
/// kept a 40x60 window starting 12px in from the left and 9px down.
const trimmed_frame: gfx.SourceRect = .{
    .x = 0,
    .y = 0,
    .width = 40,
    .height = 60,
    .canvas_width = 60,
    .canvas_height = 69,
    .trim_offset_x = 12,
    .trim_offset_y = 9,
};

test "trim offsets: an untrimmed frame keeps the plain dest*pivot origin" {
    // The regression guard — every caller that leaves the trim fields at
    // their defaults must get byte-identical geometry to before the fix.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Engine = RetainedEngineWith(OriginSpyBackend, DefaultLayers);
    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    engine.createSprite(EntityId.from(1), .{
        .sprite_name = "a",
        .pivot = .bottom_center,
        .source_rect = .{ .x = 0, .y = 0, .width = 40, .height = 60 },
    }, .{ .x = 100, .y = 100 });
    engine.render();

    try testing.expectEqual(@as(f32, 20), OriginSpyBackend.last_origin.x);
    try testing.expectEqual(@as(f32, 60), OriginSpyBackend.last_origin.y);
}

test "trim offsets: a trimmed frame pivots on the canvas, not the silhouette" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Engine = RetainedEngineWith(OriginSpyBackend, DefaultLayers);
    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    engine.createSprite(EntityId.from(1), .{
        .sprite_name = "a",
        .pivot = .bottom_center,
        .source_rect = trimmed_frame,
    }, .{ .x = 100, .y = 100 });
    engine.render();

    // bottom_center of the 60x69 canvas is (30, 69); the quad's top-left
    // sits at (12, 9) in that canvas, so the origin measured from the
    // quad is (18, 60) — NOT the (20, 60) that pivoting on the 40x60
    // silhouette gives, which is the 2px displacement this fixes.
    try testing.expectEqual(@as(f32, 18), OriginSpyBackend.last_origin.x);
    try testing.expectEqual(@as(f32, 60), OriginSpyBackend.last_origin.y);
}

test "trim offsets: a horizontal flip mirrors the trim offset" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Engine = RetainedEngineWith(OriginSpyBackend, DefaultLayers);
    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    engine.createSprite(EntityId.from(1), .{
        .sprite_name = "a",
        .pivot = .bottom_center,
        .flip_x = true,
        .source_rect = trimmed_frame,
    }, .{ .x = 100, .y = 100 });
    engine.render();

    // The flip mirrors the sub-image inside a quad that does not move, so
    // the quad itself has to move to where the mirrored canvas puts it:
    // the 12px left margin becomes 60-12-40 = 8px, so the origin is
    // 30-8 = 22. Leaving it at 18 would double the error for a worker
    // walking left.
    try testing.expectEqual(@as(f32, 22), OriginSpyBackend.last_origin.x);
    try testing.expectEqual(@as(f32, 60), OriginSpyBackend.last_origin.y);
    // The source width still comes back negated — the flip itself is
    // unchanged by the pivot correction.
    try testing.expectEqual(@as(f32, -40), OriginSpyBackend.last_src.width);
}

test "trim offsets: scale is applied last and stays signed" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Engine = RetainedEngineWith(OriginSpyBackend, DefaultLayers);
    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    engine.createSprite(EntityId.from(1), .{
        .sprite_name = "a",
        .pivot = .bottom_center,
        .scale_x = 2,
        .scale_y = 2,
        .source_rect = trimmed_frame,
    }, .{ .x = 100, .y = 100 });
    engine.render();

    try testing.expectEqual(@as(f32, 36), OriginSpyBackend.last_origin.x);
    try testing.expectEqual(@as(f32, 120), OriginSpyBackend.last_origin.y);
}

test "trim offsets: a negative scale carries the origin's sign" {
    // The renderer feeds a signed `dest_w`/`dest_h` to the backend, so a
    // mirrored quad needs a mirrored origin or it lands on the wrong side
    // of the pivot. `@abs`-ing the scale here would keep the magnitudes
    // below passing while putting the sprite in the wrong place.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Engine = RetainedEngineWith(OriginSpyBackend, DefaultLayers);
    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    engine.createSprite(EntityId.from(1), .{
        .sprite_name = "a",
        .pivot = .bottom_center,
        .scale_x = -2,
        .scale_y = 1,
        .source_rect = trimmed_frame,
    }, .{ .x = 100, .y = 100 });
    engine.render();

    // 18 (canvas pivot minus trim offset) x -2.
    try testing.expectEqual(@as(f32, -36), OriginSpyBackend.last_origin.x);
    try testing.expectEqual(@as(f32, 60), OriginSpyBackend.last_origin.y);
}

test "trim offsets: culling uses the canvas pivot, not the silhouette" {
    // The draw path and the cull-bounds path each compute the pivot
    // origin, and nothing but agreement keeps them honest: if bounds
    // ignored the trim offsets it would place the box 2px off here and
    // cull a sprite that is genuinely on screen.
    //
    // The quad's top-left sits at `pos - origin`. With the trim applied,
    // origin.x is 18, so the quad spans x = 82..122. Pivoting on the
    // silhouette instead gives origin.x = 20 and a span of 80..120. The
    // viewport below starts at x = 120.5 — inside the true quad, past the
    // end of the silhouette-derived one.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = CullEngine.init(testing.allocator, .{});
    defer engine.deinit();

    engine.createSprite(EntityId.from(1), .{
        .sprite_name = "trimmed",
        .layer = .world,
        .pivot = .bottom_center,
        .source_rect = trimmed_frame,
    }, .{ .x = 100, .y = 100 });

    engine.setCullViewport(.{ .x = 120.5, .y = 41, .w = 8, .h = 8 });
    engine.render();
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());
}

test "trim offsets: a populated offset with no canvas falls back to the display size" {
    // Defensive: a loader that fills the offset but not the canvas must
    // not pivot against a zero-width canvas.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Engine = RetainedEngineWith(OriginSpyBackend, DefaultLayers);
    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    engine.createSprite(EntityId.from(1), .{
        .sprite_name = "a",
        .pivot = .bottom_center,
        .source_rect = .{ .x = 0, .y = 0, .width = 40, .height = 60, .trim_offset_x = 12 },
    }, .{ .x = 100, .y = 100 });
    engine.render();

    try testing.expectEqual(@as(f32, 8), OriginSpyBackend.last_origin.x);
    try testing.expectEqual(@as(f32, 60), OriginSpyBackend.last_origin.y);
}

test "RetainedEngine: invisible sprites not rendered" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    engine.createSprite(EntityId.from(1), .{ .sprite_name = "visible" }, .{});
    engine.createSprite(EntityId.from(2), .{ .sprite_name = "hidden", .visible = false }, .{});

    engine.render();

    try testing.expectEqual(1, MockBackend.getDrawCallCount());
}

// ── Primitive types ────────────────────────────────────────

test "EntityId: from/toInt roundtrip" {
    const id = EntityId.from(42);
    try testing.expectEqual(42, id.toInt());
}

test "Pivot: getNormalized returns correct values" {
    const center = Pivot.center.getNormalized(0, 0);
    try testing.expectEqual(0.5, center.x);
    try testing.expectEqual(0.5, center.y);

    const top_left = Pivot.top_left.getNormalized(0, 0);
    try testing.expectEqual(0.0, top_left.x);
    try testing.expectEqual(0.0, top_left.y);

    const custom = Pivot.custom.getNormalized(0.3, 0.7);
    try testing.expectEqual(0.3, custom.x);
    try testing.expectEqual(0.7, custom.y);
}

test "DefaultLayers: sorted by order" {
    const sorted = comptime getSortedLayers(DefaultLayers);
    try testing.expectEqual(DefaultLayers.background, sorted[0]);
    try testing.expectEqual(DefaultLayers.world, sorted[1]);
    try testing.expectEqual(DefaultLayers.ui, sorted[2]);
}

test "VisualTypes: creates types parameterized by layer" {
    const VT = VisualTypes(DefaultLayers);
    const sprite = VT.SpriteVisual{};
    try testing.expectEqual(DefaultLayers.world, sprite.layer);

    const shape = VT.ShapeVisual.circle(10);
    try testing.expectEqual(DefaultLayers.world, shape.layer);
}

test "Custom layers work with RetainedEngine" {
    const MyLayers = enum {
        ground,
        objects,
        effects,

        pub fn config(self: @This()) LayerConfig {
            return switch (self) {
                .ground => .{ .space = .world, .order = -5 },
                .objects => .{ .space = .world, .order = 0 },
                .effects => .{ .space = .screen, .order = 5 },
            };
        }
    };

    const Engine = RetainedEngineWith(MockBackend, MyLayers);
    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    engine.createSprite(EntityId.from(1), .{ .layer = .ground }, .{});
    engine.createSprite(EntityId.from(2), .{ .layer = .effects }, .{});

    try testing.expectEqual(2, engine.spriteCount());
}

// ── GfxRenderer Y-axis offset composition (regression: gfx#274 part 2) ──
//
// A Shape sub-offset (`line.end`, `triangle` p2/p3) is authored in *logical*
// space. The renderer flips the entity `position` into screen space
// (`screen_height - y`); before gfx#274 part 2 the offset was added to the
// *already-flipped* position, so the endpoint landed mirrored in Y. The fix
// composes `position + offset` in logical space and flips the final point
// once — so the recorded endpoint matches `flip(position + offset)` with **no**
// manual `end.y` negation by the caller.

test "GfxRenderer: line endpoint is composed in logical space then flipped once (no Y mirror)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);

    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    const screen_h: f32 = 600;
    renderer.setScreenHeight(screen_h);

    const pos = core.Position{ .x = 100, .y = 200 };
    const end = core.Position{ .x = 30, .y = 40 }; // logical offset, authored as-is

    const entity = ecs.createEntity();
    ecs.addComponent(entity, pos);
    ecs.addComponent(entity, Renderer.Shape{
        .shape = .{ .line = .{ .end = end } },
        .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    });

    renderer.trackEntity(entity, .shape);
    renderer.sync(MockEcs, &ecs);
    renderer.render();

    try testing.expectEqual(@as(usize, 1), MockBackend.getLineCallCount());
    const line = MockBackend.getLineCalls()[0];

    // Start = flip(position).
    try testing.expectEqual(pos.x, line.start_x);
    try testing.expectEqual(screen_h - pos.y, line.start_y);

    // End = flip(position + offset), NOT flip(position) + offset.
    // flip(position + offset).y = screen_h - (pos.y + end.y) = 600 - 240 = 360,
    // i.e. start_y - end.y (360), never the mirrored start_y + end.y (440).
    try testing.expectEqual(pos.x + end.x, line.end_x);
    try testing.expectEqual(screen_h - (pos.y + end.y), line.end_y);
    try testing.expectEqual(line.start_y - end.y, line.end_y);
}

test "GfxRenderer: filled triangle vertices compose in logical space then flip once" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);

    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    const screen_h: f32 = 600;
    renderer.setScreenHeight(screen_h);

    const pos = core.Position{ .x = 100, .y = 200 };
    const p2 = core.Position{ .x = 50, .y = 0 };
    const p3 = core.Position{ .x = 0, .y = 60 };

    const entity = ecs.createEntity();
    ecs.addComponent(entity, pos);
    ecs.addComponent(entity, Renderer.Shape{
        .shape = .{ .triangle = .{ .p2 = p2, .p3 = p3, .fill = .filled } },
        .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    });

    renderer.trackEntity(entity, .shape);
    renderer.sync(MockEcs, &ecs);
    renderer.render();

    try testing.expectEqual(@as(usize, 1), MockBackend.getTriangleCallCount());
    const tri = MockBackend.getTriangleCalls()[0];

    // v1 = flip(position).
    try testing.expectEqual(pos.x, tri.v1.x);
    try testing.expectEqual(screen_h - pos.y, tri.v1.y);
    // v2 = flip(position + p2): p2.y == 0 so only the flipped base moves in x.
    try testing.expectEqual(pos.x + p2.x, tri.v2.x);
    try testing.expectEqual(screen_h - (pos.y + p2.y), tri.v2.y);
    // v3 = flip(position + p3): logical +60 in y must move UP on screen
    // (smaller screen y), i.e. v1.y - 60, never the mirrored v1.y + 60.
    try testing.expectEqual(pos.x + p3.x, tri.v3.x);
    try testing.expectEqual(screen_h - (pos.y + p3.y), tri.v3.y);
    try testing.expectEqual(tri.v1.y - p3.y, tri.v3.y);
}

// ── World-space gizmo rect composes with the camera (regression: gfx#314) ──
//
// A world-space gizmo rect is `corner (x1,y1)` + `size (x2=w, y2=h)`, drawn
// INSIDE `camera.begin()/end()` so the backend camera owns the world→screen
// map. The old `drawGizmoPrimitive` flipped only `.y` (`toScreenY(y1)`) and
// passed `.height = y2` RAW, so under `.up` the rect covered world [y1-h, y1]
// instead of [y1, y1+h] — a slot-sized outline landed a full cell (h) off and
// did not scale with zoom. The fix maps BOTH world corners through the same
// `toScreenY` flip the sprite/entity path uses, so the rect overlays the sprite
// at the same world coords for ANY camera pan/zoom.

test "GfxRenderer: world-space gizmo rect overlays the same world coords as a sprite under a panned/zoomed camera (gfx#314)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();
    MockBackend.setScreenSize(800, 600);

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    const screen_h: f32 = 600;
    renderer.setScreenHeight(screen_h);

    // Pan + zoom the (always-active) camera 0 off its default so the world→
    // screen transform is genuinely non-identity — the condition under which
    // the old bug's drift became a full cell.
    const cam = renderer.getCamera();
    cam.x = 120;
    cam.y = 75;
    cam.zoom = 1.5;

    // A slot-sized (156×93) world rect at a sprite's world position.
    const wx: f32 = 100;
    const wy: f32 = 50;
    const w: f32 = 156;
    const h: f32 = 93;

    const draws = [_]core.GizmoDraw{.{
        .kind = .rect,
        .x1 = wx,
        .y1 = wy,
        .x2 = w,
        .y2 = h,
        .space = .world,
    }};
    renderer.renderGizmoDraws(&draws);

    // Exactly one rect recorded (camera 0 is the only active camera). The mock
    // records the PRE-camera pixel the primitive hands the backend, with the
    // `.up` flip already applied.
    try testing.expectEqual(@as(usize, 1), MockBackend.getShapeCallCount());
    const rec = MockBackend.getShapeCalls()[0].rect;

    // Both world corners flip through the SAME `core.toScreenY` sprites use.
    // Under `.up` the smaller screen-y is the world TOP corner (wy + h).
    const top_screen_y = core.toScreenY(.up, wy + h, screen_h); // 600 - 143 = 457
    const bot_screen_y = core.toScreenY(.up, wy, screen_h); //     600 -  50 = 550
    try testing.expectEqual(wx, rec.x);
    try testing.expectEqual(top_screen_y, rec.y);
    try testing.expectEqual(w, rec.width);
    try testing.expectEqual(h, rec.height);
    // Regression guard: the old bug set `.y = toScreenY(y1)` (the BOTTOM edge)
    // and `.height` raw, so the rect started a full cell (h) too low.
    try testing.expect(rec.y != bot_screen_y);

    // End-to-end: push the recorded pre-camera corners through the SAME camera
    // transform the renderer draws them under (`worldToScreen`), and assert they
    // land on the exact screen pixels of the two WORLD corners as computed by
    // the sprite-facing `camera.worldToScreen`. This is precisely what "the
    // gizmo overlays the sprite at that world coord for any pan/zoom" means.
    const cam2d = cam.toBackend();
    const gizmo_bottom_left = MockBackend.worldToScreen(.{ .x = rec.x, .y = rec.y + rec.height }, cam2d);
    const gizmo_top_left = MockBackend.worldToScreen(.{ .x = rec.x, .y = rec.y }, cam2d);
    const gizmo_top_right = MockBackend.worldToScreen(.{ .x = rec.x + rec.width, .y = rec.y }, cam2d);

    const sprite_bottom_left = cam.worldToScreen(wx, wy);
    const sprite_top_left = cam.worldToScreen(wx, wy + h);
    const sprite_top_right = cam.worldToScreen(wx + w, wy + h);

    try testing.expectApproxEqAbs(sprite_bottom_left.x, gizmo_bottom_left.x, 1e-3);
    try testing.expectApproxEqAbs(sprite_bottom_left.y, gizmo_bottom_left.y, 1e-3);
    try testing.expectApproxEqAbs(sprite_top_left.x, gizmo_top_left.x, 1e-3);
    try testing.expectApproxEqAbs(sprite_top_left.y, gizmo_top_left.y, 1e-3);
    try testing.expectApproxEqAbs(sprite_top_right.x, gizmo_top_right.x, 1e-3);
    try testing.expectApproxEqAbs(sprite_top_right.y, gizmo_top_right.y, 1e-3);
}

test "GfxRendererWith(.down): world-space gizmo rect keeps corner + size (no flip), height not raw-mirrored (gfx#314)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();
    MockBackend.setScreenSize(800, 600);

    // Under `.down`, `toScreenY` is the identity, so a rect at corner (x1,y1)
    // with size (w,h) must record as exactly (x1, y1, w, h) — the fix must be
    // y-axis-agnostic and not introduce an `.up`-only mirror.
    const Renderer = GfxRendererWith(MockBackend, DefaultLayers, u32, .down);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);

    const wx: f32 = 100;
    const wy: f32 = 50;
    const w: f32 = 156;
    const h: f32 = 93;

    const draws = [_]core.GizmoDraw{.{
        .kind = .rect,
        .x1 = wx,
        .y1 = wy,
        .x2 = w,
        .y2 = h,
        .space = .world,
    }};
    renderer.renderGizmoDraws(&draws);

    try testing.expectEqual(@as(usize, 1), MockBackend.getShapeCallCount());
    const rec = MockBackend.getShapeCalls()[0].rect;
    try testing.expectEqual(wx, rec.x);
    try testing.expectEqual(wy, rec.y);
    try testing.expectEqual(w, rec.width);
    try testing.expectEqual(h, rec.height);
}

test "GfxRenderer: screen-space gizmo rect is untouched (corner + size, no camera, no flip) (gfx#314)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();
    MockBackend.setScreenSize(800, 600);

    // The screen-space pass is called with `screen_height == 0` (no flip) and
    // NO camera. With a POSITIVE height the min/|delta| normalisation is a
    // no-op, so a rect at (x1,y1) size (w,h) records verbatim as
    // (x1, y1, w, h). The negative-height case is pinned by the next test.
    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);

    const draws = [_]core.GizmoDraw{.{
        .kind = .rect,
        .x1 = 10,
        .y1 = 20,
        .x2 = 40,
        .y2 = 12,
        .space = .screen,
    }};
    renderer.renderGizmoDraws(&draws);

    try testing.expectEqual(@as(usize, 1), MockBackend.getShapeCallCount());
    const rec = MockBackend.getShapeCalls()[0].rect;
    try testing.expectEqual(@as(f32, 10), rec.x);
    try testing.expectEqual(@as(f32, 20), rec.y);
    try testing.expectEqual(@as(f32, 40), rec.width);
    try testing.expectEqual(@as(f32, 12), rec.height);
}

// ── Negative-height gizmo rects are normalised in both spaces (gfx#322) ──
//
// Decided contract: screen-space and world-space rects BOTH normalise a
// negative height to a positive-height rect (`y = min`, `height = |h|`). A raw
// negative height reaches the backend as an inverted rect, which most backends
// draw as nothing, and the two spaces should behave the same way.

test "GfxRenderer: screen-space gizmo rect with a negative height is normalised to a positive height (gfx#322)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();
    MockBackend.setScreenSize(800, 600);

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);

    const draws = [_]core.GizmoDraw{.{
        .kind = .rect,
        .x1 = 10,
        .y1 = 20,
        .x2 = 40,
        .y2 = -40,
        .space = .screen,
    }};
    renderer.renderGizmoDraws(&draws);

    // Band [y1 + h, y1] = [-20, 20]: `.y` is the min corner, height is |h|.
    try testing.expectEqual(@as(usize, 1), MockBackend.getShapeCallCount());
    const rec = MockBackend.getShapeCalls()[0].rect;
    try testing.expectEqual(@as(f32, 10), rec.x);
    try testing.expectEqual(@as(f32, -20), rec.y);
    try testing.expectEqual(@as(f32, 40), rec.width);
    try testing.expectEqual(@as(f32, 40), rec.height);
}

test "GfxRenderer: world-space gizmo rect with a negative height is normalised to a positive height (gfx#322)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();
    MockBackend.setScreenSize(800, 600);

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    const screen_h: f32 = 600;
    renderer.setScreenHeight(screen_h);

    // World corner (100, 50) with height -40 spans world y [10, 50].
    const draws = [_]core.GizmoDraw{.{
        .kind = .rect,
        .x1 = 100,
        .y1 = 50,
        .x2 = 30,
        .y2 = -40,
        .space = .world,
    }};
    renderer.renderGizmoDraws(&draws);

    // Under `.up` the world top (y = 50) is the smaller screen y: 600 - 50 = 550.
    try testing.expectEqual(@as(usize, 1), MockBackend.getShapeCallCount());
    const rec = MockBackend.getShapeCalls()[0].rect;
    try testing.expectEqual(@as(f32, 100), rec.x);
    try testing.expectEqual(core.toScreenY(.up, 50, screen_h), rec.y);
    try testing.expectEqual(@as(f32, 30), rec.width);
    try testing.expectEqual(@as(f32, 40), rec.height);
}

// ── World gizmos compose with the design→physical aspect-fit (gfx#314) ──
//
// The MockBackend can't catch the *whole* bug: it has no aspect-fit, so a
// gizmo and a sprite at the same design-space coord always coincide there.
// On a REAL backend (e.g. bgfx) draw calls are letterboxed design→
// physical at draw time, gated by a `setApplyFit` global. Every LAYER sets
// that global before `cam.begin()` (renderer.zig layer loop). `renderGizmoDraws`
// was the ONE render pass that never set it — so world gizmos inherited whatever
// fit state the post-fx composite / a `screen_fill` layer left, and drifted from
// sprites by the design→physical scale for ALL primitives (line/circle/arrow/
// rect), not just rect's raw height. (Discovered empirically on flying-platform,
// bgfx 0.13 — a world gizmo landed a full band below its sprite.)
//
// `FitBackend` models exactly that pipeline (design canvas letterboxed into a
// differently-shaped physical framebuffer, fit applied at draw time honoring
// `setApplyFit`, camera pan/zoom in `beginMode2D`). It records the FINAL
// framebuffer pixel of each primitive, so the test can assert a world gizmo
// lands on the same framebuffer pixel as the sprite transform — `camera.
// worldToFramebuffer`, which is `designToPhysical ∘ worldToScreen ∘ toScreenY`,
// i.e. exactly where a sprite (`syncPosition` → design coord, drawn fitted) lands.

var fit_design_w: f32 = 800;
var fit_design_h: f32 = 600;
var fit_phys_w: f32 = 800;
var fit_phys_h: f32 = 1200;
var fit_active: bool = true;
var fit_cam: ?MockBackend.Camera2D = null;
var fit_rec: [64]MockBackend.Vector2 = undefined;
var fit_rec_n: usize = 0;

fn fitResetState(dw: f32, dh: f32, pw: f32, ph: f32) void {
    fit_design_w = dw;
    fit_design_h = dh;
    fit_phys_w = pw;
    fit_phys_h = ph;
    fit_active = true;
    fit_cam = null;
    fit_rec_n = 0;
}

fn fitScaleXY() struct { x: f32, y: f32 } {
    const s = @min(fit_phys_w / fit_design_w, fit_phys_h / fit_design_h);
    return .{ .x = s * fit_design_w / fit_phys_w, .y = s * fit_design_h / fit_phys_h };
}

fn fitCamXform(px: f32, py: f32) MockBackend.Vector2 {
    if (fit_cam) |cam| {
        return .{
            .x = (px - cam.target.x) * cam.zoom + cam.offset.x,
            .y = (py - cam.target.y) * cam.zoom + cam.offset.y,
        };
    }
    return .{ .x = px, .y = py };
}

// The DRAW-time transform: camera → NDC (honoring `fit_active`, like bgfx's
// `toNdc`) → physical framebuffer px. `fit_active == false` skips the fit,
// mimicking a draw issued while the backend is in `screen_fill`/post-fx mode.
fn fitToPhysicalDraw(px: f32, py: f32) MockBackend.Vector2 {
    const c = fitCamXform(px, py);
    const fs = fitScaleXY();
    const fx: f32 = if (fit_active) fs.x else 1.0;
    const fy: f32 = if (fit_active) fs.y else 1.0;
    const ndc_x = ((c.x / fit_design_w) * 2.0 - 1.0) * fx;
    const ndc_y = (1.0 - (c.y / fit_design_h) * 2.0) * fy;
    return .{ .x = (ndc_x + 1.0) * 0.5 * fit_phys_w, .y = (1.0 - ndc_y) * 0.5 * fit_phys_h };
}

fn fitRecord(p: MockBackend.Vector2) void {
    if (fit_rec_n < fit_rec.len) {
        fit_rec[fit_rec_n] = p;
        fit_rec_n += 1;
    }
}

/// Backend that models the design→physical aspect-fit + camera pipeline (bgfx
/// shape). Boring/unused decls delegate to MockBackend so the
/// contract validates; the fit-relevant + recording decls are implemented here.
const FitBackend = struct {
    pub const DecodedImage = MockBackend.DecodedImage;
    pub const Texture = MockBackend.Texture;
    pub const Color = MockBackend.Color;
    pub const Rectangle = MockBackend.Rectangle;
    pub const Vector2 = MockBackend.Vector2;
    pub const Camera2D = MockBackend.Camera2D;

    pub const white = MockBackend.white;
    pub const black = MockBackend.black;
    pub const red = MockBackend.red;
    pub const green = MockBackend.green;
    pub const blue = MockBackend.blue;
    pub const transparent = MockBackend.transparent;
    pub const color = MockBackend.color;

    // Unused-by-this-test required decls — delegated (never called here).
    pub const drawTexturePro = MockBackend.drawTexturePro;
    pub const drawTriangle = MockBackend.drawTriangle;
    pub const drawPolygon = MockBackend.drawPolygon;
    pub const drawText = MockBackend.drawText;
    pub const loadTexture = MockBackend.loadTexture;
    pub const decodeImage = MockBackend.decodeImage;
    pub const uploadTexture = MockBackend.uploadTexture;
    pub const unloadTexture = MockBackend.unloadTexture;
    pub const screenToWorld = MockBackend.screenToWorld;

    // ── Aspect-fit + camera state ──────────────────────────────
    pub fn setApplyFit(active: bool) void {
        fit_active = active;
    }
    pub fn setDesignSize(w: i32, h: i32) void {
        fit_design_w = @floatFromInt(w);
        fit_design_h = @floatFromInt(h);
    }
    pub fn getScreenWidth() i32 {
        return @intFromFloat(fit_design_w);
    }
    pub fn getScreenHeight() i32 {
        return @intFromFloat(fit_design_h);
    }
    // The PHYSICAL surface, separate from the contract's design-space
    // `getScreenWidth`/`getScreenHeight` above — the same split bgfx has
    // (`physicalWidth` returns `screen_w`, `getScreenWidth` returns
    // `design_w`). This backend already tracked both; these decls make
    // the distinction reachable, which is what `framebufferSize` keys on.
    pub fn physicalWidth() i32 {
        return @intFromFloat(fit_phys_w);
    }
    pub fn physicalHeight() i32 {
        return @intFromFloat(fit_phys_h);
    }
    pub fn beginMode2D(cam: Camera2D) void {
        fit_cam = cam;
    }
    pub fn endMode2D() void {
        fit_cam = null;
    }
    // Camera transform in design space (matches bgfx `transformX/Y`).
    pub fn worldToScreen(pos: Vector2, cam: Camera2D) Vector2 {
        return .{
            .x = (pos.x - cam.target.x) * cam.zoom + cam.offset.x,
            .y = (pos.y - cam.target.y) * cam.zoom + cam.offset.y,
        };
    }
    // design → physical, ALWAYS fitted (matches bgfx `designToPhysical`; this is
    // the "where a sprite lands" mapping `worldToFramebuffer` composes with).
    pub fn designToPhysical(pos: Vector2) Vector2 {
        const fs = fitScaleXY();
        const ndc_x = ((pos.x / fit_design_w) * 2.0 - 1.0) * fs.x;
        const ndc_y = (1.0 - (pos.y / fit_design_h) * 2.0) * fs.y;
        return .{ .x = (ndc_x + 1.0) * 0.5 * fit_phys_w, .y = (1.0 - ndc_y) * 0.5 * fit_phys_h };
    }

    // ── Draw primitives: record the FINAL framebuffer pixel ────
    pub fn drawLine(x1: f32, y1: f32, x2: f32, y2: f32, _: f32, _: Color) void {
        fitRecord(fitToPhysicalDraw(x1, y1));
        fitRecord(fitToPhysicalDraw(x2, y2));
    }
    pub fn drawCircle(cx: f32, cy: f32, _: f32, _: Color) void {
        fitRecord(fitToPhysicalDraw(cx, cy));
    }
    pub fn drawRectangleRec(rec: Rectangle, _: Color) void {
        fitRecord(fitToPhysicalDraw(rec.x, rec.y));
        fitRecord(fitToPhysicalDraw(rec.x + rec.width, rec.y + rec.height));
    }
};

fn expectPtEq(expected: anytype, got: anytype) !void {
    try testing.expectApproxEqAbs(@as(f32, expected.x), @as(f32, got.x), 1e-2);
    try testing.expectApproxEqAbs(@as(f32, expected.y), @as(f32, got.y), 1e-2);
}

test "GfxRenderer: line/circle/arrow/rect world gizmos land on the sprite's framebuffer pixel under camera pan+zoom+aspect-fit (gfx#314)" {
    // Design 800x600 letterboxed into an 800x1200 physical framebuffer:
    //   fit_scale = { x = 1.0, y = 0.5 } — the Y axis is genuinely scaled, so a
    //   missing fit shows up as a vertical drift (the reported "band below").
    fitResetState(800, 600, 800, 1200);

    const Renderer = GfxRenderer(FitBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(fit_design_h); // == getScreenHeight(), the flip ref

    const cam = renderer.getCamera();
    cam.x = 130;
    cam.y = 80;
    cam.zoom = 1.4;

    // Adversarial precondition: leave the backend's fit DISABLED before the
    // gizmo pass — exactly what a post-fx composite or a `screen_fill` backdrop
    // layer leaves behind. A correct gizmo pass must assert its OWN fit (like
    // every layer does) and never inherit this. On main it inherits `false` and
    // every assertion below drifts by the y fit_scale (0.5); after the fix the
    // gizmo pass sets fit=true and all four primitives match the sprite pixel.
    const preset_fit_off = false;

    // ── LINE ──────────────────────────────────────────────────
    {
        FitBackend.setApplyFit(preset_fit_off);
        fit_rec_n = 0;
        const ax: f32 = 120;
        const ay: f32 = 64;
        const bx: f32 = 120 + 156;
        const by: f32 = 64 + 93;
        renderer.renderGizmoDraws(&[_]core.GizmoDraw{.{ .kind = .line, .x1 = ax, .y1 = ay, .x2 = bx, .y2 = by, .space = .world }});
        try testing.expect(fit_rec_n >= 2);
        try expectPtEq(cam.worldToFramebuffer(ax, ay), fit_rec[0]);
        try expectPtEq(cam.worldToFramebuffer(bx, by), fit_rec[1]);
    }

    // ── CIRCLE ────────────────────────────────────────────────
    {
        FitBackend.setApplyFit(preset_fit_off);
        fit_rec_n = 0;
        const ccx: f32 = 200;
        const ccy: f32 = 150;
        renderer.renderGizmoDraws(&[_]core.GizmoDraw{.{ .kind = .circle, .x1 = ccx, .y1 = ccy, .x2 = 12, .space = .world }});
        try testing.expect(fit_rec_n >= 1);
        try expectPtEq(cam.worldToFramebuffer(ccx, ccy), fit_rec[0]);
    }

    // ── ARROW (shaft endpoints; recorded first) ───────────────
    {
        FitBackend.setApplyFit(preset_fit_off);
        fit_rec_n = 0;
        const ax: f32 = 90;
        const ay: f32 = 40;
        const bx: f32 = 300;
        const by: f32 = 220;
        renderer.renderGizmoDraws(&[_]core.GizmoDraw{.{ .kind = .arrow, .x1 = ax, .y1 = ay, .x2 = bx, .y2 = by, .space = .world }});
        try testing.expect(fit_rec_n >= 2);
        try expectPtEq(cam.worldToFramebuffer(ax, ay), fit_rec[0]);
        try expectPtEq(cam.worldToFramebuffer(bx, by), fit_rec[1]);
    }

    // ── RECT (corner + size; both flipped world corners) ──────
    {
        FitBackend.setApplyFit(preset_fit_off);
        fit_rec_n = 0;
        const wx: f32 = 100;
        const wy: f32 = 50;
        const w: f32 = 156;
        const h: f32 = 93;
        renderer.renderGizmoDraws(&[_]core.GizmoDraw{.{ .kind = .rect, .x1 = wx, .y1 = wy, .x2 = w, .y2 = h, .space = .world }});
        try testing.expect(fit_rec_n >= 2);
        // The rect's design-space top-left corner is the flipped world TOP
        // corner (wx, wy+h); the far corner is (wx+w, wy). Both must map to the
        // sprite framebuffer pixels of those world coords.
        try expectPtEq(cam.worldToFramebuffer(wx, wy + h), fit_rec[0]);
        try expectPtEq(cam.worldToFramebuffer(wx + w, wy), fit_rec[1]);
    }
}

// ── Y-axis convention (gfx#276) ────────────────────────────
//
// The renderer's vertical flip is comptime-parameterized by the project's
// `.y_axis`, routed through labelle-core's canonical `toScreenY`. The
// code-level default is `.up` (today's flip) — `GfxRenderer` is the three-arg
// `.up` alias of `GfxRendererWith`, so existing games (whose generated config
// does not yet specify a y-axis) reproduce today's behavior exactly until the
// engine threads `.down` explicitly.

test "gfx#276: default-constructed GfxRenderer defaults to .up (reproduces today's flip)" {
    // The struct-level default MUST be `.up`. If this regresses to `.down`,
    // every existing game renders upside-down on the gfx bump.
    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    try testing.expectEqual(core.YAxis.up, Renderer.yAxis);
}

test "gfx#276: .up renderer flips a circle position exactly as today (screen_h - y)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32); // default .up

    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    const screen_h: f32 = 600;
    renderer.setScreenHeight(screen_h);

    const pos = core.Position{ .x = 100, .y = 200 };
    const entity = ecs.createEntity();
    ecs.addComponent(entity, pos);
    ecs.addComponent(entity, Renderer.Shape{
        .shape = .{ .circle = .{ .radius = 10 } },
        .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    });

    renderer.trackEntity(entity, .shape);
    renderer.sync(MockEcs, &ecs);
    renderer.render();

    try testing.expectEqual(@as(usize, 1), MockBackend.getCircleCallCount());
    const circle = MockBackend.getCircleCalls()[0];
    try testing.expectEqual(pos.x, circle.center_x);
    // .up flips: screen_y = screen_h - y = 600 - 200 = 400.
    try testing.expectEqual(screen_h - pos.y, circle.center_y);
}

test "gfx#276: .down renderer does NOT flip a circle position (identity)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    const Renderer = GfxRendererWith(MockBackend, DefaultLayers, u32, .down);
    try testing.expectEqual(core.YAxis.down, Renderer.yAxis);

    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);

    const pos = core.Position{ .x = 100, .y = 200 };
    const entity = ecs.createEntity();
    ecs.addComponent(entity, pos);
    ecs.addComponent(entity, Renderer.Shape{
        .shape = .{ .circle = .{ .radius = 10 } },
        .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    });

    renderer.trackEntity(entity, .shape);
    renderer.sync(MockEcs, &ecs);
    renderer.render();

    try testing.expectEqual(@as(usize, 1), MockBackend.getCircleCallCount());
    const circle = MockBackend.getCircleCalls()[0];
    try testing.expectEqual(pos.x, circle.center_x);
    // .down is identity: screen_y = y = 200, NOT flipped.
    try testing.expectEqual(pos.y, circle.center_y);
}

test "gfx#276: .down renderer leaves a line offset un-negated (no mirror)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    const Renderer = GfxRendererWith(MockBackend, DefaultLayers, u32, .down);

    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);

    const pos = core.Position{ .x = 100, .y = 200 };
    const end = core.Position{ .x = 30, .y = 40 };
    const entity = ecs.createEntity();
    ecs.addComponent(entity, pos);
    ecs.addComponent(entity, Renderer.Shape{
        .shape = .{ .line = .{ .end = end } },
        .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    });

    renderer.trackEntity(entity, .shape);
    renderer.sync(MockEcs, &ecs);
    renderer.render();

    const line = MockBackend.getLineCalls()[0];
    // Under .down both position and offset are identity (no flip).
    try testing.expectEqual(pos.y, line.start_y);
    // Endpoint = position + offset with NO negation: 200 + 40 = 240.
    try testing.expectEqual(pos.y + end.y, line.end_y);
}

// Q2 (load-bearing): the camera transform and the renderer flip route through
// the *same* core `toScreenY`, so a camera layer and a screen-space layer can
// never disagree about which way is +Y. Two properties pin this down:
//
//   1. `screenToWorld(worldToScreen(y)) == y` under each axis (the camera's
//      flip is a clean involution, exactly like the renderer's).
//   2. Switching axis from `.up` to `.down` changes the camera's vertical
//      mapping by *exactly* the core flip delta — the same delta the renderer
//      would apply — proving both consume the one transform.

test "gfx#276 Q2: camera screen<->world round-trips under .up" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();
    MockBackend.setScreenSize(800, 600);

    const Cam = gfx.CameraWith(MockBackend, .up);
    var cam = Cam.init();

    const logical_y: f32 = 200;
    const sc = cam.worldToScreen(0, logical_y);
    const back = cam.screenToWorld(sc.x, sc.y);
    try testing.expectEqual(logical_y, back.y);
}

test "gfx#276 Q2: camera screen<->world round-trips under .down" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();
    MockBackend.setScreenSize(800, 600);

    const Cam = gfx.CameraWith(MockBackend, .down);
    var cam = Cam.init();

    const logical_y: f32 = 200;
    const sc = cam.worldToScreen(0, logical_y);
    const back = cam.screenToWorld(sc.x, sc.y);
    try testing.expectEqual(logical_y, back.y);
}

test "gfx#276 Q2: .up camera worldToScreen reproduces today's exact value" {
    // The `.up` path must be byte-identical to pre-#276 behavior: both the
    // camera target and the world point are flipped with `screen_h - y`
    // (= `core.toScreenY(.up,...)`), so the camera path FP relies on is
    // unchanged. With an identity (x=0,y=0,zoom=1) camera on an 800x600 canvas:
    //   target.y = 600-0 = 600, offset = (400,300)
    //   world (0,200) flips to (0, 400)
    //   backend: y = (400 - 600)*1 + 300 = 100
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();
    MockBackend.setScreenSize(800, 600);

    const Cam = gfx.CameraWith(MockBackend, .up);
    var cam = Cam.init();
    const sc = cam.worldToScreen(0, 200);
    try testing.expectEqual(@as(f32, 100), sc.y);
}

// ── GfxRenderer ────────────────────────────────────────────

test "GfxRenderer satisfies RenderInterface" {
    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    _ = core.RenderInterface(Renderer);
}

test "GfxRenderer: track, sync, and render entities" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);

    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);

    const entity = ecs.createEntity();
    ecs.addComponent(entity, core.Position{ .x = 100, .y = 200 });
    ecs.addComponent(entity, Renderer.Sprite{ .sprite_name = "hero" });

    renderer.trackEntity(entity, .sprite);
    try testing.expect(renderer.hasEntity(entity));

    renderer.sync(MockEcs, &ecs);
    renderer.render();

    try testing.expect(MockBackend.getDrawCallCount() > 0);

    // Position should be Y-flipped: 600 - 200 = 400
    const calls = MockBackend.getDrawCalls();
    try testing.expectEqual(100.0, calls[0].dest.x);
    try testing.expectEqual(400.0, calls[0].dest.y);
}

test "GfxRenderer: untrack removes from rendering" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);

    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const entity = ecs.createEntity();
    ecs.addComponent(entity, core.Position{ .x = 50, .y = 50 });
    ecs.addComponent(entity, Renderer.Shape{
        .shape = .{ .rectangle = .{ .width = 20, .height = 20 } },
        .color = .{ .r = 255, .g = 0, .b = 0, .a = 255 },
    });

    renderer.trackEntity(entity, .shape);
    renderer.sync(MockEcs, &ecs);
    try testing.expect(renderer.hasEntity(entity));

    renderer.untrackEntity(entity);
    try testing.expect(!renderer.hasEntity(entity));
}

test "GfxRenderer: clear removes all tracked" {
    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    renderer.trackEntity(1, .sprite);
    renderer.trackEntity(2, .shape);
    try testing.expectEqual(2, renderer.trackedCount());

    renderer.clear();
    try testing.expectEqual(0, renderer.trackedCount());
}

test "GfxRenderer: screenToDesign is passthrough when backend has no hook" {
    // MockBackend doesn't define `screenToDesign`, so the renderer
    // returns the input coordinates unchanged. This is the path
    // every backend without a design/physical distinction takes
    // (sdl2, mock).
    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const out = renderer.screenToDesign(123.5, 456.25);
    try testing.expectEqual(@as(f32, 123.5), out.x);
    try testing.expectEqual(@as(f32, 456.25), out.y);
}

test "GfxRenderer: screenToDesign callable on a const renderer reference" {
    // Regression for the `*const Self` receiver — verifies the method
    // can be called through a const pointer the way game scripts will
    // when they hold an immutable handle.
    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const renderer_const: *const Renderer = &renderer;
    const out = renderer_const.screenToDesign(7.0, 8.0);
    try testing.expectEqual(@as(f32, 7.0), out.x);
    try testing.expectEqual(@as(f32, 8.0), out.y);
}

// ── designToPhysical (labelle-gfx#353) ──────────────────────────────
//
// Like the size accessors further down, only `FitBackend` can tell the
// forwarding branch from the passthrough: on `MockBackend` the two are
// the same function.

test "GfxRenderer: designToPhysical is passthrough when backend has no hook" {
    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const renderer_const: *const Renderer = &renderer;
    const out = renderer_const.designToPhysical(123.5, 456.25);
    try testing.expectEqual(@as(f32, 123.5), out.x);
    try testing.expectEqual(@as(f32, 456.25), out.y);
}

test "GfxRenderer: designToPhysical forwards to the backend's fit + letterbox" {
    // 1024x768 canvas in a 900x1200 portrait surface: fit = 900/1024,
    // so the canvas is 900x675 physical px with a 262.5 px letterbox
    // above and below (the same strip the size-accessor tests derive).
    const Renderer = GfxRenderer(FitBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    fitResetState(1024, 768, 900, 1200);

    // Canvas origin lands at the top of the letterbox, not at (0, 0):
    // a bare scale (no offset) would put it at the surface corner.
    try expectPtEq(.{ .x = 0, .y = 262.5 }, renderer.designToPhysical(0, 0));
    // Canvas centre is the surface centre.
    try expectPtEq(.{ .x = 450, .y = 600 }, renderer.designToPhysical(512, 384));
    // Far canvas corner stops a letterbox short of the surface bottom.
    try expectPtEq(.{ .x = 900, .y = 937.5 }, renderer.designToPhysical(1024, 768));
}

// ── GOLDEN REGRESSION: single-active-camera draw sequence (gfx#724 PR 1) ──
//
// The camera-layer-binding inversion (labelle-engine#723/#724 PR 1) flips the
// renderer from camera-outer to layer-outer. The load-bearing invariant: with a
// SINGLE active camera the emitted draw-call sequence and camera-pass count must
// stay byte-for-byte identical to the pre-inversion output. This golden pins the
// baseline BEFORE the rewrite and must remain green after it.
test "GOLDEN gfx#724: single active camera draw sequence (layer order + one camera pass)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);

    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);

    // One sprite per layer at a distinct x so draw order is observable:
    // background (screen, order -10), world (world, 0), ui (screen, 10).
    const bg = ecs.createEntity();
    ecs.addComponent(bg, core.Position{ .x = 11, .y = 0 });
    ecs.addComponent(bg, Renderer.Sprite{ .sprite_name = "bg", .layer = .background });

    const wld = ecs.createEntity();
    ecs.addComponent(wld, core.Position{ .x = 22, .y = 0 });
    ecs.addComponent(wld, Renderer.Sprite{ .sprite_name = "wld", .layer = .world });

    const ui = ecs.createEntity();
    ecs.addComponent(ui, core.Position{ .x = 33, .y = 0 });
    ecs.addComponent(ui, Renderer.Sprite{ .sprite_name = "ui", .layer = .ui });

    renderer.trackEntity(bg, .sprite);
    renderer.trackEntity(wld, .sprite);
    renderer.trackEntity(ui, .sprite);
    renderer.sync(MockEcs, &ecs);
    renderer.render();

    // Exactly one camera pass: the single active camera enters once for the
    // one world layer; the two screen layers draw pinned (no camera).
    try testing.expectEqual(@as(usize, 1), MockBackend.getCameraPasses().len);

    // Draw calls appear in sorted layer order: background, world, ui.
    const calls = MockBackend.getDrawCalls();
    try testing.expectEqual(@as(usize, 3), calls.len);
    try testing.expectEqual(@as(f32, 11), calls[0].dest.x);
    try testing.expectEqual(@as(f32, 22), calls[1].dest.x);
    try testing.expectEqual(@as(f32, 33), calls[2].dest.x);
}

// ── GfxRenderer multi-camera (regression: labelle-gfx#226) ──

test "GfxRenderer: getCamera targets the selected camera in split-screen" {
    // Before #226 getCamera always returned the primary camera, so
    // every high-level setter routed through it ignored the game's
    // camera selection. selectCamera(1) must redirect getCamera to
    // camera 1.
    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    renderer.getCameraManager().setupSplitScreen(.vertical_split);

    // Default selection is camera 0 (the primary).
    try testing.expectEqual(
        renderer.getCameraManager().getPrimaryCamera(),
        renderer.getCamera(),
    );

    // Selecting camera 1 redirects every setter routed through getCamera.
    renderer.selectCamera(1);
    renderer.getCamera().setPosition(640, 360);
    renderer.getCamera().setZoom(2.0);

    const mgr = renderer.getCameraManager();
    try testing.expectEqual(@as(f32, 640), mgr.getCamera(1).x);
    try testing.expectEqual(@as(f32, 360), mgr.getCamera(1).y);
    try testing.expectEqual(@as(f32, 2.0), mgr.getCamera(1).zoom);
    // Primary camera (0) is untouched — the setter no longer leaks.
    try testing.expectEqual(@as(f32, 0), mgr.getCamera(0).x);
    try testing.expectEqual(@as(f32, 1.0), mgr.getCamera(0).zoom);
}

test "GfxRenderer: getCamera falls back to primary when selection is inactive" {
    // Single-camera mode: only camera 0 is active. Selecting an
    // inactive camera must not silently drop setters onto an
    // off-screen camera — getCamera falls back to the primary.
    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    renderer.selectCamera(2); // camera 2 is not active in single mode
    try testing.expectEqual(
        renderer.getCameraManager().getPrimaryCamera(),
        renderer.getCamera(),
    );
}

test "GfxRenderer: render draws through every active camera" {
    // The core #226 bug: render() only ever entered the primary
    // camera, so split-screen cameras 1-3 were never rendered. Under the
    // camera-layer-binding model (gfx#724) the world layer renders through
    // every active camera carrying the layer's tag — so each active camera
    // tagged "main" produces exactly one beginMode2D pass for the one world
    // layer.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    // Single-camera baseline (slot 0 untagged → world falls back to slot 0).
    renderer.render();
    try testing.expectEqual(@as(usize, 1), MockBackend.getCameraPasses().len);

    // Vertical split — two active cameras tagged "main", two passes.
    MockBackend.resetMock();
    renderer.getCameraManager().setupSplitScreen(.vertical_split);
    renderer.getCameraManager().setTag(0, "main");
    renderer.getCameraManager().setTag(1, "main");
    renderer.render();
    try testing.expectEqual(@as(usize, 2), MockBackend.getCameraPasses().len);

    // Quadrant — four active cameras tagged "main", four passes.
    MockBackend.resetMock();
    renderer.getCameraManager().setupSplitScreen(.quadrant);
    renderer.getCameraManager().setTag(0, "main");
    renderer.getCameraManager().setTag(1, "main");
    renderer.getCameraManager().setTag(2, "main");
    renderer.getCameraManager().setTag(3, "main");
    renderer.render();
    try testing.expectEqual(@as(usize, 4), MockBackend.getCameraPasses().len);
}

test "GfxRenderer: setupSplitScreen panes draw the world without explicit tags (gfx#383)" {
    // Manual split-screen from before camera-bound layers: the game only
    // calls setupSplitScreen. Every pane must still render the world layer.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    renderer.getCameraManager().setupSplitScreen(.vertical_split);
    renderer.render();
    try testing.expectEqual(@as(usize, 2), MockBackend.getCameraPasses().len);

    MockBackend.resetMock();
    renderer.getCameraManager().setupSplitScreen(.quadrant);
    renderer.render();
    try testing.expectEqual(@as(usize, 4), MockBackend.getCameraPasses().len);
}

test "GfxRenderer: a resize does not re-tag a pane the game untagged (gfx#383)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const mgr = renderer.getCameraManager();
    mgr.setupSplitScreen(.vertical_split);
    try testing.expect(mgr.getCamera(1).hasTag("main"));
    mgr.getCamera(1).clearTag();
    mgr.onFramebufferResize();
    try testing.expect(mgr.isActive(1));
    try testing.expect(!mgr.getCamera(1).hasTag("main"));
}

test "GfxRenderer: setupSplitScreen keeps an explicit camera tag (gfx#383)" {
    // A slot the game tagged for another layer keeps its tag, so it does
    // not join the "main" world passes.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const mgr = renderer.getCameraManager();
    mgr.setTag(1, "minimap");
    mgr.setupSplitScreen(.vertical_split);
    try testing.expect(mgr.getCamera(0).hasTag("main"));
    try testing.expect(mgr.getCamera(1).hasTag("minimap"));
    renderer.render();
    try testing.expectEqual(@as(usize, 1), MockBackend.getCameraPasses().len);
}

test "GfxRenderer: each split-screen camera renders with its own transform" {
    // Per-camera follow/pan must actually reach rendering: position
    // camera 0 and camera 1 differently, then assert both targets
    // show up among the recorded camera passes.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    renderer.getCameraManager().setupSplitScreen(.vertical_split);
    renderer.getCameraManager().setTag(0, "main");
    renderer.getCameraManager().setTag(1, "main");

    renderer.selectCamera(0);
    renderer.getCamera().setPosition(100, 0);
    renderer.selectCamera(1);
    renderer.getCamera().setPosition(700, 0);

    renderer.render();

    const passes = MockBackend.getCameraPasses();
    try testing.expectEqual(@as(usize, 2), passes.len);
    // Camera.toBackend leaves `target.x` as the world x (only y is
    // flipped), so the two passes carry x=100 and x=700.
    var saw_100 = false;
    var saw_700 = false;
    for (passes) |p| {
        if (p.target_x == 100) saw_100 = true;
        if (p.target_x == 700) saw_700 = true;
    }
    try testing.expect(saw_100);
    try testing.expect(saw_700);
}

test "GfxRenderer: render scopes each camera to its screen viewport" {
    // MockBackend defines the optional setViewport hook, so split-
    // screen rendering must scope each camera's draws to its own
    // viewport rect.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    renderer.getCameraManager().setupSplitScreen(.vertical_split);
    renderer.getCameraManager().setTag(0, "main");
    renderer.getCameraManager().setTag(1, "main");
    renderer.render();

    // MockBackend is 800x600 → left half {0,0,400,600}, right half
    // {400,0,400,600}. The one world layer draws through cam0 then cam1,
    // each applying its own viewport before begin.
    const vps = MockBackend.getViewportCalls();
    try testing.expectEqual(@as(usize, 2), vps.len);
    try testing.expectEqual(@as(i32, 0), vps[0].x);
    try testing.expectEqual(@as(i32, 400), vps[0].width);
    try testing.expectEqual(@as(i32, 400), vps[1].x);
    try testing.expectEqual(@as(i32, 400), vps[1].width);
}

test "GfxRenderer: renderGizmoDraws draws into every active camera" {
    // Gizmo overlays were also primary-camera-only before #226.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    renderer.getCameraManager().setupSplitScreen(.vertical_split);

    const draws = [_]core.GizmoDraw{
        .{ .kind = .line, .x1 = 0, .y1 = 0, .x2 = 50, .y2 = 50, .space = .world },
    };
    renderer.renderGizmoDraws(&draws);

    // One beginMode2D pass per active camera (two for vertical split).
    try testing.expectEqual(@as(usize, 2), MockBackend.getCameraPasses().len);
    // The world-space line is drawn once per camera.
    try testing.expectEqual(@as(usize, 2), MockBackend.getLineCallCount());
}

test "GfxRenderer: a secondary full-window camera does not duplicate world gizmos" {
    // Camera-bound layers (gfx#303) make it normal for a scene to activate a
    // secondary FULL-WINDOW camera that is not a split-screen pane — e.g. a
    // parallax sky. Drawing the overlay once per ACTIVE camera painted it twice
    // over the same pixels, the ghost copy offset by the cameras' position delta
    // and tracking at the parallax rate instead of the main camera's.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const mgr = renderer.getCameraManager();
    mgr.getCamera(0).setPosition(100, 100); // the "main" world view
    // Active, but no `screen_viewport` and no split-screen layout — not a pane.
    mgr.setActive(1, true);
    mgr.getCamera(1).setPosition(512, 384);

    const draws = [_]core.GizmoDraw{
        .{ .kind = .line, .x1 = 0, .y1 = 0, .x2 = 50, .y2 = 50, .space = .world },
    };
    renderer.renderGizmoDraws(&draws);

    // Once, through the "main" camera — not once per active camera.
    try testing.expectEqual(@as(usize, 1), MockBackend.getCameraPasses().len);
    try testing.expectEqual(@as(usize, 1), MockBackend.getLineCallCount());
    // ...and it is slot 0's transform, not the parallax camera's.
    try testing.expectEqual(@as(f32, 100), MockBackend.getCameraPasses()[0].target_x);
}

test "GfxRenderer: a minimap does not take the overlay away from the main view" {
    // A minimap owns its own region, so it keeps the pass it has always had —
    // it cannot overpaint anything, and a pre-layer hook may well be drawing
    // world content into it. What must NOT happen is the full-window gameplay
    // view losing its overlay to the minimap.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const mgr = renderer.getCameraManager();
    mgr.getCamera(0).setPosition(100, 100); // full-window "main" view
    mgr.setActive(1, true);
    mgr.getCamera(1).setPosition(900, 900);
    mgr.getCamera(1).screen_viewport = .{ .x = 0, .y = 0, .width = 200, .height = 150 };

    const draws = [_]core.GizmoDraw{
        .{ .kind = .line, .x1 = 0, .y1 = 0, .x2 = 50, .y2 = 50, .space = .world },
    };
    renderer.renderGizmoDraws(&draws);

    // Both regions draw; crucially the main view is one of them.
    const passes = MockBackend.getCameraPasses();
    try testing.expectEqual(@as(usize, 2), passes.len);
    var saw_main = false;
    for (passes) |pass| {
        if (pass.target_x == 100) saw_main = true;
    }
    try testing.expect(saw_main);
}

test "GfxRenderer: split-screen skips a non-pane camera-bound camera" {
    // A split-screen scene may ALSO activate a camera for a camera-bound layer.
    // `current_layout` stays non-`.single`, but that extra camera is not a pane:
    // it has no `screen_viewport`, so drawing through it restores the full window
    // and repaints the whole overlay — the exact ghost this change removes.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const mgr = renderer.getCameraManager();
    mgr.setupSplitScreen(.vertical_split); // panes: slots 0 and 1
    mgr.setActive(2, true); // camera-bound layer's camera — full-window, no pane
    mgr.getCamera(2).setPosition(900, 900);

    const draws = [_]core.GizmoDraw{
        .{ .kind = .line, .x1 = 0, .y1 = 0, .x2 = 50, .y2 = 50, .space = .world },
    };
    renderer.renderGizmoDraws(&draws);

    // Two panes, not three active cameras.
    try testing.expectEqual(@as(usize, 2), MockBackend.getCameraPasses().len);
    try testing.expectEqual(@as(usize, 2), MockBackend.getLineCallCount());
}

test "GfxRenderer: world gizmos follow an explicitly bound world layer's camera" {
    // A `.world` layer bound to "hero" renders its entities through that camera,
    // so the overlay must go there too — not through the implicit "main"/slot 0,
    // which would annotate the entities from a different transform entirely.
    const HeroLayers = enum {
        hero_world,

        pub fn config(_: @This()) LayerConfig {
            return .{ .space = .world, .order = 0, .camera = "hero" };
        }
    };

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, HeroLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const mgr = renderer.getCameraManager();
    mgr.getCamera(0).setPosition(100, 100); // "main", carries no world layer
    mgr.setActive(1, true);
    mgr.setTag(1, "hero");
    mgr.getCamera(1).setPosition(555, 0);

    const draws = [_]core.GizmoDraw{
        .{ .kind = .line, .x1 = 0, .y1 = 0, .x2 = 50, .y2 = 50, .space = .world },
    };
    renderer.renderGizmoDraws(&draws);

    // Once, through "hero" — the camera the world layer actually renders through.
    try testing.expectEqual(@as(usize, 1), MockBackend.getCameraPasses().len);
    try testing.expectEqual(@as(f32, 555), MockBackend.getCameraPasses()[0].target_x);
}

test "GfxRenderer: two full-window world cameras get ONE overlay pass, not two" {
    // `GizmoDraw` carries no camera association — the list is global — so a
    // project with an implicit-"main" world layer AND a full-window world layer
    // bound to a secondary camera would replay the entire overlay through both
    // overlapping transforms: the duplicate, offset ghost all over again.
    // Lowest slot wins.
    const TwoWorldLayers = enum {
        main_world,
        sky_world,

        pub fn config(self: @This()) LayerConfig {
            return switch (self) {
                .main_world => .{ .space = .world, .order = 0 }, // implicit "main"
                .sky_world => .{ .space = .world, .order = -10, .camera = "sky" },
            };
        }
    };

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, TwoWorldLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const mgr = renderer.getCameraManager();
    mgr.getCamera(0).setPosition(100, 100); // "main", full-window
    mgr.setActive(1, true);
    mgr.setTag(1, "sky");
    mgr.getCamera(1).setPosition(900, 900); // ALSO full-window

    const draws = [_]core.GizmoDraw{
        .{ .kind = .line, .x1 = 0, .y1 = 0, .x2 = 50, .y2 = 50, .space = .world },
    };
    renderer.renderGizmoDraws(&draws);

    try testing.expectEqual(@as(usize, 1), MockBackend.getCameraPasses().len);
    try testing.expectEqual(@as(f32, 100), MockBackend.getCameraPasses()[0].target_x);
}

test "GfxRenderer: a world layer bound to a MISSING tag keeps slot 0 in the set" {
    // One world layer resolves ("hero"), another does not ("villain"). The layer
    // loop renders the unresolved one through slot 0, so the overlay has to be
    // on slot 0 as well — a global "something already drew" flag would skip it
    // and leave villain's entities annotated from hero's transform.
    //
    // Both cameras are full-window, so the one-full-window-pass rule keeps the
    // LOWEST slot: 0, the camera the unresolved layer actually renders through.
    const MixedLayers = enum {
        hero_world,
        villain_world,

        pub fn config(self: @This()) LayerConfig {
            return switch (self) {
                .hero_world => .{ .space = .world, .order = 0, .camera = "hero" },
                .villain_world => .{ .space = .world, .order = 10, .camera = "villain" },
            };
        }
    };

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, MixedLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const mgr = renderer.getCameraManager();
    mgr.getCamera(0).setPosition(100, 100); // slot 0 — the unresolved fallback
    mgr.setActive(1, true);
    mgr.setTag(1, "hero"); // "villain" is carried by nobody
    mgr.getCamera(1).setPosition(555, 0);

    const draws = [_]core.GizmoDraw{
        .{ .kind = .line, .x1 = 0, .y1 = 0, .x2 = 50, .y2 = 50, .space = .world },
    };
    renderer.renderGizmoDraws(&draws);

    try testing.expectEqual(@as(usize, 1), MockBackend.getCameraPasses().len);
    try testing.expectEqual(@as(f32, 100), MockBackend.getCameraPasses()[0].target_x);
}

test "GfxRenderer: split-screen plus a minimap draws each distinct region once" {
    // Panes and a minimap all own disjoint regions, so each draws exactly once
    // and none can overpaint another. The regression guarded here is that the
    // count stays one-per-region and never gains a full-window pass on top.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const mgr = renderer.getCameraManager();
    mgr.setupSplitScreen(.vertical_split); // panes: slots 0 and 1
    mgr.setActive(2, true);
    mgr.getCamera(2).screen_viewport = .{ .x = 0, .y = 0, .width = 160, .height = 120 };

    const draws = [_]core.GizmoDraw{
        .{ .kind = .line, .x1 = 0, .y1 = 0, .x2 = 50, .y2 = 50, .space = .world },
    };
    renderer.renderGizmoDraws(&draws);

    try testing.expectEqual(@as(usize, 3), MockBackend.getCameraPasses().len);
    try testing.expectEqual(@as(usize, 3), MockBackend.getLineCallCount());
}

test "GfxRenderer: split-screen keeps a minimap that a world layer is bound to" {
    // A minimap bound to a `.world` layer HAS world content rendered through it
    // by the layer loop, so it needs the overlay — even in split-screen, where
    // the pane set alone would exclude it and its annotations would vanish.
    // Its own viewport means it can never overpaint the panes.
    const MiniLayers = enum {
        main_world,
        map_world,

        pub fn config(self: @This()) LayerConfig {
            return switch (self) {
                .main_world => .{ .space = .world, .order = 0 }, // implicit "main"
                .map_world => .{ .space = .world, .order = 5, .camera = "minimap" },
            };
        }
    };

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, MiniLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const mgr = renderer.getCameraManager();
    mgr.setupSplitScreen(.vertical_split); // panes: slots 0 and 1
    mgr.setActive(2, true);
    mgr.setTag(2, "minimap");
    mgr.getCamera(2).screen_viewport = .{ .x = 0, .y = 0, .width = 160, .height = 120 };

    const draws = [_]core.GizmoDraw{
        .{ .kind = .line, .x1 = 0, .y1 = 0, .x2 = 50, .y2 = 50, .space = .world },
    };
    renderer.renderGizmoDraws(&draws);

    // Two panes + the world-bound minimap. All three occupy distinct regions.
    try testing.expectEqual(@as(usize, 3), MockBackend.getCameraPasses().len);
    try testing.expectEqual(@as(usize, 3), MockBackend.getLineCallCount());
}

test "GfxRenderer: split-screen still excludes a full-window camera-bound camera" {
    // The companion to the test above: a non-pane camera bound to a `.world`
    // layer but FULL-WINDOW must stay excluded under split-screen. It would
    // repaint the overlay across both panes — the original ghost.
    const SkyLayers = enum {
        main_world,
        sky_world,

        pub fn config(self: @This()) LayerConfig {
            return switch (self) {
                .main_world => .{ .space = .world, .order = 0 },
                .sky_world => .{ .space = .world, .order = -5, .camera = "sky" },
            };
        }
    };

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, SkyLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const mgr = renderer.getCameraManager();
    mgr.setupSplitScreen(.vertical_split);
    mgr.setActive(2, true);
    mgr.setTag(2, "sky"); // world-bound, but no viewport → full-window
    mgr.getCamera(2).setPosition(900, 900);

    const draws = [_]core.GizmoDraw{
        .{ .kind = .line, .x1 = 0, .y1 = 0, .x2 = 50, .y2 = 50, .space = .world },
    };
    renderer.renderGizmoDraws(&draws);

    try testing.expectEqual(@as(usize, 2), MockBackend.getCameraPasses().len);
}

test "GfxRenderer: the slot-0 world fallback is found by slot, not by tag" {
    // `setTag(0, ...)` is public, and the layer loop's unresolved-binding
    // fallback is literally `getCamera(0)` — by INDEX. A scene that retags slot
    // 0 therefore still has its world rendered there, so identifying the
    // fallback camera by `hasTag("main")` would reject it and drop the overlay
    // entirely.
    const GhostLayers = enum {
        ghost_world,

        pub fn config(_: @This()) LayerConfig {
            // Bound to a tag no active camera carries -> layer loop uses slot 0.
            return .{ .space = .world, .order = 0, .camera = "ghost" };
        }
    };

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, GhostLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const mgr = renderer.getCameraManager();
    mgr.setTag(0, "hero"); // slot 0 is no longer tagged "main"
    mgr.getCamera(0).setPosition(100, 100);

    const draws = [_]core.GizmoDraw{
        .{ .kind = .line, .x1 = 0, .y1 = 0, .x2 = 50, .y2 = 50, .space = .world },
    };
    renderer.renderGizmoDraws(&draws);

    // Still drawn, through slot 0 — where the layer loop puts the world.
    try testing.expectEqual(@as(usize, 1), MockBackend.getCameraPasses().len);
    try testing.expectEqual(@as(f32, 100), MockBackend.getCameraPasses()[0].target_x);
}

test "GfxRenderer: world gizmos ignore selectCamera and follow the 'main' binding" {
    // `selectCamera` only chooses the target of high-level setters — a game may
    // point it at a secondary camera purely to configure that camera. It does
    // not designate the view the world renders through, so the overlay must not
    // follow it.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const mgr = renderer.getCameraManager();
    mgr.getCamera(0).setPosition(100, 100); // the "main" world view
    mgr.setActive(1, true);
    mgr.getCamera(1).setPosition(900, 900); // full-window secondary (parallax)
    mgr.selectCamera(1); // configure it — NOT a statement about what renders

    const draws = [_]core.GizmoDraw{
        .{ .kind = .line, .x1 = 0, .y1 = 0, .x2 = 50, .y2 = 50, .space = .world },
    };
    renderer.renderGizmoDraws(&draws);

    try testing.expectEqual(@as(usize, 1), MockBackend.getCameraPasses().len);
    try testing.expectEqual(@as(f32, 100), MockBackend.getCameraPasses()[0].target_x);
}

// ── Components ─────────────────────────────────────────────

test "SpriteComponent.toVisual produces correct SpriteVisual" {
    const SpriteComp = SpriteComponent(DefaultLayers);
    const sprite = SpriteComp{
        .sprite_name = "hero",
        .scale_x = 2.0,
        .z_index = 5,
        .visible = true,
    };
    const visual = sprite.toVisual();
    try testing.expectEqualStrings("hero", visual.sprite_name);
    try testing.expectEqual(2.0, visual.scale_x);
    try testing.expectEqual(5, visual.z_index);
    try testing.expect(visual.visible);
}

test "TextComponent.font defaults to .invalid and toVisual carries it through" {
    // The game-facing TextComponent is what labelle-engine's `Game.setTextFont`
    // (engine v2.15.0, engine#845) writes. That mixin gates on
    // `@hasField(Text, "font")`, so without this field the whole engine API
    // compiled down to `return;` — a silent no-op for every game (gfx#348).
    const TextComp = gfx.TextComponent(DefaultLayers);

    // The field exists at all — this is the exact predicate the engine gates on.
    try testing.expect(@hasField(TextComp, "font"));

    // Default: `.invalid` == "use the backend's built-in font", byte-identical
    // to the pre-#348 behaviour.
    const plain = (TextComp{ .text = "plain" }).toVisual();
    try testing.expectEqual(gfx.FontId.invalid, plain.font);

    // A font set on the component reaches the render-side TextVisual intact.
    const custom = gfx.FontId.from(7);
    const styled = (TextComp{ .text = "styled", .font = custom }).toVisual();
    try testing.expectEqual(custom, styled.font);
    try testing.expectEqualStrings("styled", styled.text);
}

test "TextComponent: a set font survives createText into the retained engine" {
    // One step further than `toVisual`: the renderer stores the visual in the
    // retained engine's text table, so the font must still be there when the
    // draw pass reads the entry back.
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    const TextComp = gfx.TextComponent(DefaultLayers);
    const Position = gfx.Position;

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    const custom = gfx.FontId.from(3);
    engine.createText(
        EntityId.from(1),
        (TextComp{ .text = "hello", .font = custom }).toVisual(),
        Position{ .x = 10, .y = 20 },
    );
    try testing.expectEqual(custom, engine.texts.get(1).?.visual.font);

    // And an update replaces it rather than dropping back to `.invalid`.
    engine.updateText(EntityId.from(1), (TextComp{ .text = "hello", .font = gfx.FontId.from(4) }).toVisual());
    try testing.expectEqual(gfx.FontId.from(4), engine.texts.get(1).?.visual.font);
}

// ── Effects ────────────────────────────────────────────────

test "Fade: fades from 1 to 0" {
    var fade = gfx.Fade.fadeOut(2.0, true);
    try testing.expectEqual(1.0, fade.alpha);

    fade.update(0.25);
    try testing.expect(fade.alpha < 1.0);
    try testing.expect(fade.alpha > 0.0);

    // After enough time, should reach 0
    fade.update(10.0);
    try testing.expectEqual(0.0, fade.alpha);
    try testing.expect(fade.isComplete());
    try testing.expect(fade.shouldRemove());
}

test "TintPulse: expires after duration" {
    // Renamed from `Flash` (labelle-gfx#305, RFC §5).
    var pulse = gfx.TintPulse.damage(.{ .r = 200, .g = 50, .b = 50, .a = 255 });
    try testing.expect(!pulse.isComplete());
    try testing.expectEqual(255, pulse.getDisplayColor().r); // White pulse

    pulse.update(0.2);
    try testing.expect(pulse.isComplete());
    try testing.expectEqual(200, pulse.getDisplayColor().r); // Original color

    // The old `Flash` name is gone (pre-release rename, no migrator).
    try testing.expect(!@hasDecl(gfx, "Flash"));
    try testing.expect(@hasDecl(gfx, "TintPulse"));
}

test "TemporalFade: alpha varies by hour" {
    const tf = gfx.TemporalFade{};
    try testing.expectEqual(1.0, tf.calculateAlpha(12.0)); // Noon
    try testing.expectEqual(1.0, tf.calculateAlpha(18.0)); // Start of fade
    try testing.expect(tf.calculateAlpha(20.0) < 1.0); // Mid-fade
    try testing.expectEqual(0.3, tf.calculateAlpha(22.0)); // Fully faded
}

// ── Camera ─────────────────────────────────────────────────

test "Camera: viewport calculation" {
    const Cam = gfx.Camera(MockBackend);
    var cam = Cam.init();
    cam.x = 400;
    cam.y = 300;

    const vp = cam.getViewport();
    // MockBackend defaults to 800x600
    try testing.expectEqual(0.0, vp.x); // 400 - 400
    try testing.expectEqual(0.0, vp.y); // 300 - 300
    try testing.expectEqual(800.0, vp.width);
    try testing.expectEqual(600.0, vp.height);
}

test "Camera: zoom affects viewport size" {
    const Cam = gfx.Camera(MockBackend);
    var cam = Cam.init();
    cam.x = 400;
    cam.y = 300;
    cam.setZoom(2.0);

    const vp = cam.getViewport();
    // At zoom 2, viewport is half the screen size (800/2=400, 600/2=300)
    try testing.expect(std.math.approxEqAbs(f32, 400.0, vp.width, 0.1));
    try testing.expect(std.math.approxEqAbs(f32, 300.0, vp.height, 0.1));
}

test "Camera: bounds clamping" {
    const Cam = gfx.Camera(MockBackend);
    var cam = Cam.init();
    cam.setBounds(0, 0, 800, 600);

    // Try to move beyond bounds
    cam.setPosition(-100, -100);
    // Should be clamped to min_x + half_viewport_w
    try testing.expect(cam.x >= 0);
    try testing.expect(cam.y >= 0);
}

test "ViewportRect: overlap detection" {
    const vp = gfx.ViewportRect{ .x = 100, .y = 100, .width = 200, .height = 200 };

    // Overlapping rect
    try testing.expect(vp.overlapsRect(150, 150, 50, 50));
    // Non-overlapping rect
    try testing.expect(!vp.overlapsRect(400, 400, 50, 50));
    // Edge-touching rect
    try testing.expect(!vp.overlapsRect(300, 300, 50, 50));
    // Point inside
    try testing.expect(vp.containsPoint(200, 200));
    // Point outside
    try testing.expect(!vp.containsPoint(50, 50));
}

test "CameraManager: split screen setup" {
    const Mgr = gfx.CameraManager(MockBackend);
    var mgr = Mgr.init();

    mgr.setupSplitScreen(.vertical_split);
    try testing.expectEqual(2, mgr.activeCount());
    try testing.expect(mgr.isActive(0));
    try testing.expect(mgr.isActive(1));
    try testing.expect(!mgr.isActive(2));

    // Iterate active cameras
    var it = mgr.activeIterator();
    var count: u32 = 0;
    while (it.next()) |_| count += 1;
    try testing.expectEqual(2, count);
}

// ── Spatial Grid ───────────────────────────────────────────

test "SpatialGrid: insert and query" {
    const Grid = gfx.SpatialGrid(u32);
    var grid = Grid.init(testing.allocator, 256.0);
    defer grid.deinit();

    try grid.insert(1, .{ .x = 100, .y = 100, .w = 50, .h = 50 });
    try grid.insert(2, .{ .x = 600, .y = 600, .w = 50, .h = 50 });

    // Query near entity 1 only (cell 0,0)
    var result = try grid.query(.{ .x = 50, .y = 50, .w = 100, .h = 100 }, testing.allocator);
    defer result.deinit(testing.allocator);

    try testing.expectEqual(1, result.items.len);
    try testing.expectEqual(1, result.items[0]);
}

test "SpatialGrid: remove entity" {
    const Grid = gfx.SpatialGrid(u32);
    var grid = Grid.init(testing.allocator, 256.0);
    defer grid.deinit();

    try grid.insert(1, .{ .x = 100, .y = 100, .w = 50, .h = 50 });
    grid.remove(1, .{ .x = 100, .y = 100, .w = 50, .h = 50 });

    var result = try grid.query(.{ .x = 50, .y = 50, .w = 100, .h = 100 }, testing.allocator);
    defer result.deinit(testing.allocator);

    try testing.expectEqual(0, result.items.len);
}

// ── Tilemap ────────────────────────────────────────────────

test "TileFlags constants" {
    try testing.expect(gfx.TileFlags.FLIPPED_HORIZONTALLY == 0x80000000);
    try testing.expect(gfx.TileFlags.FLIPPED_VERTICALLY == 0x40000000);
    try testing.expect(gfx.TileFlags.FLIPPED_DIAGONALLY == 0x20000000);
}

test "Tileset getTileRect" {
    const tileset = gfx.Tileset{
        .firstgid = 1,
        .name = "test",
        .tile_width = 16,
        .tile_height = 16,
        .columns = 10,
        .tile_count = 100,
        .image_source = "test.png",
        .image_width = 160,
        .image_height = 160,
    };

    const rect0 = tileset.getTileRect(0);
    try testing.expect(rect0.x == 0 and rect0.y == 0);
    try testing.expect(rect0.width == 16 and rect0.height == 16);

    const rect1 = tileset.getTileRect(1);
    try testing.expect(rect1.x == 16 and rect1.y == 0);

    const rect10 = tileset.getTileRect(10);
    try testing.expect(rect10.x == 0 and rect10.y == 16);
}

test "Tileset getTileRect on a collection-of-images tileset (columns=0)" {
    // labelle-gfx#339: `columns = 0` used to divide by zero on the first
    // draw. A collection tileset now answers from its per-tile images
    // (labelle-gfx#343) — and a tile it defines no image for still yields
    // an empty rect, which the draw pass skips.
    const images = [_]gfx.TileImage{
        .{ .local_id = 0, .source = "bush.png", .width = 16, .height = 16 },
        .{ .local_id = 1, .source = "tall.png", .width = 32, .height = 48 },
    };
    const tileset = gfx.Tileset{
        .firstgid = 1,
        .name = "props",
        .tile_width = 16,
        .tile_height = 16,
        .columns = 0,
        .tile_count = 4,
        .image_source = "",
        .image_width = 0,
        .image_height = 0,
        .tile_images = &images,
    };

    // Each tile's own image, at its own size — they need not match.
    const first = tileset.getTileRect(0);
    try testing.expect(first.x == 0 and first.y == 0);
    try testing.expect(first.width == 16 and first.height == 16);

    const second = tileset.getTileRect(1);
    try testing.expect(second.width == 32 and second.height == 48);

    // No `<image>` for tile 3: nothing names its pixels.
    const rect = tileset.getTileRect(3);
    try testing.expect(rect.x == 0 and rect.y == 0);
    try testing.expect(rect.width == 0 and rect.height == 0);
}

test "TileLayer getTile" {
    const data = [_]u32{ 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    const layer = gfx.TileLayer{
        .name = "test",
        .width = 3,
        .height = 3,
        .data = @constCast(&data),
    };

    try testing.expect(layer.getTile(0, 0) == 1);
    try testing.expect(layer.getTile(2, 0) == 3);
    try testing.expect(layer.getTile(0, 1) == 4);
    try testing.expect(layer.getTile(2, 2) == 9);
    try testing.expect(layer.getTile(5, 5) == 0);
}

test "TileMap loadFromMemory parses basic TMX" {
    const tmx_content =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<map version="1.10" orientation="orthogonal" width="3" height="2" tilewidth="16" tileheight="16">
        \\ <tileset firstgid="1" name="ground" tilewidth="16" tileheight="16" tilecount="4" columns="2">
        \\  <image source="ground.png" width="32" height="32"/>
        \\ </tileset>
        \\ <layer name="bg" width="3" height="2">
        \\  <data encoding="csv">
        \\1,2,3,
        \\4,1,2
        \\</data>
        \\ </layer>
        \\ <objectgroup name="entities">
        \\  <object id="1" name="spawn" type="player" x="32" y="48"/>
        \\ </objectgroup>
        \\</map>
    ;

    var map = try gfx.TileMap.loadFromMemory(testing.allocator, tmx_content);
    defer map.deinit();

    try testing.expectEqual(@as(u32, 3), map.width);
    try testing.expectEqual(@as(u32, 2), map.height);
    try testing.expectEqual(@as(u32, 16), map.tile_width);
    try testing.expectEqual(@as(u32, 16), map.tile_height);
    try testing.expect(map.orientation == .orthogonal);

    try testing.expectEqual(@as(usize, 1), map.tilesets.len);
    try testing.expect(std.mem.eql(u8, map.tilesets[0].name, "ground"));

    try testing.expectEqual(@as(usize, 1), map.tile_layers.len);
    const bg = map.getLayer("bg").?;
    try testing.expectEqual(@as(u32, 1), bg.getTile(0, 0));
    try testing.expectEqual(@as(u32, 3), bg.getTile(2, 0));
    try testing.expectEqual(@as(u32, 2), bg.getTile(2, 1));

    try testing.expectEqual(@as(usize, 1), map.object_layers.len);
    const entities = map.getObjectLayer("entities").?;
    try testing.expectEqual(@as(usize, 1), entities.objects.len);
    try testing.expect(std.mem.eql(u8, entities.objects[0].name, "spawn"));
    try testing.expectEqual(@as(f32, 32), entities.objects[0].x);
}

// ── Tilemap draw pass (T2 Phase 1) ─────────────────────────

test "TileMap: rejects base64 data and unresolvable external tilesets through the gfx re-export" {
    const base64_tmx =
        \\<map width="2" height="2" tilewidth="16" tileheight="16">
        \\ <layer name="l" width="2" height="2">
        \\  <data encoding="base64">AQAAAAIAAAADAAAABAAAAA==</data>
        \\ </layer>
        \\</map>
    ;
    try testing.expectError(
        error.UnsupportedEncoding,
        gfx.TileMap.loadFromMemory(testing.allocator, base64_tmx),
    );

    const external_tmx =
        \\<map width="1" height="1" tilewidth="16" tileheight="16">
        \\ <tileset firstgid="1" source="external.tsx"/>
        \\ <layer name="l" width="1" height="1"><data encoding="csv">1</data></layer>
        \\</map>
    ;
    try testing.expectError(
        error.ExternalTilesetUnsupported,
        gfx.TileMap.loadFromMemory(testing.allocator, external_tmx),
    );
}

// labelle-gfx#335: the same map loads once the caller supplies the `.tsx`
// bytes — the embedded-asset route, driven entirely through the gfx
// re-exports (`TileMapLoadOptions` / `TilesetSourceResolver`).
const external_tsx_bytes =
    \\<tileset name="shared" tilewidth="16" tileheight="16" tilecount="4" columns="2">
    \\ <image source="shared.png" width="32" height="32"/>
    \\</tileset>
;

fn externalTsxBytes(_: ?*anyopaque, source: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, source, "external.tsx")) return external_tsx_bytes;
    return null;
}

test "TileMap: resolves an external .tsx from caller-supplied bytes through the gfx re-export" {
    const external_tmx =
        \\<map width="1" height="1" tilewidth="16" tileheight="16">
        \\ <tileset firstgid="9" source="external.tsx"/>
        \\ <layer name="l" width="1" height="1"><data encoding="csv">9</data></layer>
        \\</map>
    ;

    const options: gfx.TileMapLoadOptions = .{
        .tsx_resolver = gfx.TilesetSourceResolver{ .resolveFn = externalTsxBytes },
    };
    var map = try gfx.TileMap.loadFromMemoryWithOptions(testing.allocator, external_tmx, "", options);
    defer map.deinit();

    try testing.expectEqual(@as(usize, 1), map.tilesets.len);
    try testing.expectEqualStrings("shared", map.tilesets[0].name);
    // firstgid comes from the referencing element in the .tmx.
    try testing.expectEqual(@as(u32, 9), map.tilesets[0].firstgid);
    try testing.expectEqual(@as(u32, 0), map.getLocalTileId(9).?);
}

// The load-bearing T2 Phase 1 integration: the tilemap draw pass runs on
// the SAME backend type as the retained engine
// (`RetainedEngineWith(...).TileMapRenderer` is bound to
// `RetainedEngineWith(...).BackendType`), with tileset textures supplied
// through the resolver seam (no filesystem), and issues camera-offset,
// culled draw calls the engine can order post-sprite.
test "TileMap: draw pass renders through the retained engine's backend with resolver-supplied textures" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    const TmRenderer = Engine.TileMapRenderer;

    const tmx_content =
        \\<map width="2" height="1" tilewidth="16" tileheight="16">
        \\ <tileset firstgid="1" name="ground" tilewidth="16" tileheight="16" tilecount="4" columns="2">
        \\  <image source="ground.png" width="32" height="32"/>
        \\ </tileset>
        \\ <layer name="bg" width="2" height="1">
        \\  <data encoding="csv">1,2</data>
        \\ </layer>
        \\</map>
    ;
    var map = try gfx.TileMap.loadFromMemoryWithBasePath(testing.allocator, tmx_content, "");
    defer map.deinit();

    const CatalogResolver = struct {
        fn resolve(_: ?*anyopaque, _: usize, _: *const gfx.Tileset) ?MockBackend.Texture {
            return .{ .id = 42, .width = 32, .height = 32 };
        }
    };

    var tm_renderer = try TmRenderer.initWithOptions(testing.allocator, &map, .{
        .resolver = .{ .resolveFn = CatalogResolver.resolve },
        .load_unresolved_from_filesystem = false,
    });
    defer tm_renderer.deinit();

    // Engine-orchestrated ordering: entity render first, tilemap pass after.
    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();
    engine.render();
    const sprite_calls = MockBackend.getDrawCallCount();

    tm_renderer.drawAllLayers(0, 0, .{});

    try testing.expectEqual(sprite_calls + 2, MockBackend.getDrawCallCount());
    const calls = MockBackend.getDrawCalls();
    try testing.expectEqual(@as(u32, 42), calls[calls.len - 1].texture_id);
}

// ── Spatial viewport culling (#208) ────────────────────────
//
// The retained engine indexes every world-space entity in a uniform
// spatial grid. `setCullViewport` switches `render` onto the grid fast
// path: only entities overlapping the viewport are drawn. These tests
// pin the new path's draw set against the original linear behaviour.

const CullEngine = RetainedEngineWith(MockBackend, DefaultLayers);

// Linear reference: which visible sprites have their (default 64x64)
// AABB overlapping `vp`, computed without the spatial grid. Used to
// assert the spatial fast path draws exactly the same set.
fn linearVisibleSpriteCount(
    engine: *CullEngine,
    vp: gfx.retained_engine_mod.CullRect,
) usize {
    var count: usize = 0;
    var it = engine.sprites.iterator();
    while (it.next()) |e| {
        const s = e.value_ptr.visual;
        if (!s.visible) continue;
        const p = e.value_ptr.position;
        const r = gfx.retained_engine_mod.CullRect{
            .x = p.x - 32,
            .y = p.y - 32,
            .w = 64,
            .h = 64,
        };
        if (r.overlaps(vp)) count += 1;
    }
    return count;
}

test "culling: only entities inside the viewport are drawn" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = CullEngine.init(testing.allocator, .{});
    defer engine.deinit();

    // Two sprites near the origin, one far away.
    engine.createSprite(EntityId.from(1), .{ .sprite_name = "near1" }, .{ .x = 100, .y = 100 });
    engine.createSprite(EntityId.from(2), .{ .sprite_name = "near2" }, .{ .x = 200, .y = 150 });
    engine.createSprite(EntityId.from(3), .{ .sprite_name = "far" }, .{ .x = 9000, .y = 9000 });

    engine.setCullViewport(.{ .x = 0, .y = 0, .w = 400, .h = 400 });
    engine.render();

    // Only the two near sprites should produce draw calls.
    try testing.expectEqual(@as(usize, 2), MockBackend.getDrawCallCount());
}

test "culling: disabled viewport renders every entity (no behaviour change)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = CullEngine.init(testing.allocator, .{});
    defer engine.deinit();

    engine.createSprite(EntityId.from(1), .{ .sprite_name = "a" }, .{ .x = 100, .y = 100 });
    engine.createSprite(EntityId.from(2), .{ .sprite_name = "b" }, .{ .x = 9000, .y = 9000 });

    // No cull viewport set -> linear path -> both drawn.
    engine.render();
    try testing.expectEqual(@as(usize, 2), MockBackend.getDrawCallCount());
}

test "culling: moved entity is re-indexed and culled at its new position" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = CullEngine.init(testing.allocator, .{});
    defer engine.deinit();

    engine.createSprite(EntityId.from(1), .{ .sprite_name = "mover" }, .{ .x = 100, .y = 100 });
    engine.setCullViewport(.{ .x = 0, .y = 0, .w = 400, .h = 400 });

    engine.render();
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());

    // Move it far outside the viewport.
    engine.updatePosition(EntityId.from(1), .{ .x = 9000, .y = 9000 });
    MockBackend.resetMock();
    engine.render();
    try testing.expectEqual(@as(usize, 0), MockBackend.getDrawCallCount());

    // Move it back inside.
    engine.updatePosition(EntityId.from(1), .{ .x = 150, .y = 150 });
    MockBackend.resetMock();
    engine.render();
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());
}

test "culling: removed entity drops out of the spatial grid" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = CullEngine.init(testing.allocator, .{});
    defer engine.deinit();

    engine.createSprite(EntityId.from(1), .{ .sprite_name = "a" }, .{ .x = 100, .y = 100 });
    engine.createSprite(EntityId.from(2), .{ .sprite_name = "b" }, .{ .x = 150, .y = 150 });
    engine.setCullViewport(.{ .x = 0, .y = 0, .w = 400, .h = 400 });

    engine.removeSprite(EntityId.from(1));
    engine.render();
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());
}

test "culling: screen-space layers are never culled" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = CullEngine.init(testing.allocator, .{});
    defer engine.deinit();

    // `ui` is a screen-space layer — pinned, always visible even with a
    // far-away position and a tight cull viewport.
    engine.createSprite(EntityId.from(1), .{ .sprite_name = "hud", .layer = .ui }, .{ .x = 9000, .y = 9000 });
    engine.setCullViewport(.{ .x = 0, .y = 0, .w = 100, .h = 100 });

    engine.render();
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());
}

test "culling: spatial grid result matches linear scan (large randomized world)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = CullEngine.init(testing.allocator, .{});
    defer engine.deinit();

    // 5000x5000 world, 4000 sprites — the issue's benchmark scenario.
    var prng = std.Random.DefaultPrng.init(0x208208208);
    const rng = prng.random();
    const N: u32 = 4000;
    var i: u32 = 0;
    while (i < N) : (i += 1) {
        const x = rng.float(f32) * 5000.0;
        const y = rng.float(f32) * 5000.0;
        engine.createSprite(EntityId.from(i + 1), .{ .sprite_name = "s" }, .{ .x = x, .y = y });
    }

    // Probe several viewports; the spatial path must draw exactly the
    // same set as a brute-force linear scan.
    const viewports = [_]gfx.retained_engine_mod.CullRect{
        .{ .x = 0, .y = 0, .w = 1920, .h = 1080 },
        .{ .x = 2000, .y = 2000, .w = 1920, .h = 1080 },
        .{ .x = 4500, .y = 4500, .w = 1920, .h = 1080 }, // partly off-world
        .{ .x = -500, .y = -500, .w = 600, .h = 600 }, // corner
    };

    for (viewports) |vp| {
        const expected = linearVisibleSpriteCount(&engine, vp);

        MockBackend.resetMock();
        engine.setCullViewport(vp);
        engine.render();
        try testing.expectEqual(expected, MockBackend.getDrawCallCount());

        // Sanity: the grid query must genuinely narrow the field —
        // otherwise the "acceleration" is just the linear scan.
        try testing.expect(expected < N);
    }
}

test "culling: benchmark — spatial path slashes per-frame culling work" {
    // Issue #208 benchmark scenario: 10,000 sprites in a 5000x5000
    // world, a ~1080p viewport covering roughly 1% of them.
    //
    // Zig 0.16 dropped `std.time.Timer`, and wall-clock asserts are
    // flaky in CI anyway, so this measures the *deterministic* quantity
    // the optimisation actually changes: the number of entities the
    // renderer's cull loop has to consider per frame.
    //
    //   Linear path:  considers all 10,000 entities every frame.
    //   Spatial path: considers only the grid-query candidates — the
    //                 cells the viewport touches — a small constant.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = CullEngine.init(testing.allocator, .{});
    defer engine.deinit();

    var prng = std.Random.DefaultPrng.init(0xBEEF208);
    const rng = prng.random();
    const N: u32 = 10_000;
    var i: u32 = 0;
    while (i < N) : (i += 1) {
        const x = rng.float(f32) * 5000.0;
        const y = rng.float(f32) * 5000.0;
        engine.createSprite(EntityId.from(i + 1), .{ .sprite_name = "s" }, .{ .x = x, .y = y });
    }

    const viewport = gfx.retained_engine_mod.CullRect{ .x = 2000, .y = 2000, .w = 1920, .h = 1080 };

    // Linear path: every entity is a cull candidate.
    const linear_candidates: usize = N;
    engine.clearCullViewport();
    engine.render();
    const linear_draws = MockBackend.getDrawCallCount();

    // Spatial path: the grid query narrows candidates to the viewport.
    var query = try engine.grid.query(viewport, testing.allocator);
    const spatial_candidates = query.items.len;
    query.deinit(testing.allocator);

    MockBackend.resetMock();
    engine.setCullViewport(viewport);
    engine.render();
    const spatial_draws = MockBackend.getDrawCallCount();

    const speedup = @as(f64, @floatFromInt(linear_candidates)) /
        @as(f64, @floatFromInt(@max(spatial_candidates, 1)));
    std.debug.print(
        "\n[#208 culling bench] {d} sprites, 1080p viewport:" ++
            " cull candidates linear={d} spatial={d} ({d:.1}x fewer);" ++
            " draws linear={d} spatial={d}\n",
        .{ N, linear_candidates, spatial_candidates, speedup, linear_draws, spatial_draws },
    );

    // Spatial culling must draw the same kind of result but examine an
    // order of magnitude fewer candidates, and emit fewer draw calls.
    try testing.expect(spatial_candidates > 0);
    try testing.expect(spatial_draws > 0);
    try testing.expect(spatial_draws < linear_draws);
    // The viewport covers a small slice of the world; the grid query
    // (cells the viewport touches) must cut the candidate count several
    // fold. Measured ~6.5x on this scenario — assert a conservative 4x.
    try testing.expect(spatial_candidates * 4 < linear_candidates);
}

test "culling: entity with both a world and a screen visual keeps its world draw" {
    // Regression for the mixed-layer bug: a single entity id may carry
    // a world-space sprite *and* a screen-space text. A previous
    // `reindexEntity` marked the whole id non-cullable whenever any of
    // its visuals was screen-space, which kept the id out of the grid
    // entirely — so its world-space sprite silently vanished under
    // culling. Both visuals must draw.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = CullEngine.init(testing.allocator, .{});
    defer engine.deinit();

    const id = EntityId.from(1);
    // World-space sprite inside the viewport.
    engine.createSprite(id, .{ .sprite_name = "world", .layer = .world }, .{ .x = 100, .y = 100 });
    // Screen-space text on the *same* id (DefaultLayers.ui is screen-space).
    engine.createText(id, .{ .text = "hud", .layer = .ui }, .{ .x = 100, .y = 100 });

    engine.setCullViewport(.{ .x = 0, .y = 0, .w = 400, .h = 400 });
    engine.render();

    // The world sprite must still produce a draw call...
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());
    // ...and the screen-space text is pinned, so it draws too.
    try testing.expectEqual(@as(usize, 1), MockBackend.getTextCallCount());
}

test "culling: world visual on a mixed-layer entity is culled when off-screen" {
    // Counterpart to the test above: the world-space sprite must still
    // be culled normally when it leaves the viewport, even though the
    // entity also owns a (pinned) screen-space text.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = CullEngine.init(testing.allocator, .{});
    defer engine.deinit();

    const id = EntityId.from(1);
    engine.createSprite(id, .{ .sprite_name = "world", .layer = .world }, .{ .x = 9000, .y = 9000 });
    engine.createText(id, .{ .text = "hud", .layer = .ui }, .{ .x = 9000, .y = 9000 });

    engine.setCullViewport(.{ .x = 0, .y = 0, .w = 400, .h = 400 });
    engine.render();

    // Sprite is off-screen -> no texture draw.
    try testing.expectEqual(@as(usize, 0), MockBackend.getDrawCallCount());
    // Screen-space text is never culled.
    try testing.expectEqual(@as(usize, 1), MockBackend.getTextCallCount());
}

test "culling: registering a catalog texture reindexes its sprites" {
    // Regression for stale texture-dimension bounds: a sprite created
    // before its texture is registered sizes its cull AABB from a 64x64
    // fallback. Once the real (much larger) texture is registered, the
    // sprite's footprint grows — `registerCatalogTexture` must reindex
    // affected sprites so the grid box reflects the true size, or the
    // sprite is wrongly culled when only its larger extent overlaps.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = CullEngine.init(testing.allocator, .{});
    defer engine.deinit();

    const handle: u32 = 4242;
    const tex_id = @as(gfx.TextureId, @fromBackingInt(handle));

    // Sprite at (500,500) with no source_rect: its cull box derives
    // from the texture dimensions. The texture is not registered yet,
    // so it falls back to 64x64 -> AABB (468,468)..(532,532).
    engine.createSprite(
        EntityId.from(1),
        .{ .sprite_name = "big", .texture = tex_id, .layer = .world },
        .{ .x = 500, .y = 500 },
    );

    // Viewport touches (500,500) only via the *large* texture extent:
    // a 64x64 box around the sprite would NOT reach x<=400, but a
    // 600x600 texture centred there spans (200,200)..(800,800).
    const vp = gfx.retained_engine_mod.CullRect{ .x = 0, .y = 0, .w = 300, .h = 300 };
    engine.setCullViewport(vp);

    // With the stale 64x64 fallback box the sprite is culled.
    engine.render();
    try testing.expectEqual(@as(usize, 0), MockBackend.getDrawCallCount());

    // Register the real 600x600 texture — this must reindex the sprite.
    engine.registerCatalogTexture(handle, .{ .id = handle, .width = 600, .height = 600 });

    MockBackend.resetMock();
    engine.render();
    // Now the 600x600 footprint overlaps the viewport -> drawn.
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());
}

test "culling: loadTexture reindexes sprites sized from texture dimensions" {
    // `loadTexture` (MockBackend yields a 256x256 texture) must also
    // reindex sprites that were created referencing the id beforehand.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = CullEngine.init(testing.allocator, .{});
    defer engine.deinit();

    // Keys are minted by the engine, not taken from the backend id
    // (engine#813), so the first load on a fresh engine returns
    // exactly `TEXTURE_KEY_BASE` — which is what lets this test
    // reference the texture *before* it is loaded.
    const tex_id = @as(gfx.TextureId, @fromBackingInt(CullEngine.TEXTURE_KEY_BASE));
    engine.createSprite(
        EntityId.from(1),
        .{ .sprite_name = "s", .texture = tex_id, .layer = .world },
        .{ .x = 200, .y = 200 },
    );

    // Viewport reachable only via the 256x256 extent (centre pivot ->
    // box (72,72)..(328,328)), not the 64x64 fallback (168..232).
    engine.setCullViewport(.{ .x = 0, .y = 0, .w = 120, .h = 120 });
    engine.render();
    try testing.expectEqual(@as(usize, 0), MockBackend.getDrawCallCount());

    const loaded = try engine.loadTexture("dummy.png");
    try testing.expectEqual(tex_id.toInt(), loaded.toInt());

    MockBackend.resetMock();
    engine.render();
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());
}

// ── Texture keyspace ownership (engine#813) ──────────────────────────────
//
// `textures` has two writers: the load paths and `registerCatalogTexture`.
// They used to draw from different allocators into one map — the load paths
// keyed by the BACKEND texture id, the catalog by its own slot index — so
// equal values overwrote each other and the loser sampled the other's
// pixels. gfx now mints the load half itself, above `TEXTURE_KEY_BASE`.

test "textures: a catalog handle and a minted key never collide (engine#813)" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    // The catalog registers small slot handles; MockBackend hands out
    // backend ids from 1 upward. This is the exact collision from the
    // bug report — handle 1 against the first standalone upload.
    const catalog_handle: u32 = 1;
    engine.registerCatalogTexture(catalog_handle, .{ .id = catalog_handle, .width = 600, .height = 600 });

    const loaded = try engine.loadTexture("standalone.png");

    // Two live entries under two distinct keys — pre-fix the load
    // overwrote the catalog's entry and this map held one.
    try testing.expect(loaded.toInt() != catalog_handle);
    try testing.expectEqual(@as(u32, 2), engine.textures.count());

    // Each key still resolves to its OWN texture. The dimensions are the
    // discriminator: pre-fix the catalog handle resolved to the 256x256
    // standalone upload instead of its own 600x600 atlas.
    const catalog_info = engine.getTextureInfo(@as(gfx.TextureId, @fromBackingInt(catalog_handle))).?;
    try testing.expectEqual(@as(f32, 600), catalog_info.width);
    try testing.expectEqual(@as(f32, 600), catalog_info.height);

    const loaded_info = engine.getTextureInfo(loaded).?;
    try testing.expectEqual(@as(f32, 256), loaded_info.width);
}

test "nativeTextureId: accepts a backend that has already typed Texture.id (#328 P3)" {
    // Backends adopt `BackendTextureId` one at a time, and gfx compiles
    // against whichever one a game picks — so both spellings must work for
    // the duration of the migration. This stands in for a migrated backend.
    const TypedBackend = struct {
        pub const Texture = struct {
            id: gfx.BackendTextureId,
            width: i32,
            height: i32,
        };
    };
    const info: struct { backend_texture: TypedBackend.Texture } =
        .{ .backend_texture = .{ .id = @fromBackingInt(7), .width = 1, .height = 1 } };

    const raw = info.backend_texture.id;
    const resolved = if (comptime @typeInfo(@TypeOf(raw)) == .@"enum") raw else @as(gfx.BackendTextureId, @fromBackingInt(@intCast(raw)));

    try testing.expectEqual(@as(u32, 7), resolved.toInt());
    try testing.expect(@TypeOf(resolved) == gfx.BackendTextureId);
}

test "nativeTextureId: resolves an engine handle to the backend's own id (#328)" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    const handle = try engine.loadTexture("atlas.png");

    // The engine handle is minted (>= 1 << 31); the backend id is the
    // backend's own small counter. They are deliberately different numbers,
    // which is the whole reason handing one to a backend accessor broke a
    // downstream UI kit (#326).
    const backend_id = engine.nativeTextureId(handle).?;
    try testing.expect(handle.toInt() >= Engine.TEXTURE_KEY_BASE);
    try testing.expect(backend_id.toInt() < Engine.TEXTURE_KEY_BASE);
    try testing.expectEqual(engine.getTextureInfo(handle).?.backend_texture.id, backend_id.toInt());

    // The two id spaces are different TYPES, so a backend accessor cannot be
    // handed an engine handle by accident.
    try testing.expect(@TypeOf(handle) != @TypeOf(backend_id));

    // Unregistered resolves to null rather than a fabricated value.
    try testing.expect(engine.nativeTextureId(@fromBackingInt(12345)) == null);
}

test "nativeTextureId: reachable through GfxRenderer, the wrapper the engine holds" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    // Exercised through the wrapper on purpose: `RetainedEngine` is not what
    // the engine holds, and a forwarder that exists only on the inner type is
    // a no-op in practice (the gfx#291 lesson).
    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    const handle = try renderer.loadTexture("atlas.png");
    const backend_id = renderer.nativeTextureId(handle).?;

    try testing.expectEqual(renderer.getTextureInfo(handle).?.backend_texture.id, backend_id.toInt());
}

test "textures: createTextureFromPixels mints a key too (engine#813 gap)" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    // The engine's `bakeUiFont` uploads its expanded font atlas through this
    // path. It was missed when the registry stopped keying by the backend
    // texture id, so a font atlas could still land on a catalog handle and
    // one of the two would sample the other's pixels.
    const catalog_handle: u32 = 1;
    engine.registerCatalogTexture(catalog_handle, .{ .id = catalog_handle, .width = 600, .height = 600 });

    var pixels: [2 * 2 * 4]u8 = @splat(0);
    const font_atlas = try engine.createTextureFromPixels(2, 2, &pixels);

    try testing.expect(font_atlas.toInt() >= Engine.TEXTURE_KEY_BASE);
    try testing.expect(font_atlas.toInt() != catalog_handle);

    // Both still resolve to their own texture — dimensions are the tell.
    const catalog_info = engine.getTextureInfo(@as(gfx.TextureId, @fromBackingInt(catalog_handle))).?;
    try testing.expectEqual(@as(f32, 600), catalog_info.width);
    const font_info = engine.getTextureInfo(font_atlas).?;
    try testing.expectEqual(@as(f32, 2), font_info.width);
}

test "textures: minted keys are engine-owned, monotonic, and never invalid" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    // All three load paths mint from the same counter.
    const a = try engine.loadTexture("a.png");
    const b = try engine.loadTextureFromMemory("png", &[_]u8{});
    const c = try engine.createDynamicTexture(8, 8);

    for ([_]gfx.TextureId{ a, b, c }) |id| {
        try testing.expect(id != .invalid);
        try testing.expect(id.toInt() >= Engine.TEXTURE_KEY_BASE);
    }
    try testing.expectEqual(Engine.TEXTURE_KEY_BASE, a.toInt());
    try testing.expectEqual(Engine.TEXTURE_KEY_BASE + 1, b.toInt());
    try testing.expectEqual(Engine.TEXTURE_KEY_BASE + 2, c.toInt());
}

test "textures: a failed registration fails the load, not returns a dangling id" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    // Fail the first allocation the engine asks for, which is the
    // `textures` insert.
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var engine = Engine.init(failing.allocator(), .{});
    defer engine.deinit();

    // The backend upload succeeds and recording it does not. Returning the
    // minted id anyway would hand back an id that resolves to nothing —
    // and `drawSpriteEntry` would then fabricate a backend texture from
    // it (`B.Texture{ .id = <the minted key> }`), a number no backend ever
    // issued, while `unloadTexture` could never free the real upload.
    try testing.expectError(error.OutOfMemory, engine.loadTexture("oom.png"));

    // No phantom entry, and no id handed out that maps to nothing.
    try testing.expectEqual(@as(u32, 0), engine.textures.count());
}

test "draw: an unregistered minted key draws nothing rather than garbage (gfx#324)" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    // A key in the minted half that resolves to nothing — what a sprite
    // holds after its texture is unloaded. The draw path used to
    // fabricate `B.Texture{ .id = 0x80000000 }` from it, a number no
    // backend ever issued.
    engine.createSprite(
        EntityId.from(1),
        .{ .sprite_name = "gone", .texture = @as(gfx.TextureId, @fromBackingInt(Engine.TEXTURE_KEY_BASE)), .layer = .world },
        .{ .x = 100, .y = 100 },
    );
    engine.render();

    try testing.expectEqual(@as(usize, 0), MockBackend.getDrawCallCount());
}

test "draw: the degraded fallback still covers the sub-base cases it exists for" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    // Both legitimate reasons to reach an unregistered id live BELOW
    // the base and must keep drawing: a catalog handle referenced
    // before the catalog finished uploading it (gfx#248), and a
    // texture-less sprite (`texture` left at `.invalid`).
    engine.createSprite(
        EntityId.from(1),
        .{ .sprite_name = "pending", .texture = @as(gfx.TextureId, @fromBackingInt(7)), .layer = .world },
        .{ .x = 100, .y = 100 },
    );
    engine.createSprite(
        EntityId.from(2),
        .{ .sprite_name = "untextured", .layer = .world },
        .{ .x = 200, .y = 200 },
    );
    engine.render();

    try testing.expectEqual(@as(usize, 2), MockBackend.getDrawCallCount());
}

test "textures: unloading a minted texture leaves the catalog half untouched" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    const loaded = try engine.loadTexture("x.png");
    engine.registerCatalogTexture(1, .{ .id = 1, .width = 600, .height = 600 });

    engine.unloadTexture(loaded);

    try testing.expect(engine.getTextureInfo(loaded) == null);
    try testing.expect(engine.getTextureInfo(@as(gfx.TextureId, @fromBackingInt(1))) != null);
}

test "culling: non-centred sprite pivot is not prematurely culled" {
    // Regression for the origin-mismatch bug: the cull AABB used to be
    // centred on `position` regardless of the sprite's pivot, but the
    // renderer anchors a `top_left`-pivot sprite with its top-left
    // corner at `position`. A viewport just past the position (in the
    // +x/+y direction) overlaps the real quad but missed the old
    // centred box.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var engine = CullEngine.init(testing.allocator, .{});
    defer engine.deinit();

    // top_left pivot: the 64x64 sprite spans (300,300)..(364,364).
    engine.createSprite(
        EntityId.from(1),
        .{ .sprite_name = "tl", .layer = .world, .pivot = .top_left },
        .{ .x = 300, .y = 300 },
    );

    // Viewport (340,340,40,40) overlaps the real quad's lower-right
    // region. A box centred on (300,300) would be (268,268)..(332,332)
    // and would NOT overlap -> the sprite would be wrongly culled.
    engine.setCullViewport(.{ .x = 340, .y = 340, .w = 40, .h = 40 });
    engine.render();
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCallCount());
}

// ── Dynamic textures (in-engine video display half, FP#549) ──────────────

test "RetainedEngine: createDynamicTexture registers a sized texture" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    const id = try engine.createDynamicTexture(256, 192);
    const info = engine.getTextureInfo(id).?;
    try testing.expectEqual(@as(f32, 256), info.width);
    try testing.expectEqual(@as(f32, 192), info.height);
}

test "RetainedEngine: updateTexture forwards a frame to the backend" {
    const Engine = RetainedEngineWith(MockBackend, DefaultLayers);
    var engine = Engine.init(testing.allocator, .{});
    defer engine.deinit();

    MockBackend.last_update_id = 0;
    MockBackend.last_update_len = 0;

    const id = try engine.createDynamicTexture(4, 4);
    var frame: [4 * 4 * 4]u8 = undefined; // 4x4 RGBA8
    engine.updateTexture(id, &frame);

    // The renderer resolved the id and handed the backend the frame bytes.
    try testing.expectEqual(@as(usize, 4 * 4 * 4), MockBackend.last_update_len);
    try testing.expect(MockBackend.last_update_id != 0);
}

// ── Per-layer render hook (renderWithLayerHook, gfx#295 / T3) ──────────
//
// `renderWithLayerHook` lets a consumer (the engine) interleave additional
// draws (tilemap layers) between sprite layers, per active camera, WITHOUT
// gfx knowing about tilemaps. The hook fires once per (active camera × layer)
// immediately AFTER that layer's sprite pass and BEFORE any camera exit, so
// for a WORLD-space layer the callback runs while still inside `cam.begin()`.
// `render()` delegates with a no-op callback, so its behavior is IDENTICAL to
// a direct layer loop (purely additive).

const HookRenderer = GfxRenderer(MockBackend, DefaultLayers, u32);
const HookCamera = HookRenderer.CameraType;

const LayerHookRecorder = struct {
    const Event = struct {
        layer: DefaultLayers,
        in_camera: bool,
        // Line-shape draws recorded at the moment the hook fired. Proves the
        // hook runs AFTER the layer's own sprite/shape pass.
        lines_at_call: usize,
    };

    events: [16]Event = undefined,
    count: usize = 0,

    fn cb(self: *LayerHookRecorder, layer: DefaultLayers, cam: *const HookCamera) void {
        _ = cam;
        self.events[self.count] = .{
            .layer = layer,
            .in_camera = MockBackend.isInCameraMode(),
            .lines_at_call = MockBackend.getLineCallCount(),
        };
        self.count += 1;
        // For the world (camera) layer, prove a draw issued from the callback
        // lands INSIDE the camera transform: `isInCameraMode()` is still true,
        // and the draw is recorded (it interleaves at this layer's Z).
        if (layer == .world) {
            MockBackend.drawRectangleRec(
                .{ .x = 1, .y = 2, .width = 3, .height = 4 },
                MockBackend.white,
            );
        }
    }
};

test "renderWithLayerHook: fires once per layer, after that layer's sprite pass, in sorted order" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = HookRenderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);

    // One shape on the (default) world layer — it draws a LineCall during the
    // world layer's pass, so the world hook event must observe lines == 1.
    const entity = ecs.createEntity();
    ecs.addComponent(entity, core.Position{ .x = 100, .y = 200 });
    ecs.addComponent(entity, HookRenderer.Shape{
        .shape = .{ .line = .{ .end = .{ .x = 30, .y = 40 } } },
        .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    });
    renderer.trackEntity(entity, .shape);
    renderer.sync(MockEcs, &ecs);

    var rec = LayerHookRecorder{};
    renderer.renderWithLayerHook(*LayerHookRecorder, &rec, LayerHookRecorder.cb);

    // Single active camera × 3 layers = 3 hook events, in layer-sorted order.
    try testing.expectEqual(@as(usize, 3), rec.count);
    try testing.expectEqual(DefaultLayers.background, rec.events[0].layer);
    try testing.expectEqual(DefaultLayers.world, rec.events[1].layer);
    try testing.expectEqual(DefaultLayers.ui, rec.events[2].layer);

    // World layer (world-space): hook fires INSIDE the camera transform.
    // Screen-space layers (background/ui): OUTSIDE any camera.
    try testing.expect(!rec.events[0].in_camera); // background (screen)
    try testing.expect(rec.events[1].in_camera); // world (world)
    try testing.expect(!rec.events[2].in_camera); // ui (screen)

    // The world layer's shape drew its LineCall BEFORE the hook fired.
    try testing.expectEqual(@as(usize, 0), rec.events[0].lines_at_call); // before world
    try testing.expectEqual(@as(usize, 1), rec.events[1].lines_at_call); // after world's line
    try testing.expectEqual(@as(usize, 1), rec.events[2].lines_at_call);

    // The callback's own draw (world layer) was recorded — an interleaved
    // draw at the world layer's Z, inside the camera transform.
    try testing.expectEqual(@as(usize, 1), MockBackend.getShapeCallCount());
}

const HookCounts = struct { draws: usize, shapes: usize, lines: usize, passes: usize, viewports: usize };

fn runHookScene(use_render: bool) HookCounts {
    const MockEcs = core.MockEcsBackend(u32);
    // render() delegates to the hook path with this exact no-op.
    const noop = struct {
        fn f(_: void, _: DefaultLayers, _: *const HookCamera) void {}
    }.f;

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = HookRenderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);
    renderer.getCameraManager().setupSplitScreen(.vertical_split);

    const e = ecs.createEntity();
    ecs.addComponent(e, core.Position{ .x = 10, .y = 20 });
    ecs.addComponent(e, HookRenderer.Shape{
        .shape = .{ .line = .{ .end = .{ .x = 5, .y = 6 } } },
        .color = .{ .r = 1, .g = 2, .b = 3, .a = 4 },
    });
    renderer.trackEntity(e, .shape);
    renderer.sync(MockEcs, &ecs);

    if (use_render) {
        renderer.render();
    } else {
        renderer.renderWithLayerHook(void, {}, noop);
    }

    return .{
        .draws = MockBackend.getDrawCallCount(),
        .shapes = MockBackend.getShapeCallCount(),
        .lines = MockBackend.getLineCallCount(),
        .passes = MockBackend.getCameraPasses().len,
        .viewports = MockBackend.getViewportCalls().len,
    };
}

test "render(): behavior-identical to renderWithLayerHook with a no-op (purely additive)" {
    // Drive the same scene twice: once via render(), once via
    // renderWithLayerHook(void, {}, noop). Every recorded backend effect
    // (sprite/shape draws, camera passes, viewport calls) must match — render()
    // literally delegates to the hook path with a no-op, so it adds nothing.
    const via_render = runHookScene(true);
    const via_hook = runHookScene(false);

    try testing.expectEqual(via_hook.draws, via_render.draws);
    try testing.expectEqual(via_hook.shapes, via_render.shapes);
    try testing.expectEqual(via_hook.lines, via_render.lines);
    try testing.expectEqual(via_hook.passes, via_render.passes);
    try testing.expectEqual(via_hook.viewports, via_render.viewports);
    // No callback fired for either path ⇒ no extra shape draws leaked in.
    try testing.expectEqual(@as(usize, 0), via_render.shapes);
}

test "renderWithLayerHook: fires per active camera in split-screen (gfx#709 enabler)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    var renderer = HookRenderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);

    // Two active cameras (vertical split) tagged "main" → a bound layer (the
    // world layer) fires the hook once per matching camera. This is what lets
    // the engine interleave tilemap draws in EACH split-screen view (#709).
    // Under the camera-binding model (gfx#724) the two SCREEN layers are pinned
    // (unbound) and draw once each — camera-bound layers, not screen HUDs,
    // multiply across the split.
    renderer.getCameraManager().setupSplitScreen(.vertical_split);
    renderer.getCameraManager().setTag(0, "main");
    renderer.getCameraManager().setTag(1, "main");

    var rec = LayerHookRecorder{};
    renderer.renderWithLayerHook(*LayerHookRecorder, &rec, LayerHookRecorder.cb);

    // world (bound, ×2 cameras) + background (pinned, ×1) + ui (pinned, ×1) = 4.
    try testing.expectEqual(@as(usize, 4), rec.count);
    try testing.expectEqual(@as(usize, 2), MockBackend.getCameraPasses().len);

    // The world-layer event repeats once per matching camera, each inside its
    // camera transform.
    var world_events: usize = 0;
    for (rec.events[0..rec.count]) |ev| {
        if (ev.layer == .world) {
            world_events += 1;
            try testing.expect(ev.in_camera);
        }
    }
    try testing.expectEqual(@as(usize, 2), world_events);
}

// ── Per-camera BEFORE-layers hook (renderWithLayerHooks, gfx#709) ──────
//
// `renderWithLayerHooks` extends `renderWithLayerHook` with a second comptime
// callback, `on_before_layers`, that fires ONCE per active camera — after that
// camera's viewport/scissor is applied and inside its WORLD transform, BEFORE
// the first layer's sprite pass. That lets a consumer (the engine) draw a
// per-camera, viewport-scissored, world-space BACKGROUND (e.g. unbound tilemap
// layers) UNDER all sprites, which is the enabling gfx piece for engine#709.

const BeforeHookRecorder = struct {
    const Event = struct {
        in_camera: bool,
        // Backend draw counts captured AT the moment the before-hook fired,
        // BEFORE the hook issues its own draw — proves it runs before any
        // sprite/shape layer pass (nothing has drawn yet for this camera).
        lines_at_call: usize,
        shapes_at_call: usize,
        draws_at_call: usize,
        // The most recently applied split-screen viewport at call time. Because
        // `renderWithLayerHooks` calls `applyViewport(cam)` immediately before
        // entering the per-camera work, this IS this camera's scissor rect —
        // the split-screen test asserts each before-hook sees its OWN viewport.
        viewport_x: i32,
        viewport_count: usize,
    };

    events: [8]Event = undefined,
    count: usize = 0,

    fn cb(self: *BeforeHookRecorder, cam: *const HookCamera) void {
        _ = cam;
        const vps = MockBackend.getViewportCalls();
        self.events[self.count] = .{
            .in_camera = MockBackend.isInCameraMode(),
            .lines_at_call = MockBackend.getLineCallCount(),
            .shapes_at_call = MockBackend.getShapeCallCount(),
            .draws_at_call = MockBackend.getDrawCallCount(),
            .viewport_x = if (vps.len > 0) vps[vps.len - 1].x else -1,
            .viewport_count = vps.len,
        };
        self.count += 1;
        // Issue a world-space background draw from inside the hook — proves a
        // draw lands (is recorded) inside the camera transform + this viewport.
        MockBackend.drawRectangleRec(
            .{ .x = 7, .y = 8, .width = 9, .height = 10 },
            MockBackend.white,
        );
    }
};

fn beforeHookNoopAfter(_: *BeforeHookRecorder, _: DefaultLayers, _: *const HookCamera) void {}

test "renderWithLayerHooks: on_before_layers fires once, before all sprites, inside the camera transform" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = HookRenderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);

    // A shape on the world layer draws a LineCall during the world layer pass.
    const e = ecs.createEntity();
    ecs.addComponent(e, core.Position{ .x = 100, .y = 200 });
    ecs.addComponent(e, HookRenderer.Shape{
        .shape = .{ .line = .{ .end = .{ .x = 30, .y = 40 } } },
        .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    });
    renderer.trackEntity(e, .shape);
    renderer.sync(MockEcs, &ecs);

    var rec = BeforeHookRecorder{};
    renderer.renderWithLayerHooks(*BeforeHookRecorder, &rec, BeforeHookRecorder.cb, beforeHookNoopAfter);

    // ONE active camera → the before-hook fires exactly once.
    try testing.expectEqual(@as(usize, 1), rec.count);
    // Inside the camera transform ⇒ the background draws in WORLD space.
    try testing.expect(rec.events[0].in_camera);
    // Fired BEFORE any sprite/shape layer pass: no line/texture/shape draws had
    // been recorded when the hook ran (its own rectangle is issued after this
    // capture), so the background lands UNDER every sprite layer.
    try testing.expectEqual(@as(usize, 0), rec.events[0].lines_at_call);
    try testing.expectEqual(@as(usize, 0), rec.events[0].draws_at_call);
    try testing.expectEqual(@as(usize, 0), rec.events[0].shapes_at_call);
    // The world layer's line still drew afterwards — the hook left the layer
    // stack untouched.
    try testing.expectEqual(@as(usize, 1), MockBackend.getLineCallCount());
    // The hook's own background rectangle was recorded (1 shape draw).
    try testing.expectEqual(@as(usize, 1), MockBackend.getShapeCallCount());
    // One camera pass for the world layer PLUS one for the before-hook's
    // explicit cam.begin ⇒ 2 beginMode2D calls (the extra pass only exists
    // because a REAL before-hook is present; see the fold test below).
    try testing.expectEqual(@as(usize, 2), MockBackend.getCameraPasses().len);
}

test "renderWithLayerHooks: split-screen fires per camera, each scissored to its OWN viewport (gfx#709)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();
    // Known window so the vertical split is deterministic: left [x=0,w=400],
    // right [x=400,w=400].
    MockBackend.setScreenSize(800, 600);

    var renderer = HookRenderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);

    // Two active cameras (vertical split) → the before-hook must fire once per
    // camera, each while THAT camera's viewport/scissor is the active one.
    renderer.getCameraManager().setupSplitScreen(.vertical_split);

    var rec = BeforeHookRecorder{};
    renderer.renderWithLayerHooks(*BeforeHookRecorder, &rec, BeforeHookRecorder.cb, beforeHookNoopAfter);

    // 2 active cameras → the before-hook fires exactly twice.
    try testing.expectEqual(@as(usize, 2), rec.count);
    // Both fire inside a camera transform (world-space background).
    try testing.expect(rec.events[0].in_camera);
    try testing.expect(rec.events[1].in_camera);
    // Each before-hook runs AFTER its own camera's viewport/scissor was applied:
    // camera 0 sees the LEFT viewport (x==0); camera 1 sees the RIGHT viewport
    // (x==400). So camera 1's background is scissored to viewport 1, NOT
    // viewport 0 — the load-bearing per-camera-scissor guarantee for #709.
    try testing.expectEqual(@as(i32, 0), rec.events[0].viewport_x);
    try testing.expectEqual(@as(i32, 400), rec.events[1].viewport_x);
    try testing.expect(rec.events[1].viewport_x != rec.events[0].viewport_x);
    // By the time camera 1's hook fired, both cameras' viewports had been
    // applied (its own is the most recent).
    try testing.expectEqual(@as(usize, 1), rec.events[0].viewport_count);
    try testing.expectEqual(@as(usize, 2), rec.events[1].viewport_count);
    // Viewport applications: the before-hook prelude applies one per active
    // camera (cam0 left, cam1 right = 2). The DefaultLayers world layer binds to
    // "main", and setupSplitScreen tags both panes "main" (gfx#383), so the
    // world layer applies each pane's viewport once more ⇒ 4 total. The two
    // screen layers clear (unrecorded).
    try testing.expectEqual(@as(usize, 4), MockBackend.getViewportCalls().len);
    // Each camera's before-hook drew its own background rectangle.
    try testing.expectEqual(@as(usize, 2), MockBackend.getShapeCallCount());
}

test "renderWithLayerHooks: a no-op on_before_layers folds away — render() injects NO extra camera pass" {
    // render() delegates through renderWithLayerHooks with the CANONICAL no-op
    // before-hook. That no-op must fold entirely — including the before-hook's
    // cam.begin/cam.end — so render() adds zero backend calls. Proof: a
    // 2-camera world scene yields exactly ONE camera pass per active camera
    // (2 total). If the before-hook block did NOT fold for the no-op, each
    // camera would gain an extra begin ⇒ 4 passes.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = HookRenderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);
    renderer.getCameraManager().setupSplitScreen(.vertical_split);
    // Both cameras tagged "main" so the one world layer binds to (and draws
    // through) each — one begin per active camera.
    renderer.getCameraManager().setTag(0, "main");
    renderer.getCameraManager().setTag(1, "main");

    // A world-layer shape so each camera actually enters its world transform.
    const e = ecs.createEntity();
    ecs.addComponent(e, core.Position{ .x = 10, .y = 20 });
    ecs.addComponent(e, HookRenderer.Shape{
        .shape = .{ .line = .{ .end = .{ .x = 5, .y = 6 } } },
        .color = .{ .r = 1, .g = 2, .b = 3, .a = 4 },
    });
    renderer.trackEntity(e, .shape);
    renderer.sync(MockEcs, &ecs);

    renderer.render();

    // Exactly one world-layer camera pass per active camera — the folded no-op
    // before-hook added none.
    try testing.expectEqual(@as(usize, 2), MockBackend.getCameraPasses().len);
    // And no stray background shape leaked in from a no-op hook.
    try testing.expectEqual(@as(usize, 0), MockBackend.getShapeCallCount());
}

// ── Post-fx through the CAMERA-AWARE render path (labelle-gfx#305/#309) ──
//
// The regression guard for the 1.28.0 no-op bug: gfx 1.28.0 wired the
// `PostFxDriver.begin`/`resolve` only into the retained engine's STANDALONE
// `render()`, but the engine's camera-aware path — `renderWithLayerHooks`,
// which real games reach via `labelle run` — never drove the driver, so a
// declarative `.post_fx` stack was silently a no-op for real games. The prior
// post-fx tests all drove the driver in ISOLATION (or through the standalone
// `render()`); NONE exercised the wrapping through `renderWithLayerHooks`,
// which is exactly why the bug shipped. These two tests close that gap: they
// assert the driver actually runs (begin allocates the ping-pong targets +
// resolve applies the passes) AROUND the layer loop, and that an EMPTY stack
// keeps the zero-cost byte-identical path.

fn postFxNoopBefore(_: void, _: *const HookCamera) void {}
fn postFxNoopAfter(_: void, _: DefaultLayers, _: *const HookCamera) void {}

test "renderWithLayerHooks: an active post-fx stack drives begin+resolve around the layer loop (gfx#309)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = HookRenderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(480);

    // A world-layer shape so the scene actually draws — it must land in the
    // offscreen redirect target, not straight to the backbuffer.
    const e = ecs.createEntity();
    ecs.addComponent(e, core.Position{ .x = 10, .y = 20 });
    ecs.addComponent(e, HookRenderer.Shape{
        .shape = .{ .line = .{ .end = .{ .x = 5, .y = 6 } } },
        .color = .{ .r = 1, .g = 2, .b = 3, .a = 4 },
    });
    renderer.trackEntity(e, .shape);
    renderer.sync(MockEcs, &ecs);

    // Declarative-equivalent: seed an active [bloom, vignette] stack, both
    // supported by the mock.
    renderer.inner.setPostFx(&.{ .{ .kind = .bloom }, .{ .kind = .vignette } });

    // The CAMERA-AWARE path — what `labelle run` drives. This is the wrapping
    // this PR adds; it must fire begin BEFORE and resolve AFTER the layer loop.
    renderer.renderWithLayerHooks(void, {}, postFxNoopBefore, postFxNoopAfter);

    // `begin` allocated the two ping-pong targets (proves the scene was
    // redirected offscreen through THIS path — not the standalone render()).
    try testing.expectEqual(@as(usize, 2), MockBackend.getRenderTargetCallCount());
    // `resolve` walked the stack: bloom then vignette applied, in order.
    const passes = MockBackend.getPostPassCalls();
    try testing.expectEqual(@as(usize, 2), passes.len);
    try testing.expectEqual(core.PostPassKind.bloom, passes[0].kind);
    try testing.expectEqual(core.PostPassKind.vignette, passes[1].kind);
    // Redirection ended before the final blit — back to the backbuffer.
    try testing.expectEqual(@as(u32, 0), MockBackend.getActiveRenderTarget());
    // The scene's world-layer line still drew (into the offscreen target).
    try testing.expectEqual(@as(usize, 1), MockBackend.getLineCallCount());
}

test "renderWithLayerHooks: an empty post-fx stack drives NO target/pass (zero-cost path, gfx#309)" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = HookRenderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(480);

    const e = ecs.createEntity();
    ecs.addComponent(e, core.Position{ .x = 10, .y = 20 });
    ecs.addComponent(e, HookRenderer.Shape{
        .shape = .{ .line = .{ .end = .{ .x = 5, .y = 6 } } },
        .color = .{ .r = 1, .g = 2, .b = 3, .a = 4 },
    });
    renderer.trackEntity(e, .shape);
    renderer.sync(MockEcs, &ecs);

    // No `setPostFx` → the stack is empty → `active()` is false → begin binds
    // nothing and returns false, resolve never runs. Byte-identical to pre-#305.
    renderer.renderWithLayerHooks(void, {}, postFxNoopBefore, postFxNoopAfter);

    try testing.expectEqual(@as(usize, 0), MockBackend.getRenderTargetCallCount());
    try testing.expectEqual(@as(usize, 0), MockBackend.getPostPassCallCount());
    try testing.expectEqual(@as(u32, 0), MockBackend.getActiveRenderTarget());
    // The scene still rendered straight to the backbuffer.
    try testing.expectEqual(@as(usize, 1), MockBackend.getLineCallCount());
}

// ── Camera-bound layers (labelle-engine#723/#724 PR 1) ─────────────────
//
// Layers name a camera TAG (`LayerConfig.camera`); the renderer draws each
// layer through every active camera carrying that tag, in global sorted (z)
// order. World layers bind to the implicit "main" tag; screen layers pin unless
// they carry an explicit tag (parallax). These tests pin the tag storage /
// manager API and the renderer's layer-outer resolution.

test "CameraWith: setTag / hasTag / clearTag use inline storage (no heap slice)" {
    const Cam = gfx.CameraWith(MockBackend, .up);
    var cam = Cam.init();
    try testing.expect(!cam.hasTag("main"));

    cam.setTag("main");
    try testing.expect(cam.hasTag("main"));
    // Not a prefix/suffix match — exact compare.
    try testing.expect(!cam.hasTag("mai"));
    try testing.expect(!cam.hasTag("mainx"));

    // Re-tagging replaces (does not append).
    cam.setTag("minimap");
    try testing.expect(cam.hasTag("minimap"));
    try testing.expect(!cam.hasTag("main"));

    cam.clearTag();
    try testing.expect(!cam.hasTag("minimap"));

    // Max-length tag (15 bytes) fits.
    cam.setTag("fifteen_chars!!");
    try testing.expect(cam.hasTag("fifteen_chars!!"));
}

test "CameraManager: findByTag returns the lowest active slot; resetSecondary clears tags + active bits" {
    const Mgr = gfx.CameraManager(MockBackend);
    var mgr = Mgr.init();

    mgr.setActive(1, true);
    mgr.setActive(2, true);
    mgr.setActive(3, true);
    // Use a NON-"main" tag for the lowest-slot check — slot 0 is pre-tagged
    // "main" by the default-camera invariant, so "main" always resolves to it.
    // Two secondary cameras carry "hud"; findByTag returns the LOWEST active.
    mgr.setTag(2, "hud");
    mgr.setTag(1, "hud");
    mgr.setTag(3, "minimap");

    try testing.expectEqual(mgr.getCamera(1), mgr.findByTag("hud").?);
    try testing.expectEqual(mgr.getCamera(3), mgr.findByTag("minimap").?);
    try testing.expect(mgr.findByTag("nope") == null);
    // The invariant: slot 0 is the "main" camera.
    try testing.expectEqual(mgr.getCamera(0), mgr.findByTag("main").?);

    // An inactive camera carrying the tag is skipped.
    mgr.setActive(1, false);
    try testing.expectEqual(mgr.getCamera(2), mgr.findByTag("hud").?);

    // resetSecondary: slot 0 untouched; slots 1-3 deactivated AND untagged.
    mgr.setActive(1, true);
    mgr.resetSecondary();
    try testing.expect(mgr.isActive(0));
    try testing.expect(mgr.getCamera(0).hasTag("main")); // slot 0 preserved
    try testing.expect(!mgr.isActive(1));
    try testing.expect(!mgr.isActive(2));
    try testing.expect(!mgr.isActive(3));
    try testing.expect(!mgr.getCamera(1).hasTag("hud"));
    try testing.expect(!mgr.getCamera(3).hasTag("minimap"));
    // Slot 0 still resolves "main" after the reset.
    try testing.expectEqual(mgr.getCamera(0), mgr.findByTag("main").?);
}

test "CameraManager: default-camera invariant — slot 0 is active and 'main' from construction and across resets" {
    const Mgr = gfx.CameraManager(MockBackend);

    // Freshly constructed: slot 0 active + tagged "main".
    var mgr = Mgr.init();
    try testing.expect(mgr.isActive(0));
    try testing.expect(mgr.getCamera(0).hasTag("main"));
    try testing.expectEqual(mgr.getCamera(0), mgr.findByTag("main").?);

    // resetSecondary preserves slot 0's tag + active bit.
    mgr.setActive(1, true);
    mgr.setTag(1, "main"); // a stale secondary "main"
    mgr.resetSecondary();
    try testing.expect(mgr.isActive(0));
    try testing.expect(mgr.getCamera(0).hasTag("main"));
    try testing.expect(!mgr.isActive(1));
    try testing.expect(!mgr.getCamera(1).hasTag("main"));

    // initCentered upholds the invariant too.
    var mgr2 = Mgr.initCentered();
    try testing.expect(mgr2.isActive(0));
    try testing.expect(mgr2.getCamera(0).hasTag("main"));
}

test "CameraManager: resetSecondary returns slot 0 to full-window (clears stale split viewport), keeping it active + 'main'" {
    // gfx#303 (codex P2): the "main"/world binding path now applies slot 0's
    // viewport (applyViewport(cam0)). A scene swap split-screen → single must
    // NOT keep clipping slot 0 to the OLD split rect — resetSecondary drops
    // slot 0's screen_viewport (full-window) while preserving its active bit
    // and "main" tag.
    const Mgr = gfx.CameraManager(MockBackend);
    var mgr = Mgr.init();

    mgr.setupSplitScreen(.vertical_split);
    // Slot 0 now carries the left-half viewport.
    try testing.expect(mgr.getCamera(0).screen_viewport != null);

    mgr.resetSecondary();

    // Slot 0 is back to full-window (no viewport) but still the "main" primary.
    try testing.expect(mgr.getCamera(0).screen_viewport == null);
    try testing.expect(mgr.isActive(0));
    try testing.expect(mgr.getCamera(0).hasTag("main"));
    // Secondary slots are down and untagged.
    try testing.expect(!mgr.isActive(1));
}

test "CameraBinding: middle layer bound to a secondary camera keeps global z-order (sky-under-world)" {
    // Three world layers; the middle one binds to a DIFFERENT (secondary)
    // camera than its neighbours. Because the loop is layer-outer, global z
    // order is preserved regardless of which camera each layer draws through —
    // the secondary-camera layer still sorts between its neighbours.
    const ZLayers = enum {
        sky, // world, order -10, camera "main"  (cam 0)
        mid, // world, order   0, camera "back"  (cam 1)
        ground, // world, order  10, camera "main"  (cam 0)

        pub fn config(self: @This()) LayerConfig {
            return switch (self) {
                .sky => .{ .space = .world, .order = -10, .camera = "main" },
                .mid => .{ .space = .world, .order = 0, .camera = "back" },
                .ground => .{ .space = .world, .order = 10, .camera = "main" },
            };
        }
    };

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    const Renderer = GfxRenderer(MockBackend, ZLayers, u32);

    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);

    const mgr = renderer.getCameraManager();
    mgr.setActive(1, true);
    mgr.setTag(0, "main");
    mgr.setTag(1, "back");

    const sky = ecs.createEntity();
    ecs.addComponent(sky, core.Position{ .x = 1, .y = 0 });
    ecs.addComponent(sky, Renderer.Sprite{ .sprite_name = "sky", .layer = .sky });
    const mid = ecs.createEntity();
    ecs.addComponent(mid, core.Position{ .x = 2, .y = 0 });
    ecs.addComponent(mid, Renderer.Sprite{ .sprite_name = "mid", .layer = .mid });
    const ground = ecs.createEntity();
    ecs.addComponent(ground, core.Position{ .x = 3, .y = 0 });
    ecs.addComponent(ground, Renderer.Sprite{ .sprite_name = "ground", .layer = .ground });

    renderer.trackEntity(sky, .sprite);
    renderer.trackEntity(mid, .sprite);
    renderer.trackEntity(ground, .sprite);
    renderer.sync(MockEcs, &ecs);
    renderer.render();

    // Global z-order preserved: sky (1), mid (2), ground (3) — even though mid
    // draws through a different camera.
    const calls = MockBackend.getDrawCalls();
    try testing.expectEqual(@as(usize, 3), calls.len);
    try testing.expectEqual(@as(f32, 1), calls[0].dest.x);
    try testing.expectEqual(@as(f32, 2), calls[1].dest.x);
    try testing.expectEqual(@as(f32, 3), calls[2].dest.x);
    // One camera pass per layer (sky→cam0, mid→cam1, ground→cam0).
    try testing.expectEqual(@as(usize, 3), MockBackend.getCameraPasses().len);
}

test "CameraBinding: a bound .screen layer receives the camera transform (parallax)" {
    // A screen layer with an explicit camera tag OVERRIDES pinning: it draws
    // through the tagged camera (parallax). Its sibling pinned screen layer
    // (no tag) draws with NO camera transform.
    const ParaLayers = enum {
        pinned, // screen, no tag → pinned (no camera)
        para, // screen, camera "main" → parallax (camera transform)

        pub fn config(self: @This()) LayerConfig {
            return switch (self) {
                .pinned => .{ .space = .screen, .order = -10 },
                .para => .{ .space = .screen, .order = 0, .camera = "main" },
            };
        }
    };

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    const Renderer = GfxRenderer(MockBackend, ParaLayers, u32);

    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);
    renderer.getCameraManager().setTag(0, "main");

    const p0 = ecs.createEntity();
    ecs.addComponent(p0, core.Position{ .x = 10, .y = 0 });
    ecs.addComponent(p0, Renderer.Sprite{ .sprite_name = "pin", .layer = .pinned });
    const p1 = ecs.createEntity();
    ecs.addComponent(p1, core.Position{ .x = 20, .y = 0 });
    ecs.addComponent(p1, Renderer.Sprite{ .sprite_name = "par", .layer = .para });
    renderer.trackEntity(p0, .sprite);
    renderer.trackEntity(p1, .sprite);
    renderer.sync(MockEcs, &ecs);

    const Rec = struct {
        pinned_in_cam: bool = true,
        para_in_cam: bool = false,
        fn cb(self: *@This(), layer: ParaLayers, cam: *const Renderer.CameraType) void {
            _ = cam;
            switch (layer) {
                .pinned => self.pinned_in_cam = MockBackend.isInCameraMode(),
                .para => self.para_in_cam = MockBackend.isInCameraMode(),
            }
        }
    };
    var rec = Rec{};
    renderer.renderWithLayerHook(*Rec, &rec, Rec.cb);

    // The bound screen layer draws INSIDE the camera transform; the pinned one
    // does not. Exactly one camera pass — the parallax layer's.
    try testing.expect(rec.para_in_cam);
    try testing.expect(!rec.pinned_in_cam);
    try testing.expectEqual(@as(usize, 1), MockBackend.getCameraPasses().len);
    try testing.expectEqual(@as(usize, 2), MockBackend.getDrawCalls().len);
}

test "CameraBinding: a .screen layer tagged 'main' follows slot 0 with ZERO authored cameras (default-camera invariant)" {
    // codex gfx#303 (A): a screen layer explicitly tagged "main" in a scene
    // with NO authored Camera entity must resolve THROUGH slot 0 (camera-bound
    // — it moves with the main view), NOT hit the fallback and pin. The
    // default-camera invariant (slot 0 pre-tagged "main") is what guarantees
    // this WITHOUT any setTag call here. A NON-"main" tagged screen layer whose
    // camera is missing still pins (verified by the parallax/warn tests).
    const SkyLayers = enum {
        main_screen, // screen, camera "main" → binds to slot 0 (the invariant)

        pub fn config(_: @This()) LayerConfig {
            return .{ .space = .screen, .order = 0, .camera = "main" };
        }
    };

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    const Renderer = GfxRenderer(MockBackend, SkyLayers, u32);

    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);
    // No setTag / no authored cameras — rely purely on the invariant.

    const e = ecs.createEntity();
    ecs.addComponent(e, core.Position{ .x = 9, .y = 0 });
    ecs.addComponent(e, Renderer.Sprite{ .sprite_name = "sky", .layer = .main_screen });
    renderer.trackEntity(e, .sprite);
    renderer.sync(MockEcs, &ecs);

    const Rec = struct {
        in_cam: bool = false,
        fires: usize = 0,
        fn cb(self: *@This(), layer: SkyLayers, cam: *const Renderer.CameraType) void {
            _ = layer;
            _ = cam;
            self.in_cam = MockBackend.isInCameraMode();
            self.fires += 1;
        }
    };
    var rec = Rec{};
    renderer.renderWithLayerHook(*Rec, &rec, Rec.cb);

    // Camera-bound (NOT pinned): drew inside slot 0's transform → one camera
    // pass, and the layer never latched the unresolved-tag fallback warning.
    try testing.expectEqual(@as(usize, 1), rec.fires);
    try testing.expect(rec.in_cam);
    try testing.expectEqual(@as(usize, 1), MockBackend.getCameraPasses().len);
    try testing.expect(!renderer.cameraBindingWarned(.main_screen));
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCalls().len);
}

test "CameraBinding: on_after_layer receives the BOUND camera, inside its transform" {
    // The interleave hook must receive the camera the layer is bound to (not
    // slot 0). Bind a world layer to "hero" carried ONLY by camera 1, which is
    // parked at a distinctive x — the hook must observe that camera.
    const HeroLayers = enum {
        hero_world, // world, camera "hero"

        pub fn config(_: @This()) LayerConfig {
            return .{ .space = .world, .order = 0, .camera = "hero" };
        }
    };

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    const Renderer = GfxRenderer(MockBackend, HeroLayers, u32);

    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);

    const mgr = renderer.getCameraManager();
    mgr.setActive(1, true); // camera 0 (untagged) + camera 1 ("hero") active
    mgr.setTag(1, "hero");
    mgr.getCamera(1).setPosition(555, 0);

    const e = ecs.createEntity();
    ecs.addComponent(e, core.Position{ .x = 7, .y = 0 });
    ecs.addComponent(e, Renderer.Sprite{ .sprite_name = "h", .layer = .hero_world });
    renderer.trackEntity(e, .sprite);
    renderer.sync(MockEcs, &ecs);

    const Rec = struct {
        cam_x: f32 = -1,
        in_cam: bool = false,
        fires: usize = 0,
        fn cb(self: *@This(), layer: HeroLayers, cam: *const Renderer.CameraType) void {
            _ = layer;
            self.cam_x = cam.x;
            self.in_cam = MockBackend.isInCameraMode();
            self.fires += 1;
        }
    };
    var rec = Rec{};
    renderer.renderWithLayerHook(*Rec, &rec, Rec.cb);

    // Fired once (only camera 1 carries "hero"), receiving camera 1 (x==555),
    // inside its transform.
    try testing.expectEqual(@as(usize, 1), rec.fires);
    try testing.expectEqual(@as(f32, 555), rec.cam_x);
    try testing.expect(rec.in_cam);
}

test "CameraBinding: an unresolved explicit tag falls back (slot 0) and warns exactly once" {
    // A layer bound to a tag NO active camera carries is a config mistake: the
    // renderer renders it unbound (slot 0) so nothing vanishes, and warns ONCE
    // per layer for the renderer's lifetime (deduped by the flag array).
    const WarnLayers = enum {
        bg, // screen, pinned (no warn)
        bound, // world, camera "ghost" (unresolved → warn once)
        fg, // screen, pinned (no warn)

        pub fn config(self: @This()) LayerConfig {
            return switch (self) {
                .bg => .{ .space = .screen, .order = -10 },
                .bound => .{ .space = .world, .order = 0, .camera = "ghost" },
                .fg => .{ .space = .screen, .order = 10 },
            };
        }
    };

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    const Renderer = GfxRenderer(MockBackend, WarnLayers, u32);

    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);
    // No camera carries "ghost" — camera 0 stays untagged/active.

    const e = ecs.createEntity();
    ecs.addComponent(e, core.Position{ .x = 42, .y = 0 });
    ecs.addComponent(e, Renderer.Sprite{ .sprite_name = "b", .layer = .bound });
    renderer.trackEntity(e, .sprite);
    renderer.sync(MockEcs, &ecs);

    // Not yet warned before the first render.
    try testing.expect(!renderer.cameraBindingWarned(.bound));

    renderer.render();
    // First frame: the unresolved-tag fallback warning fired and latched the
    // per-layer dedup flag (the warning prints once to stderr — expected).
    try testing.expect(renderer.cameraBindingWarned(.bound));

    renderer.render(); // second frame: flag already set ⇒ the warn gate is closed
    // Flag stays latched (one-shot) — the warning cannot fire a second time.
    try testing.expect(renderer.cameraBindingWarned(.bound));
    // Pinned screen layers never warn.
    try testing.expect(!renderer.cameraBindingWarned(.bg));
    try testing.expect(!renderer.cameraBindingWarned(.fg));

    // The bound layer still rendered via the slot-0 fallback: its sprite drew,
    // inside a (default) camera transform.
    const calls = MockBackend.getDrawCalls();
    try testing.expect(calls.len >= 1);
    try testing.expectEqual(@as(f32, 42), calls[calls.len - 1].dest.x);
    // Fallback world layer entered slot 0 once per frame → 2 passes over 2 frames.
    try testing.expectEqual(@as(usize, 2), MockBackend.getCameraPasses().len);
}

test "CameraBinding: a .world fallback layer stays inside cam0's viewport, not full-window (gfx#303)" {
    // gfx#303 (gemini HIGH): the unbound/unresolved .world fallback used to
    // clear the viewport UNCONDITIONALLY, so under a split-screen cam0 that
    // owns a screen_viewport the world fallback layer escaped to full-window.
    // It must instead be constrained to cam0's viewport (applyViewport(cam0)).
    const WLayers = enum {
        // World layer bound to an EXPLICIT unresolved tag → slot-0 fallback.
        // (An implicit-"main" world layer now resolves through slot 0 via the
        // binding path per the default-camera invariant, so it never reaches
        // the fallback — the explicit missing tag is how a world layer still
        // does.)
        w,

        pub fn config(_: @This()) LayerConfig {
            return .{ .space = .world, .order = 0, .camera = "ghost" };
        }
    };

    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();

    const MockEcs = core.MockEcsBackend(u32);
    const Renderer = GfxRenderer(MockBackend, WLayers, u32);

    var ecs = MockEcs.init(testing.allocator);
    defer ecs.deinit();

    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);

    // cam0 (slot 0) owns a split-screen viewport (left half); no camera carries
    // "ghost", so the world layer takes the slot-0 fallback path.
    renderer.getCameraManager().getCamera(0).screen_viewport =
        .{ .x = 0, .y = 0, .width = 400, .height = 600 };

    const e = ecs.createEntity();
    ecs.addComponent(e, core.Position{ .x = 5, .y = 0 });
    ecs.addComponent(e, Renderer.Sprite{ .sprite_name = "w", .layer = .w });
    renderer.trackEntity(e, .sprite);
    renderer.sync(MockEcs, &ecs);
    renderer.render();

    // The world fallback applied cam0's viewport (setViewport recorded) instead
    // of clearing to full-window (clearViewport records nothing). Pre-fix this
    // list is empty — the escape-to-full-window bug.
    const vps = MockBackend.getViewportCalls();
    try testing.expectEqual(@as(usize, 1), vps.len);
    try testing.expectEqual(@as(i32, 0), vps[0].x);
    try testing.expectEqual(@as(i32, 400), vps[0].width);
    try testing.expectEqual(@as(i32, 600), vps[0].height);

    // Still drew, inside a (slot-0) camera transform.
    try testing.expectEqual(@as(usize, 1), MockBackend.getDrawCalls().len);
    try testing.expectEqual(@as(usize, 1), MockBackend.getCameraPasses().len);
}

// ── Text gizmos (labelle-gfx#338) ──────────────────────────────────────────
//
// The `.text` arm was a literal `.text => {}` no-op: `game.drawGizmoText(...)`
// compiled, stored, and rendered nothing. It now routes to the backend's
// existing built-in font through the REQUIRED `drawText` draw-surface decl —
// e.g. labelle-bgfx's and labelle-wgpu's embedded 8×8 atlases — so a
// debug label costs no font asset.
//
// Two things the geometric arms don't do, and that these tests pin:
//
//   1. A `.world` label is PROJECTED through the active camera and drawn in
//      SCREEN space, outside `beginMode2D`. It therefore pans with its subject
//      like every other world gizmo, but its glyphs keep a constant on-screen
//      size instead of scaling with zoom.
//   2. An off-viewport label is CULLED rather than submitted — a far-away world
//      label projects to an enormous coordinate, and a backend's `drawText`
//      may narrow x/y with `@intFromFloat`.

const renderer_mod = gfx.renderer_mod;

test "gizmoTextExtent: over-estimates width so the cull never discards a visible label" {
    // `size` per character is exact on labelle-bgfx (glyph advance ==
    // FONT_CHAR_W * size / FONT_CHAR_H == size) and an over-estimate on a
    // backend whose font advances less (a proportional font advances ~size/2). Over-estimating is the safe direction.
    const e = renderer_mod.gizmoTextExtent("abcd", 10);
    try testing.expectEqual(@as(f32, 40), e.w);
    try testing.expectEqual(@as(f32, 10), e.h);

    // Clamped at the truncation limit — a longer string is drawn truncated, so
    // its box must not keep growing past what is actually submitted.
    const clamped = renderer_mod.gizmoTextExtent(&@as([renderer_mod.gizmo_text_max_len + 500]u8, @splat('x')), 10);
    const max_len_f: f32 = @floatFromInt(renderer_mod.gizmo_text_max_len);
    try testing.expectEqual(max_len_f * 10, clamped.w);
}

test "gizmoTextVisible: keeps partly-on-screen labels, drops fully-off-screen ones" {
    const size = renderer_mod.gizmo_text_size;
    const vw: f32 = 800;
    const vh: f32 = 600;

    // Fully inside.
    try testing.expect(renderer_mod.gizmoTextVisible(100, 100, "12345678", size, vw, vh));
    // Exactly on the origin corner, and exactly on the far corner: both touch.
    try testing.expect(renderer_mod.gizmoTextVisible(0, 0, "12345678", size, vw, vh));
    try testing.expect(renderer_mod.gizmoTextVisible(vw, vh, "12345678", size, vw, vh));

    // Straddling the left/top edge — the label still has glyphs on screen, so
    // it must NOT be culled. (8 chars × 10 px = 80 px of extent.)
    try testing.expect(renderer_mod.gizmoTextVisible(-40, 300, "12345678", size, vw, vh));
    try testing.expect(renderer_mod.gizmoTextVisible(300, -5, "12345678", size, vw, vh));

    // Entirely past an edge — culled.
    try testing.expect(!renderer_mod.gizmoTextVisible(-81, 300, "12345678", size, vw, vh));
    try testing.expect(!renderer_mod.gizmoTextVisible(300, -11, "12345678", size, vw, vh));
    try testing.expect(!renderer_mod.gizmoTextVisible(vw + 1, 300, "12345678", size, vw, vh));
    try testing.expect(!renderer_mod.gizmoTextVisible(300, vh + 1, "12345678", size, vw, vh));

    // An empty string has nothing to draw.
    try testing.expect(!renderer_mod.gizmoTextVisible(100, 100, "", size, vw, vh));

    // Non-finite coordinates fall out as "not visible" — every comparison
    // against NaN is false. This is the guard that keeps a poisoned coordinate
    // away from a backend's `@intFromFloat`.
    const nan = std.math.nan(f32);
    try testing.expect(!renderer_mod.gizmoTextVisible(nan, 100, "12345678", size, vw, vh));
    try testing.expect(!renderer_mod.gizmoTextVisible(100, nan, "12345678", size, vw, vh));
    // …as does a coordinate so large it could not be narrowed to i32.
    try testing.expect(!renderer_mod.gizmoTextVisible(1e30, 100, "12345678", size, vw, vh));
    try testing.expect(!renderer_mod.gizmoTextVisible(-1e30, 100, "12345678", size, vw, vh));
}

test "GfxRenderer: a world-space text gizmo lands on its subject's screen pixel under camera pan+zoom" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();
    MockBackend.setScreenSize(800, 600);

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);

    // Pan + zoom off the default so the world→screen transform is genuinely
    // non-identity.
    const cam = renderer.getCamera();
    cam.x = 120;
    cam.y = 75;
    cam.zoom = 1.5;

    const wx: f32 = 100;
    const wy: f32 = 50;
    const draws = [_]core.GizmoDraw{.{
        .kind = .text,
        .x1 = wx,
        .y1 = wy,
        .color = 0xFF3366CC,
        .space = .world,
        .text = "entropy 7",
    }};
    renderer.renderGizmoDraws(&draws);

    try testing.expectEqual(@as(usize, 1), MockBackend.getTextCallCount());
    const call = MockBackend.getTextCalls()[0];

    // The recorded position is the SPRITE-FACING projection of the world coord
    // — `camera.worldToScreen`, the same ground truth the #314 rect regression
    // uses. Asserting the projected value (rather than the raw flipped world
    // coord a `beginMode2D` draw would record) is exactly what pins "projected
    // in the gizmo pass, then drawn in screen space".
    const expected = cam.worldToScreen(wx, wy);
    try testing.expectApproxEqAbs(expected.x, call.x, 1e-3);
    try testing.expectApproxEqAbs(expected.y, call.y, 1e-3);

    // Constant on-screen size: the 1.5× zoom must NOT scale the glyphs, which
    // it would if the text were submitted inside the camera transform.
    try testing.expectEqual(renderer_mod.gizmo_text_size, call.size);

    // `color` is honoured, unpacked from packed ARGB like every other arm.
    try testing.expectEqual(@as(u8, 0x33), call.color.r);
    try testing.expectEqual(@as(u8, 0x66), call.color.g);
    try testing.expectEqual(@as(u8, 0xCC), call.color.b);
    try testing.expectEqual(@as(u8, 0xFF), call.color.a);
}

test "GfxRenderer: a world-space text gizmo outside the viewport is culled, not clamped" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();
    MockBackend.setScreenSize(800, 600);

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);

    // Two labels: one at the camera's centre, one far off to the left. Without
    // the cull the second one still reaches the backend — and a character-cell
    // debug pass would clamp its negative column to 0 and stack it in the
    // corner on top of the first.
    const draws = [_]core.GizmoDraw{
        .{ .kind = .text, .x1 = 0, .y1 = 0, .space = .world, .text = "here" },
        .{ .kind = .text, .x1 = -100_000, .y1 = 0, .space = .world, .text = "far away" },
    };
    renderer.renderGizmoDraws(&draws);

    try testing.expectEqual(@as(usize, 1), MockBackend.getTextCallCount());
    // The survivor is the on-screen one, at a sane coordinate.
    const call = MockBackend.getTextCalls()[0];
    try testing.expect(call.x > -100 and call.x < 800);
}

test "GfxRenderer: a screen-space text gizmo is drawn verbatim, with no camera and no flip" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();
    MockBackend.setScreenSize(800, 600);

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);
    // Pan the camera: a `.screen` gizmo must be untouched by it.
    renderer.getCamera().setPosition(500, 400);

    const draws = [_]core.GizmoDraw{
        .{ .kind = .text, .x1 = 12, .y1 = 24, .space = .screen, .text = "fps 60" },
        // Off the right edge of an 800-wide screen — culled by the same
        // predicate the world pass uses.
        .{ .kind = .text, .x1 = 900, .y1 = 24, .space = .screen, .text = "offscreen" },
    };
    renderer.renderGizmoDraws(&draws);

    try testing.expectEqual(@as(usize, 1), MockBackend.getTextCallCount());
    const call = MockBackend.getTextCalls()[0];
    try testing.expectEqual(@as(f32, 12), call.x);
    try testing.expectEqual(@as(f32, 24), call.y);
}

test "GfxRenderer: an empty text gizmo submits nothing" {
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();
    MockBackend.setScreenSize(800, 600);

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);

    const draws = [_]core.GizmoDraw{
        .{ .kind = .text, .x1 = 10, .y1 = 10, .space = .screen, .text = "" },
        .{ .kind = .text, .x1 = 10, .y1 = 10, .space = .world, .text = "" },
    };
    renderer.renderGizmoDraws(&draws);

    try testing.expectEqual(@as(usize, 0), MockBackend.getTextCallCount());
}

test "GfxRenderer: text gizmos obey the same per-camera pass rules as the line arm (no filter bypass)" {
    // gfx applies NO enable/category/group filtering of its own — labelle-engine
    // drops a disabled category before the draw ever reaches `renderGizmoDraws`
    // (`GizmoState.draw*WithCategory`). The filtering gfx *does* own is which
    // cameras a world gizmo is painted through (#226 / #303), and text must not
    // get a private path around it: one pass per split-screen pane, exactly like
    // the line arm.
    MockBackend.initMock(testing.allocator);
    defer MockBackend.deinitMock();
    MockBackend.setScreenSize(800, 600);

    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();
    renderer.setScreenHeight(600);

    renderer.getCameraManager().setupSplitScreen(.vertical_split);

    const draws = [_]core.GizmoDraw{
        .{ .kind = .line, .x1 = 0, .y1 = 0, .x2 = 50, .y2 = 50, .space = .world },
        .{ .kind = .text, .x1 = 0, .y1 = 0, .space = .world, .category = 7, .text = "hp" },
    };
    renderer.renderGizmoDraws(&draws);

    try testing.expectEqual(@as(usize, 2), MockBackend.getCameraPasses().len);
    try testing.expectEqual(@as(usize, 2), MockBackend.getLineCallCount());
    // Same count as the line: drawn once per pane, never more, never fewer.
    try testing.expectEqual(@as(usize, 2), MockBackend.getTextCallCount());
}

test "gizmoTextExtent: a multi-line label is as tall as its rows and as wide as its longest" {
    // A backend's drawText may render newline-separated rows, and GizmoDraw.text
    // has no single-line restriction — so a fixed one-row height would cull a
    // label whose later rows are on-screen.
    const e = renderer_mod.gizmoTextExtent("ab\ncdef\ng", 10);
    try testing.expectEqual(@as(f32, 40), e.w); // longest row is "cdef"
    try testing.expectEqual(@as(f32, 30), e.h); // three rows
}

test "gizmoTextVisible: keeps a multi-line label whose later rows are on-screen" {
    const size: f32 = 10;
    const vw: f32 = 800;
    const vh: f32 = 600;
    const three_rows = "aa\nbb\ncc"; // 30 px tall

    // Top-left sits 15 px above the viewport: row 1 is off-screen, rows 2-3
    // are not. A single-row extent would have discarded the whole draw.
    try testing.expect(renderer_mod.gizmoTextVisible(100, -15, three_rows, size, vw, vh));

    // Far enough up that even the last row clears the top edge.
    try testing.expect(!renderer_mod.gizmoTextVisible(100, -31, three_rows, size, vw, vh));

    // A single-row label at the same offset is correctly still culled.
    try testing.expect(!renderer_mod.gizmoTextVisible(100, -15, "aa", size, vw, vh));
}

// ── Font seam at the text draw (gfx#348/#349, labelle-engine#845) ───────────
//
// `drawTextEntry` is the only place a `TextVisual.font` can become pixels, and
// until labelle-core#75 grew an optional font-aware text draw it could not: the id was
// read here and then DROPPED, because the contract's only text decl
// (`drawText`, REQUIRED) takes no font. These drive the REAL draw leaf against
// the two backend shapes that exist — a wrapper that declares
// `drawTextWithFont` and one that doesn't (every backend shipping today) —
// the same way the engine's tests gate on renderer shape.

/// What reached the backend, for both stand-in wrappers below.
const TextDrawLog = struct {
    plain_calls: u32 = 0,
    font_calls: u32 = 0,
    last_text: []const u8 = "",
    last_x: f32 = 0,
    last_y: f32 = 0,
    last_size: f32 = 0,
    last_r: u8 = 0,
    last_a: u8 = 0,
    /// Handle the font-aware decl received. `null` covers both "not called" and
    /// "called with no font"; `font_calls` separates them.
    last_font: ?u32 = null,
};

threadlocal var text_log: TextDrawLog = .{};

const TestTextColor = struct { r: u8 = 0, g: u8 = 0, b: u8 = 0, a: u8 = 0 };

/// Stands in for `Backend(Impl)` of a backend that DOES declare the optional
/// font-aware text draw. Shaped like the wrapper, not the raw `Impl`, because
/// that is what the draw leaf calls through.
const FontAwareWrapper = struct {
    pub const Color = TestTextColor;

    pub fn drawText(text: [:0]const u8, x: f32, y: f32, size: f32, tint: Color) void {
        text_log.plain_calls += 1;
        record(text, x, y, size, tint);
    }

    pub fn drawTextWithFont(
        text: [:0]const u8,
        x: f32,
        y: f32,
        size: f32,
        tint: Color,
        font: ?u32,
    ) void {
        text_log.font_calls += 1;
        record(text, x, y, size, tint);
        text_log.last_font = font;
    }

    fn record(text: [:0]const u8, x: f32, y: f32, size: f32, tint: Color) void {
        text_log.last_text = text;
        text_log.last_x = x;
        text_log.last_y = y;
        text_log.last_size = size;
        text_log.last_r = tint.r;
        text_log.last_a = tint.a;
    }
};

/// Stands in for the wrapper of a backend WITHOUT the optional decl — the state
/// of every backend today, and of any labelle-core older than the font seam.
const PlainWrapper = struct {
    pub const Color = TestTextColor;

    pub fn drawText(text: [:0]const u8, x: f32, y: f32, size: f32, tint: Color) void {
        FontAwareWrapper.drawText(text, x, y, size, tint);
    }
};

/// A real engine instantiation, purely to borrow its REAL entry types.
const TextTestEngine = RetainedEngineWith(MockBackend, DefaultLayers);

/// The real draw leaves, bound to real entry types and a stand-in wrapper.
fn textDrawHelpers(comptime Wrapper: type) type {
    return gfx.retained_draw_mod.DrawHelpers(struct {
        pub const BackendType = Wrapper;
        pub const SpriteEntry = TextTestEngine.SpriteEntry;
        pub const ShapeEntry = TextTestEngine.ShapeEntry;
        pub const TextEntry = TextTestEngine.TextEntry;
    });
}

fn textEntryWithFont(font: gfx.FontId) TextTestEngine.TextEntry {
    return .{
        .visual = .{
            .font = font,
            .text = "score",
            .size = 24,
            .color = .{ .r = 200, .g = 10, .b = 10, .a = 255 },
        },
        .position = .{ .x = 12, .y = 34 },
    };
}

test "font seam: a backend WITH the decl receives the visual's font" {
    text_log = .{};
    const entry = textEntryWithFont(.from(7));
    textDrawHelpers(FontAwareWrapper).drawTextEntry(&entry);

    // The whole point: the id survives the call it used to die at.
    try testing.expectEqual(@as(u32, 1), text_log.font_calls);
    try testing.expectEqual(@as(u32, 0), text_log.plain_calls);
    try testing.expectEqual(@as(?u32, 7), text_log.last_font);
    // ...carrying exactly the geometry/colour the plain draw would have.
    try testing.expectEqualStrings("score", text_log.last_text);
    try testing.expectEqual(@as(f32, 12), text_log.last_x);
    try testing.expectEqual(@as(f32, 34), text_log.last_y);
    try testing.expectEqual(@as(f32, 24), text_log.last_size);
    try testing.expectEqual(@as(u8, 200), text_log.last_r);
}

test "font seam: no font means the plain drawText, even on a font-aware backend" {
    text_log = .{};
    const entry = textEntryWithFont(.invalid);
    textDrawHelpers(FontAwareWrapper).drawTextEntry(&entry);

    try testing.expectEqual(@as(u32, 1), text_log.plain_calls);
    try testing.expectEqual(@as(u32, 0), text_log.font_calls);
}

test "font seam: a backend WITHOUT the decl still draws, font or no font" {
    const Draw = textDrawHelpers(PlainWrapper);

    text_log = .{};
    const plain_entry = textEntryWithFont(.invalid);
    Draw.drawTextEntry(&plain_entry);
    const no_font = text_log;

    text_log = .{};
    const font_entry = textEntryWithFont(.from(7));
    Draw.drawTextEntry(&font_entry);
    const with_font = text_log;

    // Both take the required `drawText`, and a font on the visual changes
    // NOTHING about the call: a backend that hasn't implemented the seam isn't
    // broken by it, it just keeps rendering its built-in font.
    try testing.expectEqual(@as(u32, 1), no_font.plain_calls);
    try testing.expectEqual(@as(u32, 1), with_font.plain_calls);
    try testing.expectEqual(@as(u32, 0), with_font.font_calls);
    try testing.expectEqual(no_font.last_x, with_font.last_x);
    try testing.expectEqual(no_font.last_y, with_font.last_y);
    try testing.expectEqual(no_font.last_size, with_font.last_size);
    try testing.expectEqual(no_font.last_r, with_font.last_r);
    try testing.expectEqual(no_font.last_a, with_font.last_a);
    try testing.expectEqualStrings(no_font.last_text, with_font.last_text);
}

test "font seam: the no-font path is byte-identical across both backend shapes" {
    // The compatibility guarantee, spelled out: for a text visual with no font,
    // a font-aware backend and a plain one receive the very same `drawText`.
    const entry = textEntryWithFont(.invalid);

    text_log = .{};
    textDrawHelpers(FontAwareWrapper).drawTextEntry(&entry);
    const aware = text_log;

    text_log = .{};
    textDrawHelpers(PlainWrapper).drawTextEntry(&entry);
    const plain = text_log;

    try testing.expectEqual(aware.plain_calls, plain.plain_calls);
    try testing.expectEqual(aware.font_calls, plain.font_calls);
    try testing.expectEqual(aware.last_x, plain.last_x);
    try testing.expectEqual(aware.last_y, plain.last_y);
    try testing.expectEqual(aware.last_size, plain.last_size);
    try testing.expectEqual(aware.last_r, plain.last_r);
    try testing.expectEqual(aware.last_a, plain.last_a);
    try testing.expectEqualStrings(aware.last_text, plain.last_text);
}

// ── framebufferSize / designSize (labelle-gfx#353) ──────────────────
//
// The two spaces only diverge on a backend that letterboxes a FIXED
// canvas, so `FitBackend` is the one that can tell the accessors apart:
// its `getScreenWidth` reports the design canvas and its `physicalWidth`
// the surface, exactly as bgfx does. Asserting against `MockBackend`
// alone would be vacuous — it has no distinction, so both accessors
// return the same number whichever branch ran.

test "GfxRenderer: designSize reports the design canvas, not the surface" {
    const Renderer = GfxRenderer(FitBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    fitResetState(1024, 768, 900, 1200);

    const design = renderer.designSize();
    try testing.expectEqual(@as(f32, 1024), design.width);
    try testing.expectEqual(@as(f32, 768), design.height);
}

test "GfxRenderer: framebufferSize reports the physical surface, not the canvas" {
    const Renderer = GfxRenderer(FitBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    fitResetState(1024, 768, 900, 1200);

    const fb = renderer.framebufferSize();
    try testing.expectEqual(@as(f32, 900), fb.width);
    try testing.expectEqual(@as(f32, 1200), fb.height);

    // The branch is identified by the two DIVERGING, not by either value
    // alone: a backend whose surface happened to equal its canvas would
    // pass this whichever accessor the renderer had called.
    const design = renderer.designSize();
    try testing.expect(fb.width != design.width);
    try testing.expect(fb.height != design.height);
}

test "GfxRenderer: framebufferSize tracks a surface change rather than caching" {
    // The surface changes under the game without asking — browser resize,
    // Android orientation flip, foldable unfold. A cached read is how a
    // stale backbuffer ends up scaled by the compositor.
    const Renderer = GfxRenderer(FitBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    fitResetState(1024, 768, 1024, 768);
    try testing.expectEqual(@as(f32, 768), renderer.framebufferSize().height);

    fitResetState(1024, 768, 900, 1200);
    try testing.expectEqual(@as(f32, 1200), renderer.framebufferSize().height);
    // The canvas did NOT move with it.
    try testing.expectEqual(@as(f32, 768), renderer.designSize().height);
}

test "GfxRenderer: the two sizes derive the letterbox a screen layer cannot reach" {
    // The reason these accessors exist. `.screen` layers are aspect-fit
    // into the design band while `screen_fill` covers the framebuffer, so
    // content authored at the canvas bottom stops short of the real
    // bottom by this much.
    //
    // The strip has TWO sizes and mixing them up is the easy mistake —
    // this test pins both. On screen it is 262.5 physical px, which is
    // what a screenshot of the live FP web build measures at this exact
    // viewport (clouds ended 262px above the bottom edge). In DESIGN
    // units, the space `Position` is authored in, the same strip is
    // 298.67 — bigger by exactly 1/fit. Anything repositioning a sprite
    // wants the design figure; anything measuring a capture wants the
    // physical one.
    const Renderer = GfxRenderer(FitBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    fitResetState(1024, 768, 900, 1200);

    const fb = renderer.framebufferSize();
    const design = renderer.designSize();
    const fit = @min(fb.width / design.width, fb.height / design.height);

    const letterbox_physical = (fb.height - design.height * fit) / 2.0;
    try testing.expectApproxEqAbs(@as(f32, 262.5), letterbox_physical, 0.5);

    const letterbox_design = (fb.height / fit - design.height) / 2.0;
    try testing.expectApproxEqAbs(@as(f32, 298.67), letterbox_design, 0.5);

    // Same strip, two spaces — the relationship, not two loose numbers.
    try testing.expectApproxEqAbs(letterbox_physical / fit, letterbox_design, 0.5);
}

test "GfxRenderer: a backend with no design/physical split reports one size for both" {
    // MockBackend defines neither `physicalWidth` nor a separate canvas:
    // its window IS its canvas (the SDL shape). Both accessors
    // must agree, and the letterbox derived from them must be zero.
    const Renderer = GfxRenderer(MockBackend, DefaultLayers, u32);
    var renderer = Renderer.init(testing.allocator);
    defer renderer.deinit();

    MockBackend.setScreenSize(1280, 720);
    defer MockBackend.setScreenSize(800, 600);

    const fb = renderer.framebufferSize();
    const design = renderer.designSize();
    try testing.expectEqual(@as(f32, 1280), fb.width);
    try testing.expectEqual(fb.width, design.width);
    try testing.expectEqual(fb.height, design.height);

    const fit = @min(fb.width / design.width, fb.height / design.height);
    try testing.expectEqual(@as(f32, 0), (fb.height / fit - design.height) / 2.0);
}
