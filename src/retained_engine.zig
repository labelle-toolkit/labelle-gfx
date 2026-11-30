const std = @import("std");
const shader_mod = @import("shader_material.zig");
const backend_mod = @import("backend.zig");
const visual_types_mod = @import("visual_types.zig");
const types = @import("types.zig");
const layer_mod = @import("layer.zig");
const visuals_mod = @import("visuals.zig");
const spatial_grid = @import("spatial_grid");
const tilemap_mod = @import("tilemap");
const bounds_mod = @import("retained_engine/bounds.zig");
const draw_mod = @import("retained_engine/draw.zig");
const post_fx_mod = @import("post_fx.zig");

/// Viewport rectangle (engine coordinate space) used to cull off-screen
/// entities. Stored axis-aligned; `x,y` is the top-left corner.
pub const CullRect = spatial_grid.Rect;

/// Default uniform-grid cell size (engine units). Tuned for typical
/// sprite sizes — entities up to ~256 px land in a single cell, so a
/// 1080p viewport touches roughly a 9×6 block of cells.
const DEFAULT_CELL_SIZE: f32 = 256.0;

/// Creates a retained-mode rendering engine parameterized by backend and layer enum.
/// The backend provides the actual draw calls; this engine manages entity state,
/// dirty tracking, and render ordering.
pub fn RetainedEngineWith(comptime BackendImpl: type, comptime LayerEnum: type) type {
    const B = backend_mod.Backend(BackendImpl);
    const VTypes = visual_types_mod.VisualTypes(LayerEnum);
    const layer_values = @typeInfo(LayerEnum).@"enum".field_values;

    return struct {
        const Self = @This();

        pub const BackendType = B;
        pub const Layer = LayerEnum;

        /// Tilemap draw-pass renderer bound to this engine's backend
        /// (T2 Phase 1). The tilemap pass is immediate-mode and does NOT
        /// participate in the retained entity/dirty-tracking model: the
        /// ENGINE orchestrates pass ordering by invoking
        /// `TileMapRenderer.drawAllLayers(...)` each frame AFTER
        /// `render()` (post-sprite; Z-interleaving with entities is T3).
        /// Tileset textures resolve through the caller-supplied
        /// `TileMapRenderer.TextureResolver` seam so the engine can route
        /// them through the same texture path sprites use.
        pub const TileMapRenderer = tilemap_mod.TileMapRendererWith(B);

        /// Full-screen post-fx pass-stack driver (labelle-gfx#305) bound to this
        /// engine's backend. Instantiated once here; the `post_fx` field holds
        /// the live stack + ping-pong targets.
        pub const PostFx = post_fx_mod.PostFxDriver(BackendImpl);
        pub const SpriteVisual = VTypes.SpriteVisual;
        pub const ShapeVisual = VTypes.ShapeVisual;
        pub const TextVisual = VTypes.TextVisual;
        pub const EntityId = types.EntityId;
        pub const Color = types.Color;
        pub const Position = types.Position;
        pub const Pivot = types.Pivot;
        pub const TextureId = types.TextureId;
        pub const BackendTextureId = types.BackendTextureId;

        // World-space layers are camera-transformed and therefore
        // cullable; screen-space layers are pinned and always drawn.
        fn isWorldLayer(layer: LayerEnum) bool {
            return layer.config().space == .world;
        }

        // Entry types are `pub` so the extracted `bounds` / `draw`
        // sub-modules can reach them via `Self.SpriteEntry` etc. They
        // remain internal in practice — not re-exported by the facade.
        pub const SpriteEntry = struct {
            visual: SpriteVisual,
            position: Position,
        };

        pub const ShapeEntry = struct {
            visual: ShapeVisual,
            position: Position,
        };

        pub const TextEntry = struct {
            visual: TextVisual,
            position: Position,
        };

        // Cull-AABB and per-visual draw helpers live in sibling
        // sub-modules, instantiated against this concrete engine type.
        const Bounds = bounds_mod.CullBounds(Self);
        const Draw = draw_mod.DrawHelpers(Self);

        /// Loaded texture info — maps TextureId to backend texture + dimensions.
        /// Public so the `GfxRenderer` wrapper can forward `getTextureInfo`
        /// without re-declaring the type.
        pub const TextureInfo = struct {
            backend_texture: B.Texture,
            width: f32,
            height: f32,
            /// False once `invalidateTexture` has dropped the handle: the
            /// GPU context that owned `backend_texture` is gone (Android
            /// TERM_WINDOW), so the value is a dead number that must be
            /// neither sampled nor passed to `B.unloadTexture`. The entry
            /// itself stays registered so the key survives the outage and
            /// `replaceTexture` can re-arm it (labelle-engine#820).
            gpu_resident: bool = true,
        };

        pub const Grid = spatial_grid.SpatialGrid(u32);

        /// Cached entity AABB used to keep the spatial grid in sync — the
        /// grid's `remove`/`update` need the *old* bounds, which the
        /// public mutation API does not pass in. Only entities with at
        /// least one world-space visual have an entry here.
        const BoundsEntry = struct {
            bounds: CullRect,
        };

        /// First key `mintTextureKey` hands out, and the boundary that
        /// splits `textures` into two non-overlapping halves:
        ///
        ///   - `>= TEXTURE_KEY_BASE` — minted here, by `loadTexture`,
        ///     `loadTextureFromMemory` and `createDynamicTexture`.
        ///   - `<  TEXTURE_KEY_BASE` — chosen by the caller and handed to
        ///     `registerCatalogTexture` (the asset catalog's image slots,
        ///     via the assembler-emitted `ImageBackendAdapter`).
        ///
        /// `textures` is ONE map with those two writers, so the halves must
        /// stay disjoint. They used to overlap: the load paths keyed by the
        /// *backend* texture id (`TextureId.from(tex.id)`), a value gfx does
        /// not allocate and cannot bound — bgfx hands out small pool ids
        /// (1, 2, …), which collided head-on with the catalog's 0-based slot
        /// handles, and whichever registration lost sampled the other's
        /// pixels (labelle-toolkit/labelle-engine#813).
        ///
        /// Minting our own key is what actually makes them disjoint. An
        /// offset applied to the *catalog* side can't: sokol's `sg.Image.id`
        /// is `(gen_ctr << 16) | slot`, so with enough slot recycling it
        /// reaches any offset you pick (labelle-assembler#664 narrowed that
        /// to `gen_ctr == 256` but could not close it). Backend ids are no
        /// longer keys at all — they live only in `TextureInfo`.
        pub const TEXTURE_KEY_BASE: u32 = 1 << 31;

        allocator: std.mem.Allocator,
        sprites: std.AutoHashMap(u32, SpriteEntry),
        shapes: std.AutoHashMap(u32, ShapeEntry),
        texts: std.AutoHashMap(u32, TextEntry),
        /// Keyed by `TextureId` itself, not by a bare `u32` (#328). The two
        /// numbering spaces that share this map — gfx-minted keys and
        /// caller-registered catalog handles — are both `TextureId`s; a
        /// BACKEND id is a different type and cannot be used as a key by
        /// accident.
        textures: std.AutoHashMap(TextureId, TextureInfo),
        /// Next key `mintTextureKey` returns. Monotonic; never 0, so a
        /// minted id is never `TextureId.invalid`.
        next_texture_key: u32,
        screen_width: f32,
        screen_height: f32,
        clear_color: Color,

        // -- Spatial culling state --
        //
        // `grid` indexes every entity by an axis-aligned bounding box in
        // the engine's own (screen-flipped) coordinate space — the same
        // space `entry.position` lives in. `entity_bounds` caches each
        // entity's last-indexed AABB so mutations can remove the stale
        // entry. When `cull_viewport` is null the renderer keeps its
        // original linear behaviour (no functional change); when set,
        // world-space layers render only entities the grid query returns.
        grid: Grid,
        entity_bounds: std.AutoHashMap(u32, BoundsEntry),
        cull_viewport: ?CullRect = null,
        cull_scratch: std.ArrayListUnmanaged(u32) = .empty,
        /// Reusable z-sort buffer for the per-layer sprite/shape draws. Grows to
        /// fit the visible set so no drawable is ever dropped (issue #685: a
        /// fixed cap here silently dropped sprites past the limit, and because
        /// collection order shifts frame to frame the dropped set changed each
        /// frame → blinking). `clearRetainingCapacity` keeps the backing store
        /// across frames, so steady state allocates nothing. Shared by the
        /// sprite + shape passes, which run sequentially per layer.
        sort_scratch: std.ArrayListUnmanaged(SortEntry) = .empty,
        // Set when a `grid.insert` fails (OOM): the grid is then missing
        // at least one entity, so a viewport query would silently drop
        // its draw. While set, `cullCandidates` forces the full linear
        // scan. Cleared only by a complete, successful grid rebuild
        // (see `rebuildGrid`) or by `clearEntities`/`init`.
        grid_incomplete: bool = false,

        /// Full-screen post-fx pass stack + driver (labelle-gfx#305, RFC §2.4).
        /// `render()` drives its ping-pong; the runtime API
        /// (`setPostFx`/`pushPostPass`/`clearPostFx`) mutates the stack. Default
        /// `.{}` is an EMPTY stack → the zero-cost straight-to-backbuffer path
        /// (no render targets are ever allocated until a pass is added on a
        /// backend that implements the post-fx seams).
        post_fx: PostFx = .{},

        shader_materials: std.AutoHashMapUnmanaged(shader_mod.Id, shader_mod.References) = .{},
        pub const ShaderMaterialDescriptor = shader_mod.Descriptor;
        pub const ShaderMaterialId = shader_mod.Id;

        pub fn shaderMaterialSupported(_: *const Self) bool {
            return B.shaderMaterialSupported();
        }

        pub fn createShaderMaterial(self: *Self, desc: ShaderMaterialDescriptor) anyerror!ShaderMaterialId {
            if (!self.shaderMaterialSupported()) return error.Unsupported;
            if (desc.textures.len > shader_mod.contract.MAX_TEXTURES) return error.CapacityExceeded;
            var bindings: [shader_mod.contract.MAX_TEXTURES]shader_mod.contract.TextureBinding = undefined;
            for (desc.textures, 0..) |binding, i| bindings[i] = .{
                .name = binding.name,
                .texture = self.nativeTextureId(binding.texture) orelse return error.InvalidTexture,
                .sampler = binding.sampler,
            };
            const native: shader_mod.contract.Descriptor = .{
                .version = desc.version,
                .label = desc.label,
                .shaders = desc.shaders,
                .parameters = desc.parameters,
                .textures = bindings[0..desc.textures.len],
                .blend = desc.blend,
            };
            try shader_mod.contract.validateDescriptor(native);
            var refs: shader_mod.References = .{};
            errdefer refs.deinit(self.allocator);
            for (desc.textures, 0..) |binding, i| {
                refs.bindings[i] = .{ .name = try self.allocator.dupe(u8, binding.name), .texture = binding.texture };
                refs.len += 1;
            }
            // The descriptor is borrowed for this call only, so the declared
            // parameter shapes are copied now; `setShaderParameter` validates
            // against this copy.
            for (desc.parameters, 0..) |parameter, i| {
                refs.parameters[i] = .{
                    .name = try self.allocator.dupe(u8, parameter.name),
                    .kind = parameter.kind,
                    .count = parameter.count,
                };
                refs.parameter_len += 1;
            }
            try self.shader_materials.ensureUnusedCapacity(self.allocator, 1);
            const id = try B.createShaderMaterial(native);
            // `.none` is the contract's "absent" sentinel and is what an
            // all-zero `Material` carries; a backend must never hand it back as
            // a live handle. Refuse it rather than register a material that
            // every `.none` sprite would then alias.
            if (id == .none) return error.InvalidHandle;
            const slot = self.shader_materials.getOrPutAssumeCapacity(id);
            // A backend that reissues a live id has violated the generational
            // handle rule; keep OUR side consistent (and leak-free) by retiring
            // the entry it just replaced instead of overwriting it in place.
            if (slot.found_existing) slot.value_ptr.deinit(self.allocator);
            slot.value_ptr.* = refs;
            return id;
        }

        /// Push a new value for a declared parameter.
        ///
        /// Reaches the backend IMMEDIATELY and deliberately does NOT mark the
        /// entity dirty: parameter state lives on the material, not on the
        /// sprite, so an animated value is visible on the next frame with the
        /// transform and material identity unchanged. (The retired pixel-water
        /// store achieved the same thing by re-resolving its payload on every
        /// submission; here the value simply never passes through the visual.)
        ///
        /// Shape and finiteness are checked BEFORE anything is forwarded, so a
        /// rejected update never half-applies — the exact bug the water store
        /// shipped (success returned while a persistent NaN was stored).
        pub fn setShaderParameter(self: *Self, id: ShaderMaterialId, name: []const u8, values: []const f32) anyerror!void {
            if (!self.shaderMaterialSupported()) return error.Unsupported;
            const refs = self.shader_materials.getPtr(id) orelse return error.InvalidHandle;
            const declared = refs.parameter(name) orelse return error.UnknownParameter;
            try shader_mod.contract.validateParameter(declared, values);
            try B.setShaderParameter(id, name, values);
        }

        pub fn setShaderTexture(self: *Self, id: ShaderMaterialId, name: []const u8, texture: TextureId) anyerror!void {
            if (!self.shaderMaterialSupported()) return error.Unsupported;
            const refs = self.shader_materials.getPtr(id) orelse return error.InvalidHandle;
            for (refs.bindings[0..refs.len]) |*binding| {
                if (!std.mem.eql(u8, binding.name, name)) continue;
                try B.setShaderTexture(id, name, self.nativeTextureId(texture) orelse return error.InvalidTexture);
                binding.texture = texture;
                return;
            }
            return error.UnknownTexture;
        }

        pub fn destroyShaderMaterial(self: *Self, id: ShaderMaterialId) void {
            if (self.shader_materials.fetchRemove(id)) |entry| {
                var refs = entry.value;
                refs.deinit(self.allocator);
                B.destroyShaderMaterial(id);
            }
        }

        /// Destroy every live material through the backend. Call while the
        /// GPU context is still alive (orderly teardown); for the context-
        /// already-gone case use `invalidateShaderMaterials` instead.
        pub fn clearShaderMaterials(self: *Self) void {
            while (self.shader_materials.count() != 0) {
                var it = self.shader_materials.keyIterator();
                self.destroyShaderMaterial(it.next().?.*);
            }
        }

        /// Drop gfx's record of `id` WITHOUT touching the backend — the
        /// material counterpart of a texture entry going `gpu_resident =
        /// false`. Afterwards the id resolves to nothing (`InvalidHandle`
        /// on every setter, plain-sprite fallback in the draw pass) and a
        /// later `destroyShaderMaterial(id)` is a no-op, so a handle that
        /// died with its surface can never reach the backend destructor —
        /// which on the dead context is UB, and after re-init would free
        /// whatever live material was recycled into that slot.
        fn forgetShaderMaterial(self: *Self, id: ShaderMaterialId) void {
            if (self.shader_materials.fetchRemove(id)) |entry| {
                var refs = entry.value;
                refs.deinit(self.allocator);
            }
        }

        /// Surface-loss counterpart of `clearShaderMaterials`: the GPU
        /// context that owned every material is already gone, so forget
        /// ALL of them without issuing a single backend destroy. Every
        /// outstanding `ShaderMaterialId` is invalid from here on (the
        /// contract's "renderer teardown invalidates all IDs"); it is the
        /// engine's job to notice and recreate on `surfaceRestored`. Also
        /// what a material with NO texture bindings needs, since the
        /// per-texture `invalidateTexture` path never sees it.
        pub fn invalidateShaderMaterials(self: *Self) void {
            while (self.shader_materials.count() != 0) {
                var it = self.shader_materials.keyIterator();
                self.forgetShaderMaterial(it.next().?.*);
            }
        }

        /// How a dependent material is retired when its texture goes away —
        /// the same split `TextureInfo.gpu_resident` encodes for textures.
        const ShaderRetire = enum {
            /// The context is alive (plain unload / content swap / catalog
            /// slot recycle): free the GPU resource through the backend.
            destroy,
            /// The context is gone (`invalidateTexture`): drop bookkeeping
            /// only, never call into the backend.
            forget,
        };

        /// TextureId is the identity; replacing/freeing its backing slot retires
        /// dependent materials before any backend slot can be reused.
        fn invalidateShaderTexture(self: *Self, texture: TextureId, how: ShaderRetire) void {
            outer: while (true) {
                var it = self.shader_materials.iterator();
                while (it.next()) |entry| {
                    for (entry.value_ptr.bindings[0..entry.value_ptr.len]) |binding| {
                        if (binding.texture == texture) {
                            switch (how) {
                                .destroy => self.destroyShaderMaterial(entry.key_ptr.*),
                                .forget => self.forgetShaderMaterial(entry.key_ptr.*),
                            }
                            continue :outer;
                        }
                    }
                }
                break;
            }
        }

        pub const Config = struct {
            screen_width: f32 = 800,
            screen_height: f32 = 600,
            clear_color: Color = Color.black,
            /// Uniform-grid cell size for spatial culling. Larger cells
            /// mean fewer cells touched per query but more candidates
            /// per cell; the default suits typical 2D sprite sizes.
            cull_cell_size: f32 = DEFAULT_CELL_SIZE,
        };

        pub fn init(allocator: std.mem.Allocator, config: Config) Self {
            return .{
                .allocator = allocator,
                .sprites = std.AutoHashMap(u32, SpriteEntry).init(allocator),
                .shapes = std.AutoHashMap(u32, ShapeEntry).init(allocator),
                .texts = std.AutoHashMap(u32, TextEntry).init(allocator),
                .textures = std.AutoHashMap(TextureId, TextureInfo).init(allocator),
                .next_texture_key = TEXTURE_KEY_BASE,
                .screen_width = config.screen_width,
                .screen_height = config.screen_height,
                .clear_color = config.clear_color,
                .grid = Grid.init(allocator, config.cull_cell_size),
                .entity_bounds = std.AutoHashMap(u32, BoundsEntry).init(allocator),
            };
        }

        pub fn deinit(self: *Self) void {
            self.clearShaderMaterials();
            self.shader_materials.deinit(self.allocator);
            // Unload all textures from the backend
            var tex_iter = self.textures.iterator();
            while (tex_iter.next()) |entry| {
                // An invalidated entry's handle died with its surface;
                // destroying it on the new context is UB (or kills a
                // recycled slot). Only live handles go back to the backend.
                if (entry.value_ptr.gpu_resident) B.unloadTexture(entry.value_ptr.backend_texture);
            }
            self.textures.deinit();
            self.sprites.deinit();
            self.shapes.deinit();
            self.texts.deinit();
            self.grid.deinit();
            self.entity_bounds.deinit();
            self.cull_scratch.deinit(self.allocator);
            self.sort_scratch.deinit(self.allocator);
            self.post_fx.deinit();
        }

        // -- Post-fx stack runtime API (labelle-gfx#305, RFC §2.5) --
        //
        // A thin façade over `self.post_fx` (the driver). The static
        // `project.labelle` `.post_fx` seed (assembler codegen, Slice C) and
        // these runtime mutators feed the SAME stack; static is just the seed.
        // On a backend without the render-target/post-fx seams these still
        // mutate the stack, but `render()`'s driver stays a no-op (whole-stack
        // degradation, warn-once) — the mutators never fail.

        /// Replace the whole post-fx stack (e.g. seeding from `project.labelle`
        /// or swapping "retro mode" on/off). Passes beyond the driver's fixed
        /// cap are dropped.
        pub fn setPostFx(self: *Self, passes: []const post_fx_mod.PostPass) void {
            self.post_fx.setPostFx(passes);
        }

        /// Append one full-screen pass to the stack.
        pub fn pushPostPass(self: *Self, pass: post_fx_mod.PostPass) void {
            self.post_fx.pushPostPass(pass);
        }

        /// Empty the post-fx stack — back to the zero-cost straight-to-backbuffer
        /// path.
        pub fn clearPostFx(self: *Self) void {
            self.post_fx.clearPostFx();
        }

        /// Surface loss (labelle-gfx#364): forget the post-fx ping-pong
        /// targets WITHOUT destroying them — the context that owned them is
        /// gone. The stack is kept; targets are re-created against the
        /// restored context on the next post-fx frame. The engine calls this
        /// from `Game.surfaceLost`, next to `invalidateShaderMaterials`.
        pub fn invalidatePostFxTargets(self: *Self) void {
            self.post_fx.invalidateTargets();
        }

        /// Clear all entity visuals but keep textures loaded.
        /// Used by save/load to reset rendering state without
        /// destroying GPU textures that are expensive to reload.
        pub fn clearEntities(self: *Self) void {
            self.sprites.clearAndFree();
            self.shapes.clearAndFree();
            self.texts.clearAndFree();
            self.grid.deinit();
            self.grid = Grid.init(self.allocator, self.grid.cell_size);
            self.entity_bounds.clearAndFree();
            // The grid and the entity set are both empty and therefore
            // trivially consistent again.
            self.grid_incomplete = false;
        }

        // -- Spatial culling --

        /// Enable viewport culling: subsequent `render`/`renderLayer`
        /// calls draw only entities whose bounding box overlaps
        /// `viewport`. The rectangle is in the engine's coordinate
        /// space (same as positions passed to `createSprite` etc.).
        ///
        /// This is a pure acceleration — the set of drawn entities is
        /// identical to a linear viewport test; the spatial grid only
        /// narrows the candidates the renderer has to consider.
        pub fn setCullViewport(self: *Self, viewport: CullRect) void {
            self.cull_viewport = viewport;
        }

        /// Disable viewport culling — restores the original behaviour
        /// of rendering every entity on each layer.
        pub fn clearCullViewport(self: *Self) void {
            self.cull_viewport = null;
        }

        /// Number of grid cells currently holding at least one entity.
        /// Exposed for tests / diagnostics.
        pub fn occupiedCellCount(self: *const Self) usize {
            return self.grid.occupiedCellCount();
        }

        // Cull AABB for an entity. The box must match what the renderer
        // actually draws — the renderer positions each visual kind by a
        // different anchor (sprites by a pivot, rectangles/text by their
        // top-left, circles by their centre), so a box that simply
        // centres on `position` would be offset from the real footprint
        // and could clip a still-visible entity. The `*Bounds` helpers
        // (in `retained_engine/bounds.zig`) reproduce each visual's draw
        // geometry, including rotation, so the grid box is a tight
        // superset of the rendered quad. A superset is always safe for
        // culling (it can only keep an extra entity, never drop a
        // visible one). They are re-bound here as thin aliases so the
        // engine body keeps calling `self.spriteBounds(...)` etc.
        const rotatedAabb = Bounds.rotatedAabb;
        const spriteBounds = Bounds.spriteBounds;
        const shapeBounds = Bounds.shapeBounds;
        const textBounds = Bounds.textBounds;
        const rectUnion = Bounds.rectUnion;

        // Recompute the spatial-grid entry for `id` from whatever
        // visuals it currently owns. The engine permits one entity id
        // to carry a sprite, a shape and a text at once, and those
        // visuals may sit on *different* layers — some world-space,
        // some screen-space.
        //
        // The grid only matters for world-space visuals (screen-space
        // ones are pinned and always drawn). Cullability is therefore
        // decided *per visual kind*, not per entity: the indexed AABB
        // is the union of only the entity's world-space visual boxes,
        // and an entity is placed in the grid as long as it has at
        // least one such visual. A previous version marked the whole
        // id non-cullable if *any* visual was screen-space, which made
        // its world-space visuals vanish under culling — the
        // renderer's world-layer pass only draws ids the grid returns.
        fn reindexEntity(self: *Self, id: u32) void {
            var bounds: ?CullRect = null;
            if (self.sprites.get(id)) |e| {
                if (isWorldLayer(e.visual.layer)) {
                    const b = self.spriteBounds(&e);
                    bounds = if (bounds) |cur| rectUnion(cur, b) else b;
                }
            }
            if (self.shapes.get(id)) |e| {
                if (isWorldLayer(e.visual.layer)) {
                    const b = shapeBounds(&e);
                    bounds = if (bounds) |cur| rectUnion(cur, b) else b;
                }
            }
            if (self.texts.get(id)) |e| {
                if (isWorldLayer(e.visual.layer)) {
                    const b = textBounds(&e);
                    bounds = if (bounds) |cur| rectUnion(cur, b) else b;
                }
            }
            if (bounds) |b| {
                self.indexEntity(id, b);
            } else {
                self.unindexEntity(id);
            }
        }

        // Insert or move an entity in the spatial grid, replacing any
        // previously-indexed AABB for the same id.
        fn indexEntity(self: *Self, id: u32, bounds: CullRect) void {
            const gop = self.entity_bounds.getOrPut(id) catch {
                // The bounds map could not grow (OOM): this id has no
                // tracked AABB and is therefore absent from the grid.
                // A viewport query would silently drop its draw, so
                // flag the grid as incomplete — `cullCandidates` sees
                // the flag and falls back to the full linear scan
                // until a later `rebuildGrid` succeeds. This mirrors
                // the `grid.insert` OOM path below.
                self.grid_incomplete = true;
                return;
            };
            if (gop.found_existing) {
                self.grid.remove(id, gop.value_ptr.bounds);
            }
            gop.value_ptr.* = .{ .bounds = bounds };
            self.grid.insert(id, bounds) catch {
                // Insert failed (OOM): drop the stale cache entry so a
                // later reindex does not try to `remove` a box that was
                // never inserted, and flag the grid as incomplete. The
                // entity is now absent from the grid, so a viewport
                // query would silently drop its draw — `cullCandidates`
                // sees the flag and falls back to the full linear scan
                // until a later `rebuildGrid` reinserts everything.
                _ = self.entity_bounds.remove(id);
                self.grid_incomplete = true;
            };
        }

        // Attempt to rebuild the entire spatial grid. Called when the
        // grid is known to be missing entities (a prior `grid.insert`
        // or `entity_bounds.getOrPut` hit OOM).
        //
        // The rebuild reindexes from the *authoritative* entity maps
        // (`sprites`/`shapes`/`texts`), NOT from the `entity_bounds`
        // cache. An OOM in `indexEntity` drops the affected id from
        // `entity_bounds` entirely, so rebuilding from that cache
        // alone would leave the dropped entity permanently missing
        // while still clearing the incomplete flag — silently losing
        // its draw. Replaying `reindexEntity` over the real entity set
        // recovers those ids.
        //
        // `grid_incomplete` is optimistically cleared up front; any
        // `indexEntity` call that OOMs again during the replay sets it
        // back to `true`, so on exit the flag is `true` iff the grid
        // is still missing at least one entity and the renderer keeps
        // using the linear fallback.
        fn rebuildGrid(self: *Self) void {
            self.grid.deinit();
            self.grid = Grid.init(self.allocator, self.grid.cell_size);
            self.entity_bounds.clearRetainingCapacity();
            self.grid_incomplete = false;
            // One entity id may carry a sprite, a shape and/or a text;
            // `reindexEntity` unions all of its world-space visuals, so
            // each id must be reindexed exactly once. Reindex on the
            // first map that owns the id and skip it on the others.
            var sprite_it = self.sprites.keyIterator();
            while (sprite_it.next()) |id| self.reindexEntity(id.*);
            var shape_it = self.shapes.keyIterator();
            while (shape_it.next()) |id| {
                if (self.sprites.contains(id.*)) continue;
                self.reindexEntity(id.*);
            }
            var text_it = self.texts.keyIterator();
            while (text_it.next()) |id| {
                if (self.sprites.contains(id.*)) continue;
                if (self.shapes.contains(id.*)) continue;
                self.reindexEntity(id.*);
            }
        }

        fn unindexEntity(self: *Self, id: u32) void {
            if (self.entity_bounds.fetchRemove(id)) |kv| {
                self.grid.remove(id, kv.value.bounds);
            }
        }

        // Reindex every sprite that draws from `tex_id` and has no
        // explicit `source_rect`. Such sprites size their cull AABB
        // from the texture's dimensions, so a (re)registered texture
        // changes their footprint — without this, a sprite created
        // before its texture loads keeps a stale 64x64 fallback box and
        // is wrongly culled once the real (larger) texture arrives.
        fn reindexSpritesUsingTexture(self: *Self, tex_id: TextureId) void {
            var it = self.sprites.iterator();
            while (it.next()) |entry| {
                const v = entry.value_ptr.visual;
                if (v.source_rect != null) continue;
                if (v.texture != tex_id) continue;
                self.reindexEntity(entry.key_ptr.*);
            }
        }

        // Rebuild the candidate id list for `viewport` from the grid.
        // The grid query is a broad phase; callers still apply the
        // exact per-visual filters (layer, visibility), so the drawn
        // set matches the linear path exactly.
        //
        // Returns `null` if the query or buffer copy fails to allocate.
        // The caller MUST treat `null` as "fall back to the full linear
        // scan" — returning an empty slice instead would make the
        // renderer silently drop every world-space draw on an OOM,
        // which is far worse than a one-frame loss of the acceleration.
        fn cullCandidates(self: *Self, viewport: CullRect) ?[]const u32 {
            // If a prior `grid.insert` ran out of memory the grid is
            // missing entities; querying it would silently drop their
            // draws. Try once to rebuild it — if that still fails, fall
            // back to the full linear scan (`null`).
            if (self.grid_incomplete) {
                self.rebuildGrid();
                if (self.grid_incomplete) return null;
            }
            self.cull_scratch.clearRetainingCapacity();
            var result = self.grid.query(viewport, self.allocator) catch return null;
            defer result.deinit(self.allocator);
            self.cull_scratch.appendSlice(self.allocator, result.items) catch return null;
            return self.cull_scratch.items;
        }

        // -- Texture registry --

        /// Allocate the next gfx-owned key for `textures`. See
        /// `TEXTURE_KEY_BASE` for why the load paths mint instead of
        /// reusing the backend's texture id.
        ///
        /// Wraps back to the base rather than past `maxInt(u32)`: 2^31
        /// mints is unreachable in practice, but rolling over to 0 would
        /// alias `TextureId.invalid`.
        fn mintTextureKey(self: *Self) TextureId {
            const key = self.next_texture_key;
            self.next_texture_key = if (key == std.math.maxInt(u32)) TEXTURE_KEY_BASE else key + 1;
            // The ONE place gfx mints an id. Explicit `@fromBackingInt` because
            // core deliberately ships no `from(u32)` — this cast is meant to
            // be greppable, and this is the only place it should appear.
            return @fromBackingInt(key);
        }

        /// Record a freshly uploaded backend texture under a newly minted
        /// key, or give the upload back to the backend and fail.
        ///
        /// The registration is the load: a minted key means nothing on its
        /// own, so returning one whose `textures` entry is missing hands
        /// the caller an id that resolves to nothing. `drawSpriteEntry`
        /// then falls back to fabricating `B.Texture{ .id = <the key> }`
        /// (`retained_engine/draw.zig`) — which for a minted key is a
        /// number no backend ever issued — while `drawMesh`/`updateTexture`
        /// silently no-op and `unloadTexture` can never free the upload.
        /// So on a failed insert we unload and propagate rather than
        /// report a load that did not happen.
        fn recordTexture(self: *Self, tex: B.Texture) !TextureId {
            const id = self.mintTextureKey();
            self.textures.put(id, .{
                .backend_texture = tex,
                .width = @floatFromInt(tex.width),
                .height = @floatFromInt(tex.height),
            }) catch |err| {
                B.unloadTexture(tex);
                return err;
            };
            return id;
        }

        pub fn loadTexture(self: *Self, path: [:0]const u8) !TextureId {
            const tex = try B.loadTexture(path);
            const id = try self.recordTexture(tex);
            // Sprites already referencing this id sized their cull box
            // from a fallback dimension — refresh them now the real
            // texture dimensions are known.
            self.reindexSpritesUsingTexture(id);
            return id;
        }

        pub fn loadTextureFromMemory(self: *Self, file_type: [:0]const u8, data: []const u8) !TextureId {
            const tex = try B.loadTextureFromMemory(file_type, data);
            const id = try self.recordTexture(tex);
            self.reindexSpritesUsingTexture(id);
            return id;
        }

        pub fn unloadTexture(self: *Self, id: TextureId) void {
            // Materials bound to a texture being unloaded on a LIVE context
            // are destroyed; the `forget` case is `invalidateTexture`.
            self.invalidateShaderTexture(id, .destroy);
            if (self.textures.fetchRemove(id)) |kv| {
                // See `invalidateTexture`: a non-resident handle is already
                // dead, so the entry is dropped without a backend free.
                if (kv.value.gpu_resident) B.unloadTexture(kv.value.backend_texture);
            }
        }

        // -- Surface-loss lifecycle for minted keys (labelle-engine#820) --
        //
        // The asset catalog survives an Android TERM_WINDOW / INIT_WINDOW
        // round-trip by dropping its dead handles without freeing them
        // (`invalidateGpuResources`) and re-uploading under the SAME slot
        // handles (`reenqueueGpuResident` → `registerCatalogTexture`, which
        // is idempotent on a caller-owned key). Textures the engine uploads
        // DIRECTLY — `loadTextureFromMemory`, a plugin's atlas PNG, a UI
        // kit's 9-slice sheet — had no equivalent: their keys are minted
        // here, `registerCatalogTexture` refuses anything at or above
        // `TEXTURE_KEY_BASE`, and a fresh `loadTextureFromMemory` hands out
        // a NEW key, so every holder of the old id had to be told. These two
        // entry points give a minted key the same two-phase lifecycle the
        // catalog's slots already have: the id a caller holds stays valid
        // across the outage.

        /// Drop the backend handle behind `id` WITHOUT destroying it — for
        /// the moment the GPU context that owned it is already gone (or
        /// about to be), where `B.unloadTexture` would be UB on the dead
        /// context, or worse: after the backend re-inits it recycles slot
        /// numbers, and freeing through the stale handle destroys whatever
        /// live texture landed in that slot (labelle-engine#820 reproduced
        /// exactly that — the sky atlas drew a menu kit's icons).
        ///
        /// The key stays registered so `replaceTexture` can re-arm it and
        /// `unloadTexture` still frees the entry. Until it is re-armed the
        /// id resolves to nothing: `getTextureInfo` / `nativeTextureId`
        /// return null, a sprite bound to it draws nothing (the minted-key
        /// branch in `drawSpriteEntry`, gfx#324), `drawMesh` /
        /// `drawScreenTexture` / `updateTexture` no-op. No-op on an unknown
        /// id, and idempotent.
        ///
        /// MINTED keys only (`>= TEXTURE_KEY_BASE`). A catalog slot handle
        /// is the catalog's lifecycle (`invalidateGpuResources` +
        /// re-`registerCatalogTexture`) and its upload is owned by the
        /// adapter's slot table, not this registry; and a non-resident
        /// sub-base entry would send `drawSpriteEntry` into its
        /// pre-upload fallback, which fabricates a backend texture from
        /// the handle — the one thing an invalidated key must never do.
        /// So a sub-base id is ignored here, not marked.
        pub fn invalidateTexture(self: *Self, id: TextureId) void {
            // AFTER the minted-key guard on purpose: a sub-base id is not a key
            // this engine owns, and reacting to it would let an unrelated
            // handle tear down a live material.
            if (!isMintedKey(id)) return;
            // Same rule as the texture below: the context is gone, so a
            // dependent material is FORGOTTEN, never destroyed through the
            // backend. `invalidateShaderMaterials` is the whole-context form.
            self.invalidateShaderTexture(id, .forget);
            if (self.textures.getPtr(id)) |info| info.gpu_resident = false;
        }

        /// The ownership split `TEXTURE_KEY_BASE` documents, as a predicate:
        /// the lifecycle seams below act on the gfx-owned half only.
        fn isMintedKey(id: TextureId) bool {
            return id.toInt() >= TEXTURE_KEY_BASE;
        }

        /// Swap the backend texture behind an EXISTING key, keeping the key.
        /// The previous handle is freed if it is still resident (a plain
        /// content swap) and left alone if `invalidateTexture` already
        /// declared it dead (the surface-restore path). Sprites bound to the
        /// key are re-indexed against the new dimensions.
        ///
        /// Ownership of `tex` transfers on entry: when it cannot be stored it
        /// is given straight back to the backend and an error is returned —
        /// the caller never holds a leaked upload. `error.TextureNotRegistered`
        /// on an unknown `id` (a minted key is only unknown once it has been
        /// `unloadTexture`d — the "you released it in the meantime" case);
        /// `error.NotAMintedKey` on a sub-base id, whose upload the catalog's
        /// adapter owns (freeing the old one here would double-free it; see
        /// `invalidateTexture`).
        pub fn replaceTexture(self: *Self, id: TextureId, tex: B.Texture) !void {
            if (!isMintedKey(id)) {
                B.unloadTexture(tex);
                return error.NotAMintedKey;
            }
            const info = self.textures.getPtr(id) orelse {
                B.unloadTexture(tex);
                return error.TextureNotRegistered;
            };
            // A content swap on a live context destroys dependants; after a
            // surface loss `invalidateTexture` already forgot them.
            self.invalidateShaderTexture(id, .destroy);
            if (info.gpu_resident) B.unloadTexture(info.backend_texture);
            info.* = .{
                .backend_texture = tex,
                .width = @floatFromInt(tex.width),
                .height = @floatFromInt(tex.height),
            };
            self.reindexSpritesUsingTexture(id);
        }

        /// `loadTextureFromMemory`, but under a key the caller already holds:
        /// decode + upload `data` through the backend and `replaceTexture`
        /// it in. This is what the engine calls on `surfaceRestored` for
        /// every direct upload it retained the bytes of, so the `u32` it
        /// handed the game on the original load keeps working after resume.
        /// Errors are the backend decode/upload errors plus
        /// `error.TextureNotRegistered` / `error.NotAMintedKey` (see
        /// `replaceTexture`); on any of them the entry is left as it was.
        pub fn reuploadTextureFromMemory(self: *Self, id: TextureId, file_type: [:0]const u8, data: []const u8) !void {
            // Reject a key we would refuse anyway BEFORE decoding: a full PNG
            // decode just to hand the result straight back is pure waste.
            if (!isMintedKey(id)) return error.NotAMintedKey;
            if (!self.textures.contains(id)) return error.TextureNotRegistered;
            const tex = try B.loadTextureFromMemory(file_type, data);
            try self.replaceTexture(id, tex);
        }

        /// Resident lookup — the entry for `id` if it is registered AND its
        /// backend handle is alive. Every path that hands `backend_texture`
        /// to the backend goes through this, so an invalidated key behaves
        /// exactly like an unregistered one on the GPU side while the
        /// registry still remembers it. `pub` only so the draw pass in
        /// `retained_engine/draw.zig` can reach it — not an API.
        pub fn liveTexture(self: *const Self, id: TextureId) ?TextureInfo {
            const info = self.textures.get(id) orelse return null;
            return if (info.gpu_resident) info else null;
        }

        /// Register a backend texture under a caller-chosen handle.
        /// Used by the asset-streaming pipeline (Asset Streaming RFC
        /// #437): the catalog's image loader uploads via the
        /// assembler-emitted `ImageBackendAdapter`, which returns a
        /// slot handle (NOT a GL texture id) — without this entry,
        /// the renderer's draw path falls back to treating the handle
        /// as a GL id and produces white quads. The adapter calls
        /// this immediately after `BackendImpl.uploadTexture` so the
        /// handle resolves to the real `BackendTexture` (with all
        /// its aux sg.View / sg.Sampler fields, on sokol).
        ///
        /// Idempotent: a repeated register on the same handle
        /// overwrites — the catalog already prevents double-uploads
        /// via refcount, so a re-register is only possible after an
        /// `unloadTexture` and re-acquire, which is fine.
        ///
        /// `handle` must be below `TEXTURE_KEY_BASE` — that is the
        /// caller-owned half of the keyspace. Every handle the catalog
        /// actually mints is a small slot index (optionally offset by
        /// `1 << 24`, labelle-assembler#664), leaving over two billion
        /// handles of headroom — so this is not a real constraint on the
        /// catalog, and the assert is here instead to
        /// catch a caller that starts deriving handles from something
        /// unbounded — a backend texture id, say — which is the shape of
        /// the bug this split fixed (engine#813). Debug/ReleaseSafe only.
        pub fn registerCatalogTexture(self: *Self, handle: u32, backend_tex: BackendImpl.Texture) void {
            std.debug.assert(handle < TEXTURE_KEY_BASE);
            // The assembler-emitted `ImageBackendAdapter` passes a bare `u32`
            // slot handle across this seam, so the retag is explicit here.
            // It is a caller-OWNED key in the sub-base half, never a backend
            // id — the assert above is what enforces that.
            const id: TextureId = @fromBackingInt(handle);
            // engine#821 probe: a repeated register on a live key is the
            // catalog-slot recycle in action — whoever still references the
            // old key now samples this NEW texture. Benign once the atlas
            // manager re-arms bindings on scene unload; loud so a future
            // stale-binding regression is visible in one logcat capture.
            if (self.textures.contains(id)) {
                self.invalidateShaderTexture(id, .destroy);
                std.log.warn(
                    "registerCatalogTexture: overwriting live key {d} — catalog slot recycled",
                    .{handle},
                );
            }
            self.textures.put(id, .{
                .backend_texture = backend_tex,
                .width = @floatFromInt(backend_tex.width),
                .height = @floatFromInt(backend_tex.height),
            }) catch {
                // Unlike the load paths this returns void, so there is no
                // channel to propagate on — and the caller owns the upload
                // (the adapter's own `slots` table), so nothing leaks. But
                // the handle now resolves to nothing and the sprite draws
                // as a white quad, which is worth a word rather than
                // leaving it to be diagnosed from the pixels.
                std.log.scoped(.labelle_gfx).warn(
                    "out of memory registering catalog texture {d}; sprites using it will draw untextured",
                    .{handle},
                );
                return;
            };
            // A sprite may be created (referencing this handle) before
            // the catalog finishes uploading its texture; reindex so the
            // cull box reflects the now-known dimensions.
            self.reindexSpritesUsingTexture(id);
        }

        /// Resolve an engine-facing `TextureId` to the BACKEND's own texture
        /// id — the value a backend-native accessor is keyed by
        /// (labelle-bgfx's `nativeTextureHandle`, and anything else reaching
        /// past the renderer into backend state).
        ///
        /// This is the ONE legal conversion between the two id spaces, and it
        /// lives here because the registry is the only thing that knows the
        /// mapping. Before it existed, callers passed a `TextureId` straight
        /// to a backend accessor and it compiled — the two were both `u32` —
        /// which silently broke a downstream UI kit when gfx started minting
        /// its own keys (#326).
        ///
        /// Null when the id is not registered.
        pub fn nativeTextureId(self: *const Self, id: TextureId) ?BackendTextureId {
            const info = self.liveTexture(id) orelse return null;
            // Backends migrate to `Texture.id: BackendTextureId` ONE AT A TIME
            // (#328 phase 3), and gfx compiles against whichever backend a game
            // picks — so this has to accept both spellings for the duration.
            //
            // Without the comptime branch the migration deadlocks: a backend
            // that types its field breaks `@fromBackingInt` here, but gfx cannot
            // drop the cast until every backend has moved. The branch is free
            // at runtime and deletable once the last backend lands.
            const raw = info.backend_texture.id;
            return if (comptime @typeInfo(@TypeOf(raw)) == .@"enum") raw else @fromBackingInt(@intCast(raw));
        }

        /// Null when `id` is unregistered OR invalidated (`invalidateTexture`)
        /// — a caller that gets an entry back can use its `backend_texture`.
        pub fn getTextureInfo(self: *const Self, id: TextureId) ?TextureInfo {
            return self.liveTexture(id);
        }

        // -- Dynamic textures (runtime-updated pixels) --
        //
        // Optional backend capability — the "display half" of in-engine video
        // (Flying-Platform/flying-platform-labelle#549). A backend opts in by
        // exposing `createDynamicTexture`/`updateTexture` (bgfx does); backends
        // that don't (raylib/sokol today) still compile, since the call sites
        // are `comptime @hasDecl`-gated and the unsupported branch never
        // references the missing decl.

        /// Create a blank, updatable RGBA8 texture for per-frame re-upload
        /// (video frames, runtime-generated pixels). Returns `error.Unsupported`
        /// on backends without dynamic-texture support.
        pub fn createDynamicTexture(self: *Self, width: u32, height: u32) !TextureId {
            if (comptime @hasDecl(BackendImpl, "createDynamicTexture")) {
                const tex = try BackendImpl.createDynamicTexture(width, height);
                return try self.recordTexture(tex);
            } else {
                return error.Unsupported;
            }
        }

        /// Re-upload a full RGBA8 frame (width*height*4 bytes, top-left origin)
        /// to a dynamic texture created by `createDynamicTexture`. No-ops if the
        /// backend lacks support or the id is unknown.
        pub fn updateTexture(self: *Self, id: TextureId, pixels: []const u8) void {
            if (comptime @hasDecl(BackendImpl, "updateTexture")) {
                const info = self.liveTexture(id) orelse return;
                BackendImpl.updateTexture(info.backend_texture, pixels);
            }
        }

        // -- Immediate-mode textured mesh --

        /// Submit an indexed, textured triangle mesh for the current frame —
        /// the engine-facing surface of the backend's optional `drawMesh`
        /// primitive (Spine skeletal animation, labelle-gfx#290). Unlike the
        /// retained sprite/shape/text APIs this is immediate-mode: skeletal
        /// meshes are re-tessellated every frame, so the caller re-issues the
        /// draw each frame rather than storing an entity. Mirrors the sprite
        /// draw path — resolves `texture_id` to the loaded backend texture and
        /// forwards to the backend.
        ///
        /// Buffer layout mirrors the backend contract (Spine's `RenderCommand`,
        /// straight pass-through — no per-vertex repacking):
        ///   - `positions`: xy pairs in world/screen space (caller-transformed).
        ///     `len == 2 * numVerts`.
        ///   - `uvs`: uv pairs, normalised [0,1] into the texture, parallel to
        ///     `positions`. `len == 2 * numVerts`.
        ///   - `colors`: per-vertex RGBA8 packed one u32 per vertex (tint
        ///     multiplied with the sampled texel). `len == numVerts`.
        ///   - `indices`: triangle list into the vertex arrays (every 3 forms
        ///     one triangle). `len == 3 * numTris`.
        ///
        /// OPTIONAL: forwards only when the backend declares `drawMesh` (bgfx
        /// today; raylib/sokol/wgpu/sdl omit it). On backends without it this
        /// compiles to a no-op — safe to call unconditionally. No-ops too if
        /// `texture_id` is not a loaded texture.
        pub fn drawMesh(
            self: *Self,
            texture_id: TextureId,
            positions: []const f32,
            uvs: []const f32,
            colors: []const u32,
            indices: []const u16,
            blend: backend_mod.BlendMode,
        ) void {
            if (comptime @hasDecl(BackendImpl, "drawMesh")) {
                const info = self.liveTexture(texture_id) orelse return;
                B.drawMesh(info.backend_texture, positions, uvs, colors, indices, blend);
            }
        }

        // -- Immediate-mode screen-space UI primitives (labelle-engine#771) --
        //
        // The engine side of the in-game UI-kit DrawList seam (labelle-gui
        // `ui_kit`): the engine walks the kit's backend-agnostic DrawList and
        // issues these per command — a textured atlas quad (9-slice cells,
        // glyph quads), a solid rect (panel fallback, focus ring), and a
        // one-shot RGBA texture upload for a baked font atlas.
        //
        // All three forward to REQUIRED backend-contract decls (`drawTexturePro`
        // / `drawRectangleRec` / `uploadTexture`), so — unlike `drawMesh` and
        // the render targets below — they need no `@hasDecl` gate and work on
        // every backend. The engine still gates its call site on
        // `@hasDecl(Renderer, "drawScreenTexture")` so a game pinned to an
        // older gfx degrades to a no-op UI rather than failing to compile.
        //
        // COORDINATE SPACE: SCREEN space — top-left origin, Y-DOWN, pixels; NOT
        // world/`y_axis` space and NOT camera-transformed, matching
        // `drawRenderTarget`. `src_*` is in texture pixels (the `drawTexturePro`
        // source-rect convention); `dst_*` is the on-screen rect.

        /// Draw a textured atlas quad in screen space. `texture_id` is a loaded
        /// texture handle (from `loadTextureFromMemory`, `registerCatalogTexture`,
        /// or `createTextureFromPixels`); no-ops if unknown.
        pub fn drawScreenTexture(
            self: *Self,
            texture_id: u32,
            src_x: f32,
            src_y: f32,
            src_w: f32,
            src_h: f32,
            dst_x: f32,
            dst_y: f32,
            dst_w: f32,
            dst_h: f32,
            r: u8,
            g: u8,
            b: u8,
            a: u8,
        ) void {
            // Engine-facing seam: `game.drawScreenTexture` passes the bare
            // `u32` it got back from `loadTextureFromMemory`. Typing these
            // seams is phase 4 of #328; the retag is explicit until then.
            const id: TextureId = @fromBackingInt(texture_id);
            const info = self.liveTexture(id) orelse return;
            B.drawTexturePro(
                info.backend_texture,
                .{ .x = src_x, .y = src_y, .width = src_w, .height = src_h },
                .{ .x = dst_x, .y = dst_y, .width = dst_w, .height = dst_h },
                .{ .x = 0, .y = 0 }, // origin — top-left, no rotation pivot
                0, // rotation
                .{ .r = r, .g = g, .b = b, .a = a },
            );
        }

        /// Draw a solid-colored rect in screen space.
        pub fn drawScreenRect(self: *Self, x: f32, y: f32, w: f32, h: f32, r: u8, g: u8, b: u8, a: u8) void {
            _ = self;
            B.drawRectangleRec(
                .{ .x = x, .y = y, .width = w, .height = h },
                .{ .r = r, .g = g, .b = b, .a = a },
            );
        }

        /// Upload an RGBA8 pixel buffer as a new texture and register it in the
        /// engine's texture table, returning its handle. Used by the engine's
        /// `bakeUiFont` for the expanded font-atlas texture. `pixels.len` must
        /// be `width * height * 4`. The backend copies the pixels; the caller
        /// owns and frees `pixels` after this returns.
        pub fn createTextureFromPixels(self: *Self, width: u32, height: u32, pixels: []const u8) !u32 {
            // Contract: `pixels` is width*height*4 RGBA8. Assert so a caller
            // buffer-size bug is caught in dev instead of an OOB read in the
            // backend upload.
            std.debug.assert(pixels.len == @as(usize, width) * @as(usize, height) * 4);
            // Upload straight through `BackendImpl` (NOT the `B =
            // Backend(Impl)` core-contract wrapper): the wrapper's
            // `uploadTexture` forwarder is typed against core's
            // `DecodedImage`, but a backend's own `DecodedImage` is only
            // STRUCTURALLY identical (backends carry no labelle-core dep — see
            // the backend `texture.zig` note), so routing through `B` would
            // cross the nominal-type boundary and fail to compile on every real
            // backend. Backend-native texture handles pass straight through,
            // exactly like the render-target methods below (labelle-engine#787:
            // this is what made #771's font pipeline compile only against the
            // mock renderer, never a GPU backend).
            const tex = try BackendImpl.uploadTexture(.{
                .pixels = @constCast(pixels),
                .width = width,
                .height = height,
            });
            // Mint a gfx-owned key like every other load path — this one was
            // missed when the registry stopped keying by the backend texture
            // id (labelle-toolkit/labelle-engine#813), so a font atlas
            // uploaded here could still collide with an asset-catalog handle
            // and one of the two would sample the other's pixels.
            //
            // `recordTexture` also owns the failure path: it destroys the
            // just-uploaded GPU texture if the registry insert fails, rather
            // than leaking it and returning a handle that resolves to nothing.
            const id = try self.recordTexture(tex);
            return id.toInt();
        }

        // -- Offscreen render targets (the transport mirror + headless capture,
        // labelle-bgfx#36) --
        //
        // OPTIONAL: forwarded only when the backend declares them (bgfx today;
        // raylib/sokol/wgpu/sdl omit them), so on other backends these compile to
        // no-ops / INVALID and callers may use them unconditionally. Unlike
        // textures, a render-target handle is a backend-native `u32` (no catalog
        // mapping), so it passes STRAIGHT THROUGH to `BackendImpl` — no `B`
        // wrapper, no core-contract change. `drawRenderTarget` takes primitive
        // dest + rgba (the `drawMesh` convention) and builds the backend's own
        // `Rectangle`/`Color` here.
        //
        // COORDINATE SPACE: `drawRenderTarget`'s dest is SCREEN space — top-left
        // origin, Y-DOWN, in pixels — NOT world/`y_axis` space, and NOT
        // camera-transformed. Compositing a render target is a screen operation
        // (a mirror panel / minimap / HUD element drawn at a fixed screen spot),
        // so no `y_axis` flip or camera transform is applied — matching raylib's
        // `DrawTextureRec` of a `RenderTexture2D`. The backend's NDC mapping
        // already treats these as top-left/Y-down.

        pub fn createRenderTarget(self: *Self, w: u16, h: u16) u32 {
            _ = self;
            if (comptime @hasDecl(BackendImpl, "createRenderTarget")) {
                return BackendImpl.createRenderTarget(w, h);
            }
            return 0; // INVALID_ID
        }

        pub fn beginRenderTarget(self: *Self, id: u32) void {
            _ = self;
            if (comptime @hasDecl(BackendImpl, "beginRenderTarget")) BackendImpl.beginRenderTarget(id);
        }

        pub fn endRenderTarget(self: *Self) void {
            _ = self;
            if (comptime @hasDecl(BackendImpl, "endRenderTarget")) BackendImpl.endRenderTarget();
        }

        pub fn drawRenderTarget(self: *Self, id: u32, x: f32, y: f32, width: f32, height: f32, r: u8, g: u8, b: u8, a: u8) void {
            _ = self;
            if (comptime @hasDecl(BackendImpl, "drawRenderTarget")) {
                BackendImpl.drawRenderTarget(
                    id,
                    .{ .x = x, .y = y, .width = width, .height = height },
                    .{ .r = r, .g = g, .b = b, .a = a },
                );
            }
        }

        pub fn destroyRenderTarget(self: *Self, id: u32) void {
            _ = self;
            if (comptime @hasDecl(BackendImpl, "destroyRenderTarget")) BackendImpl.destroyRenderTarget(id);
        }

        // -- Sprite operations --

        pub fn createSprite(self: *Self, entity_id: EntityId, visual: SpriteVisual, pos: Position) void {
            const id = entity_id.toInt();
            self.sprites.put(id, .{ .visual = visual, .position = pos }) catch {};
            self.reindexEntity(id);
        }

        pub fn updateSprite(self: *Self, entity_id: EntityId, visual: SpriteVisual) void {
            if (self.sprites.getPtr(entity_id.toInt())) |entry| {
                entry.visual = visual;
                self.reindexEntity(entity_id.toInt());
            }
        }

        pub fn getSprite(self: *Self, entity_id: EntityId) ?*SpriteVisual {
            if (self.sprites.getPtr(entity_id.toInt())) |entry| {
                return &entry.visual;
            }
            return null;
        }

        pub fn removeSprite(self: *Self, entity_id: EntityId) void {
            if (self.sprites.remove(entity_id.toInt())) {
                self.reindexEntity(entity_id.toInt());
            }
        }

        // -- Shape operations --

        pub fn createShape(self: *Self, entity_id: EntityId, visual: ShapeVisual, pos: Position) void {
            const id = entity_id.toInt();
            self.shapes.put(id, .{ .visual = visual, .position = pos }) catch {};
            self.reindexEntity(id);
        }

        pub fn updateShape(self: *Self, entity_id: EntityId, visual: ShapeVisual) void {
            if (self.shapes.getPtr(entity_id.toInt())) |entry| {
                entry.visual = visual;
                self.reindexEntity(entity_id.toInt());
            }
        }

        pub fn removeShape(self: *Self, entity_id: EntityId) void {
            if (self.shapes.remove(entity_id.toInt())) {
                self.reindexEntity(entity_id.toInt());
            }
        }

        // -- Text operations --

        pub fn createText(self: *Self, entity_id: EntityId, visual: TextVisual, pos: Position) void {
            const id = entity_id.toInt();
            self.texts.put(id, .{ .visual = visual, .position = pos }) catch {};
            self.reindexEntity(id);
        }

        pub fn updateText(self: *Self, entity_id: EntityId, visual: TextVisual) void {
            if (self.texts.getPtr(entity_id.toInt())) |entry| {
                entry.visual = visual;
                self.reindexEntity(entity_id.toInt());
            }
        }

        pub fn removeText(self: *Self, entity_id: EntityId) void {
            if (self.texts.remove(entity_id.toInt())) {
                self.reindexEntity(entity_id.toInt());
            }
        }

        // -- Position --

        pub fn updatePosition(self: *Self, entity_id: EntityId, pos: Position) void {
            const id = entity_id.toInt();
            var touched = false;
            if (self.sprites.getPtr(id)) |entry| {
                entry.position = pos;
                touched = true;
            }
            if (self.shapes.getPtr(id)) |entry| {
                entry.position = pos;
                touched = true;
            }
            if (self.texts.getPtr(id)) |entry| {
                entry.position = pos;
                touched = true;
            }
            if (touched) self.reindexEntity(id);
        }

        // -- Entity removal --

        pub fn removeEntity(self: *Self, entity_id: EntityId) void {
            self.removeSprite(entity_id);
            self.removeShape(entity_id);
            self.removeText(entity_id);
        }

        // -- Queries --

        pub fn hasEntity(self: *Self, entity_id: EntityId) bool {
            const id = entity_id.toInt();
            return self.sprites.contains(id) or self.shapes.contains(id) or self.texts.contains(id);
        }

        pub fn spriteCount(self: *Self) usize {
            return self.sprites.count();
        }

        pub fn shapeCount(self: *Self) usize {
            return self.shapes.count();
        }

        pub fn textCount(self: *Self) usize {
            return self.texts.count();
        }

        // -- Rendering --

        pub fn render(self: *Self) void {
            // Post-fx stack (labelle-gfx#305, RFC §2.4). When a stack is active
            // AND the backend implements the render-target + post-fx seams,
            // `begin` redirects the whole scene into an offscreen target;
            // `resolve` runs the ping-pong pass chain + blits to the backbuffer.
            // The EMPTY-stack / no-seam case is byte-identical to the pre-#305
            // path: `begin` allocates + binds nothing and returns false, so
            // `resolve` never runs. Only computes screen size on the active path.
            const post_fx_active = self.post_fx.active();
            if (post_fx_active) {
                const w: u16 = @intCast(B.getScreenWidth());
                const h: u16 = @intCast(B.getScreenHeight());
                _ = self.post_fx.begin(w, h);
            }

            const sorted = comptime blk: {
                var layers: [layer_values.len]LayerEnum = undefined;
                for (layer_values, 0..) |value, i| {
                    layers[i] = @fromBackingInt(value);
                }
                for (1..layers.len) |i| {
                    const key = layers[i];
                    var j: usize = i;
                    while (j > 0 and key.config().order < layers[j - 1].config().order) {
                        layers[j] = layers[j - 1];
                        j -= 1;
                    }
                    layers[j] = key;
                }
                break :blk layers;
            };
            // The cull viewport is constant for the whole frame, so the
            // spatial-grid query only needs to run once per `render`
            // call — not once per world layer. Compute the candidate id
            // set here and reuse it for every world-space layer.
            //
            // `cullCandidates` returns `null` when the query fails to
            // allocate (or the grid is incomplete); that propagates as
            // "no candidate set" so each layer falls back to the full
            // linear scan, degrading the acceleration for one frame
            // instead of dropping every world-space draw.
            const frame_candidates: ?[]const u32 = blk: {
                const vp = self.cull_viewport orelse break :blk null;
                break :blk self.cullCandidates(vp);
            };
            inline for (sorted) |layer| {
                self.renderLayerWithCandidates(layer, frame_candidates);
            }

            // Resolve the post-fx stack: end the offscreen redirection, run the
            // ping-pong pass chain, blit to the backbuffer. No-op unless `begin`
            // redirected above (guarded by the same `active()` state).
            if (post_fx_active) {
                const w: u16 = @intCast(B.getScreenWidth());
                const h: u16 = @intCast(B.getScreenHeight());
                self.post_fx.resolve(w, h);
            }
        }

        pub fn renderLayer(self: *Self, layer: LayerEnum) void {
            // Standalone single-layer entry point: compute the candidate
            // set for this layer on its own (the `render` fast path
            // shares one query across all layers instead).
            const candidates: ?[]const u32 = blk: {
                if (!isWorldLayer(layer)) break :blk null;
                const vp = self.cull_viewport orelse break :blk null;
                break :blk self.cullCandidates(vp);
            };
            self.renderVisualsOnLayer(layer, candidates);
            self.renderTextsOnLayer(layer, candidates);
        }

        // Render one layer using a candidate id set already computed for
        // the frame. Screen-space layers ignore `frame_candidates` and
        // keep the full scan — their content is pinned and always
        // visible. World-space layers use the shared candidate set when
        // a cull viewport is active.
        fn renderLayerWithCandidates(self: *Self, layer: LayerEnum, frame_candidates: ?[]const u32) void {
            const candidates: ?[]const u32 = blk: {
                if (!isWorldLayer(layer)) break :blk null;
                if (self.cull_viewport == null) break :blk null;
                break :blk frame_candidates;
            };
            self.renderVisualsOnLayer(layer, candidates);
            self.renderTextsOnLayer(layer, candidates);
        }

        const VisualKind = enum { sprite, shape };
        const SortEntry = struct {
            key: u32,
            z_index: i16,
            kind: VisualKind = .sprite,
        };

        fn renderVisualsOnLayer(self: *Self, layer: LayerEnum, candidates: ?[]const u32) void {
            // Depth is a layer-wide contract. Separate sprite/shape passes
            // put every glass pane over every citizen, even at a lower z.
            self.sort_scratch.clearRetainingCapacity();
            const upper_bound = if (candidates) |ids|
                @min(ids.len, self.sprites.count()) + @min(ids.len, self.shapes.count())
            else
                self.sprites.count() + self.shapes.count();
            self.sort_scratch.ensureTotalCapacity(self.allocator, upper_bound) catch {
                // Preserve visibility on OOM, as the previous passes did;
                // only draw order degrades when the sort buffer cannot grow.
                self.renderSpritesOnLayer(layer, candidates);
                self.renderShapesOnLayer(layer, candidates);
                return;
            };
            self.collectVisuals(.sprite, layer, candidates);
            self.collectVisuals(.shape, layer, candidates);
            std.mem.sort(SortEntry, self.sort_scratch.items, {}, struct {
                fn lessThan(_: void, a: SortEntry, b: SortEntry) bool {
                    if (a.z_index != b.z_index) return a.z_index < b.z_index;
                    if (a.key != b.key) return a.key < b.key;
                    // An entity may have both visuals. Keep its shape above
                    // its sprite when both have exactly the same depth.
                    return @backingInt(a.kind) < @backingInt(b.kind);
                }
            }.lessThan);
            for (self.sort_scratch.items) |sorted| switch (sorted.kind) {
                .sprite => if (self.sprites.getPtr(sorted.key)) |entry| Draw.drawSpriteEntry(self, entry),
                .shape => if (self.shapes.getPtr(sorted.key)) |entry| drawShapeEntry(entry),
            };
        }

        fn collectVisuals(self: *Self, comptime kind: VisualKind, layer: LayerEnum, candidates: ?[]const u32) void {
            const map = if (kind == .sprite) &self.sprites else &self.shapes;
            if (candidates) |ids| {
                const vp = self.cull_viewport.?;
                for (ids) |id| {
                    const entry = map.getPtr(id) orelse continue;
                    if (entry.visual.layer != layer or !entry.visual.visible) continue;
                    const bounds = if (kind == .sprite) self.spriteBounds(entry) else shapeBounds(entry);
                    if (!bounds.overlaps(vp)) continue;
                    self.sort_scratch.appendAssumeCapacity(.{ .key = id, .z_index = entry.visual.z_index, .kind = kind });
                }
            } else {
                var it = map.iterator();
                while (it.next()) |entry| {
                    if (entry.value_ptr.visual.layer != layer or !entry.value_ptr.visual.visible) continue;
                    self.sort_scratch.appendAssumeCapacity(.{ .key = entry.key_ptr.*, .z_index = entry.value_ptr.visual.z_index, .kind = kind });
                }
            }
        }

        fn renderSpritesOnLayer(self: *Self, layer: LayerEnum, candidates: ?[]const u32) void {
            // Collect visible sprites for this layer into the reusable growable
            // buffer, then sort by z_index. Growing to fit (vs. the former fixed
            // 4096 stack cap) is what fixes issue #685: past the cap, sprites
            // were silently dropped, and since collection order shifts frame to
            // frame the dropped set changed each frame → blinking.
            self.sort_scratch.clearRetainingCapacity();

            // Reserve up front (candidate count / total sprite count is a safe
            // upper bound) so the per-sprite appends below can't fail partway
            // and leave a truncated, order-dependent set — the very drop this
            // fixes. If even this single reservation fails (true OOM), fall back
            // to drawing every matching sprite unsorted: nothing disappears,
            // only z-order is lost in that degenerate case.
            const upper_bound = if (candidates) |ids| ids.len else self.sprites.count();
            self.sort_scratch.ensureTotalCapacity(self.allocator, upper_bound) catch {
                if (candidates) |ids| {
                    const vp = self.cull_viewport.?;
                    for (ids) |id| {
                        const entry = self.sprites.getPtr(id) orelse continue;
                        const sprite = &entry.visual;
                        if (sprite.layer != layer or !sprite.visible) continue;
                        if (!self.spriteBounds(entry).overlaps(vp)) continue;
                        Draw.drawSpriteEntry(self, entry);
                    }
                } else {
                    var it = self.sprites.iterator();
                    while (it.next()) |entry| {
                        const sprite = &entry.value_ptr.visual;
                        if (sprite.layer != layer or !sprite.visible) continue;
                        Draw.drawSpriteEntry(self, entry.value_ptr);
                    }
                }
                return;
            };

            if (candidates) |ids| {
                // Spatial-grid fast path: only consider entities the
                // viewport query returned. An exact viewport recheck on
                // each candidate keeps the drawn set identical to the
                // linear path (the grid is a broad phase only).
                const vp = self.cull_viewport.?;
                for (ids) |id| {
                    const entry = self.sprites.getPtr(id) orelse continue;
                    const sprite = &entry.visual;
                    if (sprite.layer != layer or !sprite.visible) continue;
                    if (!self.spriteBounds(entry).overlaps(vp)) continue;
                    self.sort_scratch.appendAssumeCapacity(.{ .key = id, .z_index = sprite.z_index });
                }
            } else {
                var collect_iter = self.sprites.iterator();
                while (collect_iter.next()) |entry| {
                    const sprite = &entry.value_ptr.visual;
                    if (sprite.layer != layer or !sprite.visible) continue;
                    self.sort_scratch.appendAssumeCapacity(.{ .key = entry.key_ptr.*, .z_index = sprite.z_index });
                }
            }

            // Sort by z_index (lower draws first = behind), with entity id as
            // tiebreaker for deterministic order. std.mem.sort is unstable, and
            // the source hashmap iteration order changes as entries are added
            // and removed — without a tiebreaker, sprites sharing a z_index
            // swap front/back each frame, which with alpha blending looks like
            // flickering on the overlapping region.
            std.mem.sort(SortEntry, self.sort_scratch.items, {}, struct {
                fn lessThan(_: void, a: SortEntry, b: SortEntry) bool {
                    if (a.z_index != b.z_index) return a.z_index < b.z_index;
                    return a.key < b.key;
                }
            }.lessThan);

            // Draw in sorted order
            for (self.sort_scratch.items) |sorted| {
                const entry = self.sprites.getPtr(sorted.key) orelse continue;
                Draw.drawSpriteEntry(self, entry);
            }
        }

        fn renderShapesOnLayer(self: *Self, layer: LayerEnum, candidates: ?[]const u32) void {
            // Same reusable growable buffer as renderSpritesOnLayer (#685). This
            // replaces the former fixed 4096 cap + unsorted-overflow fallback:
            // now nothing is dropped AND z-order is always preserved, even past
            // 4096 shapes on one layer.
            self.sort_scratch.clearRetainingCapacity();

            // Reserve up front (see renderSpritesOnLayer) so appends can't fail
            // partway and truncate the set; on true OOM draw everything unsorted
            // rather than a partial set.
            const upper_bound = if (candidates) |ids| ids.len else self.shapes.count();
            self.sort_scratch.ensureTotalCapacity(self.allocator, upper_bound) catch {
                if (candidates) |ids| {
                    const vp = self.cull_viewport.?;
                    for (ids) |id| {
                        const entry = self.shapes.getPtr(id) orelse continue;
                        if (entry.visual.layer != layer or !entry.visual.visible) continue;
                        if (!shapeBounds(entry).overlaps(vp)) continue;
                        drawShapeEntry(entry);
                    }
                } else {
                    var it = self.shapes.iterator();
                    while (it.next()) |se| {
                        const shape = &se.value_ptr.visual;
                        if (shape.layer != layer or !shape.visible) continue;
                        drawShapeEntry(se.value_ptr);
                    }
                }
                return;
            };

            if (candidates) |ids| {
                const vp = self.cull_viewport.?;
                for (ids) |id| {
                    const entry = self.shapes.getPtr(id) orelse continue;
                    if (entry.visual.layer != layer or !entry.visual.visible) continue;
                    if (!shapeBounds(entry).overlaps(vp)) continue;
                    self.sort_scratch.appendAssumeCapacity(.{ .key = id, .z_index = entry.visual.z_index });
                }
            } else {
                var shape_iter = self.shapes.iterator();
                while (shape_iter.next()) |shape_entry| {
                    const shape = &shape_entry.value_ptr.visual;
                    if (shape.layer != layer or !shape.visible) continue;
                    self.sort_scratch.appendAssumeCapacity(.{ .key = shape_entry.key_ptr.*, .z_index = shape.z_index });
                }
            }

            // Sort by z_index (lower draws first = behind), with entity id as
            // tiebreaker for deterministic order. See renderSpritesOnLayer for
            // the rationale: std.mem.sort is unstable and hashmap iteration
            // order changes as entries are added and removed, so without a
            // tiebreaker shapes sharing a z_index swap front/back each frame.
            std.mem.sort(SortEntry, self.sort_scratch.items, {}, struct {
                fn lessThan(_: void, a: SortEntry, b: SortEntry) bool {
                    if (a.z_index != b.z_index) return a.z_index < b.z_index;
                    return a.key < b.key;
                }
            }.lessThan);

            // Draw in sorted order
            for (self.sort_scratch.items) |sorted| {
                const entry = self.shapes.getPtr(sorted.key) orelse continue;
                drawShapeEntry(entry);
            }
        }

        // Per-visual draw leaves live in `retained_engine/draw.zig`,
        // re-bound here as thin aliases so the renderer body keeps
        // calling `drawShapeEntry(...)` / `drawTextEntry(...)`.
        const drawShapeEntry = Draw.drawShapeEntry;

        fn renderTextsOnLayer(self: *Self, layer: LayerEnum, candidates: ?[]const u32) void {
            if (candidates) |ids| {
                const vp = self.cull_viewport.?;
                for (ids) |id| {
                    const entry = self.texts.getPtr(id) orelse continue;
                    if (entry.visual.layer != layer or !entry.visual.visible) continue;
                    if (!textBounds(entry).overlaps(vp)) continue;
                    drawTextEntry(entry);
                }
            } else {
                var text_iter = self.texts.iterator();
                while (text_iter.next()) |entry| {
                    if (entry.value_ptr.visual.layer != layer or !entry.value_ptr.visual.visible) continue;
                    drawTextEntry(entry.value_ptr);
                }
            }
        }

        const drawTextEntry = Draw.drawTextEntry;
    };
}
