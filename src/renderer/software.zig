//! CPU fallback renderer: rasterizes a `frame.Frame` (quads + glyph atlas)
//! into a packed 0xAARRGGBB framebuffer for SHM / XPutImage / GDI present.

const std = @import("std");
const frame_mod = @import("frame.zig");
const Atlas = @import("../font/atlas.zig").Atlas;
const Fonts = @import("../font/fonts.zig").Fonts;

pub const View = frame_mod.View;
pub const cellColors = frame_mod.cellColors;

pub const CellPx = struct { w: u32, h: u32 };

pub const SoftwareRenderer = struct {
    allocator: std.mem.Allocator,
    pixels: []u32,
    width: u32,
    height: u32,
    dirty: bool,
    /// Pixel rows [start, end) touched by the last render.
    damage_y: [2]u32 = .{ 0, 0 },
    /// Pixels hold a complete frame (partial updates are possible).
    valid: bool = false,

    pub fn init(allocator: std.mem.Allocator, cols: u16, rows: u16, cell: CellPx) !SoftwareRenderer {
        const width = @max(1, @as(u32, cols) * cell.w);
        const height = @max(1, @as(u32, rows) * cell.h);
        const pixels = try allocator.alloc(u32, width * height);
        @memset(pixels, 0xFF000000);
        return .{ .allocator = allocator, .pixels = pixels, .width = width, .height = height, .dirty = true };
    }

    pub fn deinit(self: *SoftwareRenderer) void {
        self.allocator.free(self.pixels);
        self.pixels = &.{};
    }

    /// Resize to an exact pixel size (the window size).
    pub fn resizePixels(self: *SoftwareRenderer, width: u32, height: u32) !void {
        const w = @max(1, width);
        const h = @max(1, height);
        if (w == self.width and h == self.height) return;
        const pixels = try self.allocator.alloc(u32, w * h);
        self.allocator.free(self.pixels);
        self.pixels = pixels;
        self.width = w;
        self.height = h;
        self.dirty = true;
        self.valid = false;
        @memset(self.pixels, 0xFF000000);
    }

    pub fn render(self: *SoftwareRenderer, fr: *const frame_mod.Frame, fonts: *const Fonts) void {
        @memset(self.pixels, 0xFF000000 | (fr.clear & 0xFFFFFF));
        for (fr.quads.items) |q| self.drawQuad(q, fonts, 0, self.height);
        self.dirty = true;
        self.damage_y = .{ 0, self.height };
        self.valid = true;
    }

    /// Re-rasterise only the row bands the last `Frame.build` changed
    /// (plus the old/new overlay). Falls back to `render` on full damage.
    /// `damage_y` gets the touched pixel rows (empty when nothing changed).
    pub fn renderDamage(self: *SoftwareRenderer, fr: *const frame_mod.Frame, fonts: *const Fonts) void {
        if (!self.valid or fr.full_damage) return self.render(fr, fonts);
        self.damage_y = .{ 0, 0 };
        if (!fr.changed) return;
        const rows = fr.dirty_rows.items.len;
        const ch: f32 = @floatFromInt(@max(fr.key.cell_h, 1));
        var band_dirty = self.allocator.alloc(bool, rows) catch return self.render(fr, fonts);
        defer self.allocator.free(band_dirty);
        @memcpy(band_dirty, fr.dirty_rows.items);
        for (fr.overlay_px) |maybe| if (maybe) |rect| {
            const r0: usize = @intFromFloat(@max(0, @floor(rect.y / ch)));
            const r1: usize = @intFromFloat(@max(0, @ceil((rect.y + rect.h) / ch)));
            var r = r0;
            while (r < @min(r1, rows)) : (r += 1) band_dirty[r] = true;
        };
        const clear_px = 0xFF000000 | (fr.clear & 0xFFFFFF);
        var r: usize = 0;
        while (r < rows) {
            if (!band_dirty[r]) {
                r += 1;
                continue;
            }
            var e = r + 1;
            while (e < rows and band_dirty[e]) e += 1;
            const y0: u32 = @min(self.height, @as(u32, @intFromFloat(@as(f32, @floatFromInt(r)) * ch)));
            // The last band extends to the window edge (partial row).
            const y1: u32 = if (e == rows) self.height else @min(self.height, @as(u32, @intFromFloat(@as(f32, @floatFromInt(e)) * ch)));
            @memset(self.pixels[@as(usize, y0) * self.width .. @as(usize, y1) * self.width], clear_px);
            var k = r;
            while (k < e) : (k += 1) for (fr.rowQuads(k).bg) |q| self.drawQuad(q, fonts, y0, y1);
            // Glyphs may overhang into neighbouring rows.
            k = if (r > 0) r - 1 else 0;
            while (k < @min(e + 1, rows)) : (k += 1) for (fr.rowQuads(k).fg) |q| self.drawQuad(q, fonts, y0, y1);
            for (fr.overlayQuads()) |q| self.drawQuad(q, fonts, y0, y1);
            if (self.damage_y[1] == 0) self.damage_y[0] = y0;
            self.damage_y[1] = y1;
            r = e;
        }
        self.dirty = true;
    }

    fn drawQuad(self: *SoftwareRenderer, q: frame_mod.Quad, fonts: *const Fonts, clip_y0: u32, clip_y1: u32) void {
        const x0: i64 = @intFromFloat(@round(q.x));
        const y0: i64 = @intFromFloat(@round(q.y));
        const w: i64 = @intFromFloat(@round(q.w));
        const h: i64 = @intFromFloat(@round(q.h));
        const tu0: i64 = @intFromFloat(q.u);
        const tv0: i64 = @intFromFloat(q.v);
        const atlas: *const Atlas = if (q.kind == .colored) &fonts.color_atlas else &fonts.atlas;
        // Texels per pixel: 1 normally; glyphs drawn scaled (zoom settling,
        // double-width lines) are sampled nearest-neighbour.
        const sx: f32 = if (w > 0) q.uw / @as(f32, @floatFromInt(w)) else 1;
        const sy: f32 = if (h > 0) q.vh / @as(f32, @floatFromInt(h)) else 1;
        const unscaled = sx == 1 and sy == 1;
        const fr_: u32 = (q.rgb >> 16) & 0xFF;
        const fg_: u32 = (q.rgb >> 8) & 0xFF;
        const fb_: u32 = q.rgb & 0xFF;
        if (q.kind == .mono and unscaled) return self.drawCoverage(q.rgb, atlas, x0, y0, w, h, tu0, tv0, clip_y0, clip_y1);
        var dy: i64 = 0;
        while (dy < h) : (dy += 1) {
            const py = y0 + dy;
            if (py < clip_y0 or py >= clip_y1 or py >= self.height) continue;
            var dx: i64 = 0;
            while (dx < w) : (dx += 1) {
                const px = x0 + dx;
                if (px < 0 or px >= self.width) continue;
                const idx: usize = @intCast(py * @as(i64, self.width) + px);
                switch (q.kind) {
                    .solid => self.pixels[idx] = 0xFF000000 | (q.rgb & 0xFFFFFF),
                    .mono, .colored => {
                        const tx = if (unscaled) tu0 + dx else tu0 + @as(i64, @intFromFloat(@as(f32, @floatFromInt(dx)) * sx));
                        const ty = if (unscaled) tv0 + dy else tv0 + @as(i64, @intFromFloat(@as(f32, @floatFromInt(dy)) * sy));
                        if (tx < 0 or ty < 0 or tx >= atlas.size or ty >= atlas.size) continue;
                        const ti = @as(usize, @intCast(ty)) * atlas.size + @as(usize, @intCast(tx));
                        if (q.kind == .mono) {
                            // Coverage atlas: one byte per texel.
                            const a: u32 = atlas.pixels[ti];
                            if (a == 0) continue;
                            if (a == 255) {
                                self.pixels[idx] = 0xFF000000 | (q.rgb & 0xFFFFFF);
                                continue;
                            }
                            self.pixels[idx] = blendOver(self.pixels[idx], .{ fr_ * a / 255, fg_ * a / 255, fb_ * a / 255, a });
                            continue;
                        }
                        const t = atlas.pixels[ti * 4 ..][0..4].*;
                        if (t[3] == 0) continue;
                        const src: [4]u32 = .{
                            // Colour atlas holds straight alpha; never tinted.
                            @as(u32, t[0]) * t[3] / 255,
                            @as(u32, t[1]) * t[3] / 255,
                            @as(u32, t[2]) * t[3] / 255,
                            t[3],
                        };
                        self.pixels[idx] = blendOver(self.pixels[idx], src);
                    },
                }
            }
        }
    }

    /// Unscaled glyph from the coverage atlas: the common case, with the
    /// clipping done once per quad instead of per pixel.
    fn drawCoverage(self: *SoftwareRenderer, rgb: u32, atlas: *const Atlas, x0: i64, y0: i64, w: i64, h: i64, tu0: i64, tv0: i64, clip_y0: u32, clip_y1: u32) void {
        const ylo = @max(@max(y0, @as(i64, clip_y0)), y0 - tv0);
        const yhi = @min(@min(y0 + h, @as(i64, @min(clip_y1, self.height))), y0 + @as(i64, atlas.size) - tv0);
        const xlo = @max(@max(x0, 0), x0 - tu0);
        const xhi = @min(@min(x0 + w, @as(i64, self.width)), x0 + @as(i64, atlas.size) - tu0);
        if (ylo >= yhi or xlo >= xhi) return;
        const r: u32 = (rgb >> 16) & 0xFF;
        const g: u32 = (rgb >> 8) & 0xFF;
        const b: u32 = rgb & 0xFF;
        const solid = 0xFF000000 | (rgb & 0xFFFFFF);
        const n: usize = @intCast(xhi - xlo);
        var py = ylo;
        while (py < yhi) : (py += 1) {
            const dst = self.pixels[@as(usize, @intCast(py)) * self.width + @as(usize, @intCast(xlo)) ..][0..n];
            const src = atlas.pixels[@as(usize, @intCast(tv0 + py - y0)) * atlas.size + @as(usize, @intCast(tu0 + xlo - x0)) ..][0..n];
            for (dst, src) |*d, a8| {
                const a: u32 = a8;
                if (a == 0) continue;
                d.* = if (a == 255) solid else blendOver(d.*, .{ r * a / 255, g * a / 255, b * a / 255, a });
            }
        }
    }
};

