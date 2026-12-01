//! `zig build bench -- atlas`: glyph-atlas pressure, zoom steps and font
//! fallback lookups. Written against the public Fonts/Frame API so the same
//! file measured the old (wipe-on-full) atlas for the before numbers.

const std = @import("std");
const terminal = @import("terminal/terminal.zig");
const frame_mod = @import("renderer/frame.zig");
const fonts_mod = @import("font/fonts.zig");
const Cell = terminal.Cell;
const Fonts = fonts_mod.Fonts;
const Timer = std.time.Timer;

const rows: u16 = 50;
const cols: u16 = 120;

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

fn fillAscii(grid: []Cell) void {
    const line = "The quick brown fox jumps over the lazy dog 0123456789 ~!@#$%^&*() lorem ipsum dolor sit amet, consectetur adipiscing";
    for (grid, 0..) |*c, i| {
        c.* = Cell.init();
        c.char = line[(i % cols + i / cols) % line.len];
    }
}

/// Atlas bytes the GPU would receive for this frame (and clears the dirty
/// state, like the renderer does).
fn uploadBytes(f: *Fonts, last_gen: *[2]u32) usize {
    var total: usize = 0;
    if (@hasField(Fonts, "color_atlas")) {
        inline for (.{ &f.atlas, &f.color_atlas }, 0..) |at, i| {
            if (at.generation != last_gen[i]) {
                last_gen[i] = at.generation;
                _ = at.takeDirty();
                total += @as(usize, at.size) * at.size * at.bpp;
            } else {
                for (at.takeDirty()) |r| total += @as(usize, r.w) * r.h * at.bpp;
            }
        }
    } else {
        const at = &f.atlas;
        if (at.generation != last_gen[0]) {
            last_gen[0] = at.generation;
            _ = at.takeDirty();
            total += @as(usize, at.size) * at.size * 4;
        } else if (at.takeDirty()) |r| total += @as(usize, r.w) * r.h * 4;
    }
    return total;
}

fn epochOf(f: *const Fonts) u32 {
    if (@hasField(Fonts, "epoch")) return f.epoch;
    return f.atlas.epoch;
}

pub fn run(alloc: std.mem.Allocator, out: anytype) !void {
    try out.print("\n## Glyph atlas, zoom and fallback (120x50, JetBrains Mono 11pt)\n\n", .{});
    try churn(alloc, out);
    try zoom(alloc, out);
    try fallback(alloc, out);
}

