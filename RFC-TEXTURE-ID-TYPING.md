# RFC: Typed texture identifiers across the toolkit

**Status:** proposed. Most of it is implemented under Epic #328: labelle-core#67 (types), gfx#330/#331/#332 (registry and `nativeTextureId`), bgfx#72 (phase 3), engine#814 (engine seam). Line references below describe the code when the RFC was written and may be stale.
**Issues:** #324 (raw-id fallback shares a namespace with minted keys), #326 (gfx-minted ids break backend-native accessors)

## Summary

A texture identifier means two different things in this toolkit — an **engine-facing handle** allocated by gfx's registry, and a **backend's own** identifier that the backend's internal tables are keyed by. Both are spelled `u32`, and nothing distinguishes them at any boundary.

This proposes two distinct types in `labelle-core`, propagated through gfx, every backend, the engine, and games, so that confusing one for the other is a compile error rather than a silent rendering fault.

## Why now

gfx v1.29.0 stopped keying its registry by the backend texture id and began minting its own keys (`>= 1 << 31`, labelle-toolkit/labelle-engine#813). That was the correct fix for a real collision. It also silently broke a shipped UI kit:

```zig
// Flying-Platform/flying-platform-labelle, scripts/ui_kit.zig
const pool_id = game.loadTextureFromMemory("png", png);  // engine handle
const handle  = backend_gfx.nativeTextureHandle(pool_id); // wants a BACKEND id
```

`nativeTextureHandle` indexes labelle-bgfx's own `texture_handles` array and returns an invalid handle past `MAX_TEXTURES`. It compiled, ran, and produced a menu with no atlas — no error, just a fallback path. It cost the better part of a day to find, and the compatibility survey on the gfx change missed it precisely because "everyone passes `u32`" makes the dependency invisible.

The type system had every fact needed to reject that line. It was never asked.

## Current state, measured

- `TextureId` (`enum(u32) { invalid = 0, _ }`) exists **only inside labelle-gfx** — 4 `.from()`, 31 `.toInt()`, zero uses in any other repo.
- Every boundary erases it: engine stores `atlas.texture_id: u32`; labelle-bgfx exposes `nativeTextureHandle(id: u32)`; game scripts hold bare `u32`.
- **Eight** `Texture` declarations carry `id: u32` — labelle-bgfx, sokol, raylib, sdl, wgpu, null, nullfixture-backend, and labelle-core's mock.

So gfx's type safety stops at its own edge, which is exactly where the confusion happens.

## Design

Two types in `labelle-core`, the contract every repo already depends on:

```zig
/// Engine-facing texture handle, allocated by gfx's registry.
/// Opaque: never derive one from a backend value.
pub const TextureId = enum(u32) { invalid = 0, _ };

/// A backend's own texture identifier — what that backend's internal
/// tables are keyed by. Created only by the backend when it allocates a
/// texture; everyone else obtains one ONLY by resolving a TextureId.
pub const BackendTextureId = enum(u32) { none = 0, _ };
```

The one legal conversion goes through the registry, which is the only thing that knows the mapping:

```zig
// labelle-gfx
pub fn nativeTextureId(self: *Self, id: TextureId) ?BackendTextureId

// labelle-engine — the seam game scripts use
pub fn nativeTextureId(self: *Self, id: TextureId) ?BackendTextureId
```

**Owner of the mapping.** The `RetainedEngineWith` texture registry (`textures`, keyed by `TextureId`) is the only owner of the `TextureId → BackendTextureId` mapping. gfx's `Renderer.nativeTextureId` and labelle-engine's `game.nativeTextureId` only forward to it and keep no table of their own. The result is `null` for `TextureId.invalid`, for an id the registry never issued, for an unloaded id, and for an id whose backend texture is currently invalidated (surface loss). Callers must handle `null` and never fall back to the raw value.

With that, the FP line above stops compiling: `nativeTextureHandle` takes a `BackendTextureId` and is handed a `TextureId`.

### What this closes

- **#326** becomes a compile error at the call site.
- **#324** — a backend-native id landing on a live minted entry — can no longer happen by accident, because `sprite.texture` is a `TextureId` and a backend value cannot be spelled as one without an explicit cast.

**What the guarantee is, and is not.** This is nominal typing, not unforgeability. A non-exhaustive `enum(u32)` still accepts `@enumFromInt` / `@fromBackingInt` of any integer, and `toInt()` / `@intFromEnum` still expose the raw value. The boundary is:
- core's `TextureId` has **no** `from(u32)` constructor (Open question 1, resolved this way in labelle-core#67);
- sanctioned raw construction happens at each type's **owning boundary** only:
  - a `TextureId` is built by the registry's own `@fromBackingInt`, where it allocates a minted key (`>= TEXTURE_KEY_BASE`), and at the **asset-catalog boundary**: `registerCatalogTexture` retags the caller-owned catalog slot handle (`< TEXTURE_KEY_BASE`) that the catalog allocated. Sprites that reference a catalog handle before its upload completes hold that same retagged value. The two halves of the key space keep the namespaces apart;
  - a `BackendTextureId` is built by a backend where it allocates its own texture-table entry (after step 5), and by the registry's legacy-backend adapter, which wraps a still-`u32` `Texture.id` during the migration (step 2's comptime branch in `nativeTextureId`);
