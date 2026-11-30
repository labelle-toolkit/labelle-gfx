/// Coordinate space for a layer
pub const LayerSpace = enum {
    /// World-space: camera transforms apply
    world,
    /// Screen-space: fixed to screen, no camera transforms.
    /// Pillarboxed/letterboxed by the backend's aspect-fit so design
    /// coordinates map correctly regardless of the physical framebuffer
    /// aspect.
    screen,
    /// Like `screen`, but bypasses the aspect-preserving fit and stretches
    /// to fill the entire physical framebuffer. Useful for backdrops /
    /// skies / parallax that should cover the pillarbox bars left by the
    /// game's design canvas. Use sparingly — content on this layer WILL
    /// be horizontally/vertically stretched on devices whose aspect
    /// ratio doesn't match the design.
    ///
    /// **What stretches is the CANVAS-to-framebuffer mapping.** A sprite's
    /// pixels really are stretched on screen — possibly non-uniformly —
    /// but its DESIGN-SPACE bounds are unchanged, and nothing resizes a
    /// sprite to fit the canvas for you. Those are different statements
    /// and the difference is the whole trap: a backdrop authored for one
    /// canvas leaves a gap on a bigger one, and that gap looks exactly
    /// like a broken fit.
    ///
    /// So size backdrops FROM the design canvas rather than hardcoding the
    /// dimensions they were authored at. This cost real time to diagnose
    /// in labelle-bgfx#42, where a backdrop scaled for a 1024-wide canvas
    /// left the right ~256px of a 1280-wide one uncovered while the fit
    /// was correct throughout, on both the shape and sprite draw paths.
    ///
    /// ## What the coverage guarantee actually covers
    ///
    /// "Canvas-sized content covers the window" holds for a **fixed design
    /// canvas on a PINNED layer**. Outside that, check your own case:
    ///
    ///   * **Design that follows the physical size.** The canvas is not
    ///     always fixed — a backend whose design size is never set falls
    ///     back to the live screen size (labelle-raylib's
    ///     `getDesignWidth`/`getDesignHeight` do exactly that), and a
    ///     project that re-sets it on resize is choosing the same thing.
    ///     There, widening the window DOES widen the canvas, and
    ///     canvas-derived content has to be re-derived rather than
    ///     computed once.
    ///   * **Camera-bound `screen_fill`.** A non-null `camera` tag
    ///     overrides pinning, and the renderer runs the layer inside
    ///     `cam.begin()` — so pan and zoom move this layer's content too.
    ///     Covering the canvas at rest does not mean covering it once the
    ///     camera has moved; give such a backdrop overscan, or leave it
    ///     pinned.
    ///
    /// Where the canvas size comes from depends on which of the two modes
    /// above you are in: an explicitly configured fixed canvas is
    /// `project.labelle`'s `.width` / `.height`, while a dynamic one is
    /// whatever the backend reports (`getDesignWidth` / `getDesignHeight`
    /// after a `setDesignSize`). Either way it is the DESIGN canvas, not
    /// the physical framebuffer.
    screen_fill,
};

/// Configuration for a render layer
pub const LayerConfig = struct {
    space: LayerSpace = .world,
    order: i8 = 0,
    visible: bool = true,
    /// The camera-tag this layer is transformed by (camera-bound layers,
    /// labelle-engine#723/#724). A comptime string naming a camera tag (see
    /// `CameraManager.setTag`). The renderer draws this layer through every
    /// active camera carrying that tag.
    ///
    /// `null` (the default) means "use the implicit binding":
    ///   - `.world` layers bind to the implicit `"main"` tag.
    ///   - `.screen` / `.screen_fill` layers stay pinned (no camera
    ///     transform), aspect-fit as their `space` describes.
    ///
    /// A NON-null tag on a screen-space layer OVERRIDES pinning — the layer
    /// then receives that camera's transform (parallax); `space` keeps only
    /// its fit meaning (`.screen` = aspect-fit, `.screen_fill` = fill).
    camera: ?[]const u8 = null,
};

/// Default layer set for simple games
pub const DefaultLayers = enum {
    background,
    world,
    ui,

    pub fn config(self: DefaultLayers) LayerConfig {
        return switch (self) {
            .background => .{ .space = .screen, .order = -10 },
            .world => .{ .space = .world, .order = 0 },
            .ui => .{ .space = .screen, .order = 10 },
        };
    }
};

/// Get the number of layers in a layer enum
pub fn layerCount(comptime LayerEnum: type) comptime_int {
    return @typeInfo(LayerEnum).@"enum".field_names.len;
}

/// Get layers sorted by render order (lower order = rendered first).
/// Must be called at comptime.
pub fn getSortedLayers(comptime LayerEnum: type) [layerCount(LayerEnum)]LayerEnum {
    comptime {
        const values = @typeInfo(LayerEnum).@"enum".field_values;
        var layers: [values.len]LayerEnum = undefined;
        for (values, 0..) |value, i| {
            layers[i] = @fromBackingInt(value);
        }
        // Insertion sort by order
        for (1..layers.len) |i| {
            const key = layers[i];
            var j: usize = i;
            while (j > 0 and key.config().order < layers[j - 1].config().order) {
                layers[j] = layers[j - 1];
                j -= 1;
            }
            layers[j] = key;
        }
        return layers;
    }
}