/// `cat` of a CJK file: every frame scrolls one row and brings 60 glyphs
/// nobody has seen yet. The atlas (512 → 2048 px) fills after ~150 frames.
fn churn(alloc: std.mem.Allocator, out: anytype) !void {
    var f = try Fonts.init(alloc, .{});
    defer f.deinit();
    const grid = try alloc.alloc(Cell, @as(usize, rows) * cols);
    defer alloc.free(grid);
    fillAscii(grid);
    var fr = frame_mod.Frame.init(alloc);
    defer fr.deinit();
    const view = frame_mod.View{ .cursor_visible = false };
    try fr.build(&f, grid, rows, cols, 0, 0, view);
    var gen = [2]u32{ 0, 0 };
    _ = uploadBytes(&f, &gen);

    const frames: usize = 1200;
    var cp: u21 = 0x4E00;
    var sum: u64 = 0;
    var worst: u64 = 0;
    var times = try alloc.alloc(u64, frames);
    defer alloc.free(times);
    var max_up: usize = 0;
    var sum_up: usize = 0;
    var resets: usize = 0;
    var epoch = epochOf(&f);
    // Frames that grew the atlas image (one-off full re-upload) are
    // reported apart from the steady state.
    var growths: usize = 0;
    var steady_worst: u64 = 0;
    var steady_max_up: usize = 0;
    var timer = try Timer.start();
    for (0..frames) |i| {
        std.mem.copyForwards(Cell, grid[0 .. grid.len - cols], grid[cols..]);
        const last = grid[grid.len - cols ..];
        var c: usize = 0;
        while (c + 1 < cols) : (c += 2) {
            last[c] = Cell.init();
            last[c].char = cp;
            last[c].width = 2;
            last[c + 1] = Cell.init();
            last[c + 1].width = 0;
            cp = if (cp >= 0x9FA0) 0x4E00 else cp + 1;
        }
        const size0 = f.atlas.size;
        timer.reset();
        try fr.build(&f, grid, rows, cols, 0, 0, view);
        const t = timer.read();
        const grew = f.atlas.size != size0;
        times[i] = t;
        sum += t;
        worst = @max(worst, t);
        const up = uploadBytes(&f, &gen);
        max_up = @max(max_up, up);
        sum_up += up;
        const wiped = epochOf(&f) != epoch;
        if (wiped) {
            resets += 1;
            epoch = epochOf(&f);
        }
        if (grew) growths += 1;
        if (!grew and !wiped) {
            steady_worst = @max(steady_worst, t);
            steady_max_up = @max(steady_max_up, up);
        }
    }
    std.mem.sort(u64, times, {}, std.sort.asc(u64));
    try out.print("| atlas churn: {d} frames of scrolling CJK (60 new glyphs/frame) | |\n|---|---:|\n", .{frames});
    try out.print("| frame build avg / p99 / worst | {d:.2} / {d:.2} / {d:.2} ms |\n", .{ ms(sum / frames), ms(times[frames * 99 / 100]), ms(worst) });
    try out.print("| atlas upload per frame avg / worst | {d:.1} / {d:.1} KiB |\n", .{ @as(f64, @floatFromInt(sum_up / frames)) / 1024, @as(f64, @floatFromInt(max_up)) / 1024 });
    try out.print("| full atlas wipes | {d} |\n", .{resets});
    try out.print("| frames that grew the atlas image (one-off full upload) | {d} |\n", .{growths});
    try out.print("| other frames: worst build / worst upload | {d:.2} ms / {d:.1} KiB |\n", .{ ms(steady_worst), @as(f64, @floatFromInt(steady_max_up)) / 1024 });
}

/// Ctrl+= pressed 8 times quickly, then Ctrl+- 8 times.
fn zoom(alloc: std.mem.Allocator, out: anytype) !void {
    var f = try Fonts.init(alloc, .{});
    defer f.deinit();
    const grid = try alloc.alloc(Cell, @as(usize, rows) * cols);
    defer alloc.free(grid);
    fillAscii(grid);
    var fr = frame_mod.Frame.init(alloc);
    defer fr.deinit();
    const view = frame_mod.View{ .cursor_visible = false };
    try fr.build(&f, grid, rows, cols, 0, 0, view);
    var gen = [2]u32{ 0, 0 };
    _ = uploadBytes(&f, &gen);
    var step_up: usize = 0;
    var settle_up: usize = 0;
    var sum: u64 = 0;
    var worst: u64 = 0;
    var settle_sum: u64 = 0;
    var settles: u64 = 0;
    var timer = try Timer.start();
    inline for (.{ 1, -1 }) |dir| {
        for (0..8) |_| {
            timer.reset();
            _ = try f.zoom(dir);
            try fr.build(&f, grid, rows, cols, 0, 0, view);
            const t = timer.read();
            sum += t;
            worst = @max(worst, t);
            step_up += uploadBytes(&f, &gen);
        }
        if (@hasDecl(Fonts, "settleZoom")) {
            timer.reset();
            _ = try f.settleZoom();
            try fr.build(&f, grid, rows, cols, 0, 0, view);
            settle_sum += timer.read();
            settles += 1;
            settle_up += uploadBytes(&f, &gen);
        }
    }
    try out.print("\n| zoom: 16 rapid steps (zoom + next frame) | |\n|---|---:|\n", .{});
    try out.print("| per step avg / worst | {d:.2} / {d:.2} ms |\n", .{ ms(sum / 16), ms(worst) });
    try out.print("| atlas upload per step avg | {d:.1} KiB |\n", .{@as(f64, @floatFromInt(step_up / 16)) / 1024});
    if (settles > 0) {
        try out.print("| settle (120 ms after the last step: re-size faces, re-rasterize visible glyphs) | {d:.2} ms |\n", .{ms(settle_sum / settles)});
        try out.print("| atlas upload per settle | {d:.1} KiB |\n", .{@as(f64, @floatFromInt(settle_up / settles)) / 1024});
    }
}