- **transitional `u32` entry points.** Until step 6, the engine's public handle is still a `u32`. gfx entry points that take one and engine `game.nativeTextureId` retag it explicitly at that one entry point. Each retag is a documented compatibility conversion, and it is deleted in step 6. Since #328 phase 4 (labelle-gfx#391), gfx's `drawMesh` and `drawScreenTexture` take a `TextureId` and `createTextureFromPixels` returns one; `registerCatalogTexture`'s catalog handle is the only `u32` texture input left in gfx;
- a raw cast anywhere else, and any conversion that turns one namespace's value into the other type, is a review finding, and it is greppable;
- converting a `BackendTextureId` to an integer and rewrapping it as a `TextureId` is the same kind of explicit, greppable cast.

The types catch accidental confusion (both observed bugs were accidents). They do not stop a deliberate cast.

## Migration

Ordered so every repo compiles at each step. Each hop is a release.

1. **core** — add both types. Purely additive; minor.
2. **gfx** — re-export core's `TextureId` in place of its own; key `textures` on the enum directly rather than `u32`; add `nativeTextureId`. `nativeTextureId` accepts both a `u32` and a `BackendTextureId` `Texture.id` (comptime branch), so backends can migrate one at a time. Every upload path mints a registry key, **including `createTextureFromPixels`** (it used to key by the backend id, `TextureId.from(tex.id)`). Existing `u32` parameters (`drawMesh`'s `texture_id`, `registerCatalogTexture`'s handle) stay `u32` and are retagged at the entry point (see the transitional rule above), so gfx still compiles without `TextureId.from`. No behaviour change for callers. (Phase 4, labelle-gfx#391, later typed `drawMesh`, `drawScreenTexture` and `createTextureFromPixels` as `TextureId`, together with the engine side of step 6.)
3. **engine seam (additive)** — add `game.nativeTextureId(handle) ?BackendTextureId`, forwarding to gfx. It accepts both today's `u32` engine handle (what `loadTextureFromMemory` returns until step 6) and a `TextureId`. Nothing is removed. Not breaking.
4. **games** — FP's `ui_kit.zig` moves to `game.nativeTextureId`, dropping its reach into `game.renderer`. labelle-spine's `atlas_texture_id` and its `rendererObject` packing follow. The game's call site needs the typed backend accessor from step 5, and games may not cast raw values. So each game moves in the **same change** that bumps it to its backend's step-5 release. Step 3 makes the seam available beforehand, so that change is atomic and the game never sees a backend whose accessor it cannot call.
5. **backends** (7 + core's mock) — `Texture.id: BackendTextureId`; internal tables index on `@intFromEnum`. Backend accessors (`nativeTextureHandle`) take `BackendTextureId`. **Breaking** for each backend package. Games adopt it together with step 4.
6. **engine types** — `atlas.texture_id: TextureId`; `loadTextureFromMemory` and `createTextureFromPixels` return `TextureId` instead of `u32`. **Breaking**; needs the `labelle migrate` treatment if any game stores the value.

### Open questions

1. **Keep `TextureId.from(u32)`?** It is the escape hatch that permits exactly the bug being designed out. Options: drop it; rename to `fromRawUnchecked` so uses are greppable; or keep it gfx-private. *Resolved:* dropped. Core's type has no `from` (labelle-core#67), and the registry uses `@fromBackingInt` at its one allocation site (see "What the guarantee is").
2. **Save/load.** Texture ids are runtime-assigned and already meaningless across runs, but anything persisting one needs auditing before `atlas.texture_id` changes type.
3. **Does `BackendTextureId` belong in core, or in a backend-contract module?** Core is where the `Texture` struct contract already lives, which argues for core.
4. **Scale.** Five coordinated releases across nine repos, for two observed bugs: #326 shipped and broke FP's UI kit, and #324 was a real overwrite, fixed in place and pinned by regression tests in `test/root_test.zig` ("a catalog handle and a minted key never collide", "an unregistered minted key draws nothing"). Only #326 was hit in a shipped game. The alternative (type only the backend side) would have caught the incident that occurred for a fraction of the cost — recorded here so the trade is explicit, not forgotten.

## Alternatives considered

- **Typed seam only** (`nativeTextureId` with no new types) — non-breaking and quick; leaves the same silent failure reachable by anyone passing the wrong `u32`.
- **Type only the backend side** (`BackendTextureId`, engine handle stays `u32`). Scope: only labelle-bgfx's `nativeTextureHandle` takes a `BackendTextureId`. The eight `Texture.id` fields stay `u32`, and gfx's `nativeTextureId` wraps the stored `u32` with one explicit `@fromBackingInt` at the registry. Cost: core (add the type) + gfx (seam) + bgfx (one accessor) + one FP call site, so four repos and one breaking release (bgfx), against nine repos and five releases for the full design. It makes #326 a compile error but leaves #324 open. Typing every `Texture.id` instead would put this alternative back at roughly the full design's cost, since all eight backend and mock declarations would migrate.