/// Premultiplied `src` (r,g,b,a 0-255) over opaque 0xAARRGGBB `dst`.
fn blendOver(dst: u32, src: [4]u32) u32 {
    const inv = 255 - src[3];
    const r = src[0] + ((dst >> 16) & 0xFF) * inv / 255;
    const g = src[1] + ((dst >> 8) & 0xFF) * inv / 255;
    const b = src[2] + (dst & 0xFF) * inv / 255;
    const rr: u32 = @min(r, 255);
    const gg: u32 = @min(g, 255);
    const bb: u32 = @min(b, 255);
    return 0xFF000000 | (rr << 16) | (gg << 8) | bb;
}

const Cell = @import("../terminal/terminal.zig").Cell;

test "software renderer allocates framebuffer" {
    var r = try SoftwareRenderer.init(std.testing.allocator, 10, 2, .{ .w = 8, .h = 16 });
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 80), r.width);
    try std.testing.expectEqual(@as(u32, 32), r.height);
    try r.resizePixels(100, 50);
    try std.testing.expectEqual(@as(usize, 5000), r.pixels.len);
}

test "software renderer draws glyph pixels in the fg colour over bg" {
    var f = try Fonts.init(std.testing.allocator, .{ .retro = true });
    defer f.deinit();
    var cells = [_]Cell{ Cell.init(), Cell.init() };
    cells[0].char = 0x2588; // full block
    cells[0].fg_color = 0x00FF00;
    cells[1].bg_color = 0x0000FF;
    var fr = frame_mod.Frame.init(std.testing.allocator);
    defer fr.deinit();
    try fr.build(&f, &cells, 1, 2, 0, 0, .{ .cursor_visible = false });
    var r = try SoftwareRenderer.init(std.testing.allocator, 2, 1, .{ .w = 8, .h = 16 });
    defer r.deinit();
    r.render(&fr, &f);
    try std.testing.expectEqual(@as(u32, 0xFF00FF00), r.pixels[8 * 16 / 2 * 0 + 3]);
    try std.testing.expectEqual(@as(u32, 0xFF0000FF), r.pixels[5 * 16 + 12]);
}