fn fallback(alloc: std.mem.Allocator, out: anytype) !void {
    var f = try Fonts.init(alloc, .{});
    defer f.deinit();
    const grid = try alloc.alloc(Cell, @as(usize, rows) * cols);
    defer alloc.free(grid);
    fillAscii(grid);
    var fr = frame_mod.Frame.init(alloc);
    defer fr.deinit();
    const view = frame_mod.View{ .cursor_visible = false };
    try fr.build(&f, grid, rows, cols, 0, 0, view);
    try out.print("\n| font fallback | |\n|---|---:|\n", .{});
    const firsts = [_]struct { name: []const u8, cp: u21, wide: bool }{
        .{ .name = "first CJK frame (日)", .cp = 0x65E5, .wide = true },
        .{ .name = "first emoji frame (😀)", .cp = 0x1F600, .wide = true },
        .{ .name = "first Hangul frame (한)", .cp = 0xD55C, .wide = true },
        .{ .name = "first Devanagari frame (क)", .cp = 0x0915, .wide = false },
    };
    var timer = try Timer.start();
    for (firsts, 0..) |s, i| {
        const at = (i + 1) * cols;
        grid[at] = Cell.init();
        grid[at].char = s.cp;
        if (s.wide) {
            grid[at].width = 2;
            grid[at + 1] = Cell.init();
            grid[at + 1].width = 0;
        }
        timer.reset();
        try fr.build(&f, grid, rows, cols, 0, 0, view);
        try out.print("| {s} | {d:.2} ms |\n", .{ s.name, ms(timer.read()) });
    }
    const fs = f.faces orelse return;
    // New code points in blocks that already have a fallback face.
    timer.reset();
    var n: usize = 0;
    var cp: u21 = 0x5000;
    while (cp < 0x5000 + 2000) : (cp += 1) {
        _ = fs.resolve(cp, .regular, false);
        n += 1;
    }
    const t1 = timer.read();
    try out.print("| 2000 new CJK code points (block already resolved), per lookup | {d:.2} µs |\n", .{@as(f64, @floatFromInt(t1)) / 1e3 / @as(f64, @floatFromInt(n))});
    // Code points no installed font covers (plane-16 private use): each
    // one used to run a full fontconfig sort.
    timer.reset();
    cp = 0x10FF00;
    while (cp < 0x10FF00 + 200) : (cp += 1) _ = fs.resolve(cp, .regular, false);
    const t2 = timer.read();
    try out.print("| 200 uncovered code points (one block), per lookup | {d:.3} ms |\n", .{ms(t2) / 200});
    // Scattered blocks: symbols, arrows, math, box, CJK ext, Hangul, Thai...
    timer.reset();
    const starts = [_]u21{ 0x2190, 0x2200, 0x2300, 0x25A0, 0x2700, 0x0E00, 0x0590, 0x0600, 0x1100, 0x3040, 0x30A0, 0xAC00, 0x3400, 0x1F300, 0x1D400 };
    var m: usize = 0;
    for (starts) |s| {
        var k: u21 = 0;
        while (k < 64) : (k += 1) {
            _ = fs.resolve(s + k, .regular, false);
            m += 1;
        }
    }
    try out.print("| {d} code points across 15 script blocks, per lookup | {d:.1} µs |\n", .{ m, @as(f64, @floatFromInt(timer.read())) / 1e3 / @as(f64, @floatFromInt(m)) });
}