test "software damage render matches a full render" {
    var f = try Fonts.init(std.testing.allocator, .{ .retro = true });
    defer f.deinit();
    var cells: [3 * 4]Cell = undefined;
    for (&cells, 0..) |*c, i| {
        c.* = Cell.init();
        c.char = @intCast('a' + i);
    }
    var fr = frame_mod.Frame.init(std.testing.allocator);
    defer fr.deinit();
    var a = try SoftwareRenderer.init(std.testing.allocator, 4, 3, .{ .w = 8, .h = 16 });
    defer a.deinit();
    var b = try SoftwareRenderer.init(std.testing.allocator, 4, 3, .{ .w = 8, .h = 16 });
    defer b.deinit();
    try fr.build(&f, &cells, 3, 4, 0, 0, .{});
    a.renderDamage(&fr, &f);
    // Change one cell and move the cursor: only rows 0 and 1 are redrawn.
    cells[5].char = 'Z';
    cells[5].bg_color = 0x00FF00;
    try fr.build(&f, &cells, 3, 4, 1, 2, .{});
    try std.testing.expect(!fr.full_damage);
    try std.testing.expectEqual(@as(usize, 2), fr.rows_rebuilt);
    a.renderDamage(&fr, &f);
    try std.testing.expectEqual(@as(u32, 0), a.damage_y[0]);
    try std.testing.expectEqual(@as(u32, 32), a.damage_y[1]);
    b.render(&fr, &f);
    try std.testing.expectEqualSlices(u32, b.pixels, a.pixels);
    // Nothing changed: nothing drawn.
    try fr.build(&f, &cells, 3, 4, 1, 2, .{});
    try std.testing.expect(!fr.changed);
    a.renderDamage(&fr, &f);
    try std.testing.expectEqual(@as(u32, 0), a.damage_y[1]);
}

test "blendOver mixes premultiplied coverage" {
    try std.testing.expectEqual(@as(u32, 0xFF808080), blendOver(0xFF000000, .{ 128, 128, 128, 128 }));
    try std.testing.expectEqual(@as(u32, 0xFFFFFFFF), blendOver(0xFF123456, .{ 255, 255, 255, 255 }));
}

test "colour glyphs are drawn untinted from the RGBA atlas" {
    var f = try Fonts.init(std.testing.allocator, .{ .retro = true });
    defer f.deinit();
    f.beginFrame();
    const got = (try f.color_atlas.alloc(2, 2, 0xE0)).?;
    // Straight alpha: opaque orange, then half-transparent orange.
    f.color_atlas.write(got.rect, &([_]u8{ 255, 128, 0, 255 } ** 2 ++ [_]u8{ 255, 128, 0, 128 } ** 2));
    var px: [2][2]u32 = undefined;
    for ([_]u32{ 0xFFFFFF, 0x00FF00 }, 0..) |fg, i| {
        var fr = frame_mod.Frame.init(std.testing.allocator);
        defer fr.deinit();
        try fr.quads.append(.{ .x = 0, .y = 0, .w = 2, .h = 2, .u = @floatFromInt(got.rect.x), .v = @floatFromInt(got.rect.y), .uw = 2, .vh = 2, .rgb = fg, .kind = .colored });
        var r = try SoftwareRenderer.init(std.testing.allocator, 1, 1, .{ .w = 2, .h = 2 });
        defer r.deinit();
        @memset(r.pixels, 0xFF000000);
        for (fr.quads.items) |q| r.drawQuad(q, &f, 0, r.height);
        px[i] = .{ r.pixels[0], r.pixels[2] };
    }
    // Same pixels whatever the cell colour; edges are not darkened twice.
    try std.testing.expectEqual(px[0], px[1]);
    try std.testing.expectEqual(@as(u32, 0xFFFF8000), px[0][0]);
    try std.testing.expectEqual(@as(u32, 0xFF804000), px[0][1]);
}
