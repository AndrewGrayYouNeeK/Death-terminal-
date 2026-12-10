//! CPU-side glyph atlas: one square image (1 byte/px coverage for text, or
//! 4 bytes/px RGBA for colour glyphs) packed into shelves whose height is
//! quantised into buckets.
//!
//! Every glyph owns a slot. Slots that no cached frame row references
//! (`refs == 0`) sit on an intrusive LRU list per height bucket; when the
//! atlas is full at `max_size`, a new glyph takes over the least recently
//! used slot of its bucket that is wide enough. Slots touched while the
//! current frame is being built (`stamp == frame`) are never taken, so
//! the frame under construction never loses a glyph it already placed.
//! Only when every candidate is in use does `alloc` return null (the
//! caller then falls back to `reset`).
//!
//! Writes are recorded as a short list of dirty rects that the renderer
//! uploads in one staging copy per frame.

const std = @import("std");

pub const Rect = struct { x: u32, y: u32, w: u32, h: u32 };

pub const Format = enum { gray, rgba };

pub const none: u32 = std.math.maxInt(u32);
/// Cache key of a slot that holds nothing reusable.
pub const no_key: u64 = std.math.maxInt(u64);

const Shelf = struct {
    y: u32,
    h: u32,
    /// Height bucket the shelf serves (<= h).
    cls: u32,
    /// Bump pointer for never-used space.
    x: u32,
};

pub const Slot = struct {
    x: u32,
    y: u32,
    /// Reserved width/height including padding.
    w: u32,
    cls: u32,
    key: u64 = no_key,
    refs: u32 = 0,
    stamp: u32 = 0,
    prev: u32 = none,
    next: u32 = none,
    listed: bool = false,
};

const List = struct { head: u32 = none, tail: u32 = none, len: u32 = 0 };

pub const Alloc = struct { slot: u32, rect: Rect };

pub const Stats = struct {
    evictions: u64 = 0,
    shelf_reclaims: u64 = 0,
    resets: u64 = 0,
};

pub const Atlas = struct {
    allocator: std.mem.Allocator,
    format: Format,
    /// Text glyphs between half and a full cell high share one bucket (see
    /// `classOf`); set from the cell height by `Fonts`. 0 = off.
    cell_h: u32 = 0,
    /// Bytes per pixel (1 or 4).
    bpp: u32,
    size: u32,
    max_size: u32,
    pixels: []u8,
    shelves: std.ArrayListUnmanaged(Shelf) = .{},
    slots: std.ArrayListUnmanaged(Slot) = .{},
    lists: std.AutoHashMapUnmanaged(u32, List) = .{},
    /// Bumped whenever the image is reallocated or cleared; the GPU side
    /// must re-create/re-upload everything when it changes.
    generation: u32 = 1,
    /// Bumped by `reset` (every slot handed out before is invalid).
    epoch: u32 = 1,
    /// Current frame stamp (see `beginFrame`).
    frame: u32 = 1,
    /// Keys of glyphs evicted by `alloc`; the owner drops them from its
    /// cache and clears the list.
    evicted: std.ArrayListUnmanaged(u64) = .{},
    dirty: [max_dirty]Rect = undefined,
    dirty_len: usize = 0,
    stats: Stats = .{},

    pub const padding: u32 = 1;
    pub const max_dirty = 32;
    /// LRU entries inspected per allocation before giving up on a bucket.
    const max_walk = 512;

    pub fn init(allocator: std.mem.Allocator, format: Format, initial: u32, max_size: u32) !Atlas {
        const size = @min(initial, max_size);
        const bpp: u32 = if (format == .gray) 1 else 4;
        const pixels = try allocator.alloc(u8, @as(usize, size) * size * bpp);
        @memset(pixels, 0);
        return .{ .allocator = allocator, .format = format, .bpp = bpp, .size = size, .max_size = max_size, .pixels = pixels };
    }

    pub fn deinit(self: *Atlas) void {
        self.allocator.free(self.pixels);
        self.shelves.deinit(self.allocator);
        self.slots.deinit(self.allocator);
        self.lists.deinit(self.allocator);
        self.evicted.deinit(self.allocator);
        self.* = undefined;
    }

    /// Bucket for a padded height. Most text glyphs (CJK, letters with
    /// ascenders) are a little shorter than the cell; one class for all of
    /// them keeps a full atlas from splitting into many small buckets that
    /// cannot borrow from each other while the screen pins every shelf.
    pub fn classOf(self: *const Atlas, ph: u32) u32 {
        if (self.cell_h > 0) {
            const full = bucket(self.cell_h + padding);
            if (ph <= full and ph * 2 > full) return full;
        }
        return bucket(ph);
    }

    /// Height bucket for a padded height: 4 px steps up to 64, 16 px above.
    pub fn bucket(ph: u32) u32 {
        if (ph <= 64) return @max(4, (ph + 3) / 4 * 4);
        return (ph + 15) / 16 * 16;
    }

    /// Start a new frame: glyphs touched from now on are protected from
    /// eviction until the next `beginFrame`.
    pub fn beginFrame(self: *Atlas) void {
        self.frame +%= 1;
        if (self.frame == 0) self.frame = 1;
    }

    /// Drop every glyph (keeps the current size).
    pub fn reset(self: *Atlas) void {
        @memset(self.pixels, 0);
        self.shelves.clearRetainingCapacity();
        self.slots.clearRetainingCapacity();
        self.lists.clearRetainingCapacity();
        self.evicted.clearRetainingCapacity();
        self.generation +%= 1;
        self.epoch +%= 1;
        self.dirty_len = 0;
        self.stats.resets += 1;
    }

    // ------------------------------------------------------------ LRU list

    /// Slot widths are rounded up to 2 px so glyphs of nearly the same
    /// width share slots (and LRU lists) without wasting much room.
    pub fn wclass(pw: u32) u32 {
        return (pw + 1) / 2 * 2;
    }

    /// Free slots are listed per (height bucket, width class): the head of
    /// a list is always wide enough, so a lookup never walks past slots
    /// that are too narrow.
    fn listKey(cls: u32, w: u32) u32 {
        return (cls << 16) | w;
    }

    fn keyOf(self: *const Atlas, i: u32) u32 {
        const s = self.slots.items[i];
        return listKey(s.cls, s.w);
    }

    fn listOf(self: *Atlas, k: u32) *List {
        const gop = self.lists.getOrPut(self.allocator, k) catch unreachable; // ensured by alloc
        if (!gop.found_existing) gop.value_ptr.* = .{};
        return gop.value_ptr;
    }

    fn unlink(self: *Atlas, i: u32) void {
        const s = &self.slots.items[i];
        if (!s.listed) return;
        const l = self.lists.getPtr(listKey(s.cls, s.w)).?;
        if (s.prev != none) self.slots.items[s.prev].next = s.next else l.head = s.next;
        if (s.next != none) self.slots.items[s.next].prev = s.prev else l.tail = s.prev;
        s.prev = none;
        s.next = none;
        s.listed = false;
        l.len -= 1;
    }

    /// Append at the most-recently-used end.
    fn pushTail(self: *Atlas, i: u32) void {
        const l = self.listOf(self.keyOf(i));
        const s = &self.slots.items[i];
        s.prev = l.tail;
        s.next = none;
        if (l.tail != none) self.slots.items[l.tail].next = i else l.head = i;
        l.tail = i;
        s.listed = true;
        l.len += 1;
    }

    /// Insert at the least-recently-used end (first to be reused).
    fn pushHead(self: *Atlas, i: u32) void {
        const l = self.listOf(self.keyOf(i));
        const s = &self.slots.items[i];
        s.next = l.head;
        s.prev = none;
        if (l.head != none) self.slots.items[l.head].prev = i else l.tail = i;
        l.head = i;
        s.listed = true;
        l.len += 1;
    }

    // ------------------------------------------------------- slot lifetime

    /// The glyph in `slot` is used by the frame being built.
    pub fn touch(self: *Atlas, slot: u32) void {
        if (slot == none) return;
        const s = &self.slots.items[slot];
        s.stamp = self.frame;
        // Unpinned glyphs move to the most-recently-used end.
        if (s.listed and self.lists.getPtr(listKey(s.cls, s.w)).?.tail != slot) {
            self.unlink(slot);
            self.pushTail(slot);
        }
    }

    /// A cached frame row references `slot`: it cannot be evicted until
    /// the matching `unpin`.
    pub fn pin(self: *Atlas, slot: u32) void {
        if (slot == none) return;
        const s = &self.slots.items[slot];
        if (s.refs == 0) self.unlink(slot);
        s.refs += 1;
    }

    pub fn unpin(self: *Atlas, slot: u32) void {
        if (slot == none) return;
        const s = &self.slots.items[slot];
        std.debug.assert(s.refs > 0);
        s.refs -= 1;
        if (s.refs == 0) {
            if (s.key == no_key) self.pushHead(slot) else self.pushTail(slot);
        }
    }

    /// Forget every glyph's cache key without touching pixels (zoom
    /// settled: nothing at the old size will be looked up again). Free
    /// slots go to the front of their LRU list; pinned ones follow when
    /// their rows are rebuilt.
    pub fn orphanAll(self: *Atlas) void {
        for (self.slots.items, 0..) |*s, i| {
            s.key = no_key;
            if (s.refs == 0) {
                self.unlink(@intCast(i));
                self.pushHead(@intCast(i));
            }
        }
    }

    pub fn liveSlots(self: *const Atlas) usize {
        var n: usize = 0;
        for (self.slots.items) |s| n += @intFromBool(s.key != no_key);
        return n;
    }

    // ---------------------------------------------------------- allocation

    /// Reserve room for a w*h glyph cached under `key`. Grows the image up
    /// to `max_size`, then reuses the least recently used free slot of the
    /// same height bucket (its old key is appended to `evicted`). Returns
    /// null when every candidate is in use by the current or a cached frame.
    pub fn alloc(self: *Atlas, w: u32, h: u32, key: u64) !?Alloc {
        if (w == 0 or h == 0) return Alloc{ .slot = none, .rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 } };
        const pw = wclass(w + padding);
        const ph = h + padding;
        if (ph > self.max_size or pw > self.max_size) return null;
        const cls = self.classOf(ph);
        try self.lists.ensureUnusedCapacity(self.allocator, 2);
        try self.slots.ensureUnusedCapacity(self.allocator, 1);
        try self.shelves.ensureUnusedCapacity(self.allocator, 1);
        try self.evicted.ensureUnusedCapacity(self.allocator, 1);
        while (true) {
            if (self.bump(pw, cls)) |i| return self.claim(i, w, h, key);
            if (self.size >= self.max_size) break;
            try self.grow();
        }
        if (self.reuse(pw, cls)) |i| return self.claim(i, w, h, key);
        // A rare height (a flat stroke, a tall symbol) may have no free slot
        // of its own: borrow one from a taller bucket (up to 4x) before
        // rearranging shelves. The slot stays in its own bucket afterwards.
        var up = cls;
        while (true) {
            up = bucket(up + 1);
            if (up > cls * 4 or up > self.size) break;
            if (self.reuse(pw, up)) |i| return self.claim(i, w, h, key);
        }
        for ([_]u32{ cls * 2, std.math.maxInt(u32) }) |max_h| {
            if (try self.reclaimShelf(cls, max_h)) {
                if (self.bump(pw, cls)) |i| return self.claim(i, w, h, key);
            }
        }
        return null;
    }

    /// Fresh space: an open shelf of this bucket, or a new shelf.
    fn bump(self: *Atlas, pw: u32, cls: u32) ?u32 {
        var shelf: ?*Shelf = null;
        for (self.shelves.items) |*s| {
            if (s.cls == cls and s.x + pw <= self.size) {
                shelf = s;
                break;
            }
        }
        if (shelf == null) {
            if (cls > self.size) return null;
            var top: u32 = 0;
            for (self.shelves.items) |s| top = @max(top, s.y + s.h);
            if (top + cls > self.size) return null;
            self.shelves.appendAssumeCapacity(.{ .y = top, .h = cls, .cls = cls, .x = 0 });
            shelf = &self.shelves.items[self.shelves.items.len - 1];
        }
        const s = shelf.?;
        const i: u32 = @intCast(self.slots.items.len);
        self.slots.appendAssumeCapacity(.{ .x = s.x, .y = s.y, .w = pw, .cls = cls });
        s.x += pw;
        return i;
    }

    /// LRU slot of the bucket that is free (not pinned, not used by the
    /// frame being built) and wide enough.
    fn reuse(self: *Atlas, pw: u32, cls: u32) ?u32 {
        // Exact width class first, then wider ones (up to 2x).
        var wc = pw;
        while (wc <= pw * 2 and wc <= self.size) : (wc += 2) {
            if (self.reuseFrom(listKey(cls, wc), pw)) |i| return i;
        }
        return null;
    }

    fn reuseFrom(self: *Atlas, k: u32, pw: u32) ?u32 {
        const l = self.lists.getPtr(k) orelse return null;
        var i = l.head;
        var walked: usize = 0;
        while (i != none and walked < max_walk) : (walked += 1) {
            const s = &self.slots.items[i];
            const next = s.next;
            if (s.stamp != self.frame and s.w >= pw) {
                self.unlink(i);
                if (s.key != no_key) {
                    self.evicted.appendAssumeCapacity(s.key);
                    self.stats.evictions += 1;
                }
                s.key = no_key;
                return i;
            }
            i = next;
        }
        return null;
    }

    /// Last resort before a full reset: hand a whole shelf of another
    /// bucket (tall enough, not too wasteful) whose glyphs are all free to
    /// `cls`. Evicted keys go to `evicted`.
    fn reclaimShelf(self: *Atlas, cls: u32, max_h: u32) !bool {
        shelves: for (self.shelves.items) |*sh| {
            if (sh.cls == cls or sh.h < cls or sh.h > max_h) continue;
            for (self.slots.items) |s| {
                if (s.y != sh.y) continue;
                if (s.refs > 0 or s.stamp == self.frame) continue :shelves;
            }
            // Count keys first so `evicted` can take them all.
            var n: usize = 0;
            for (self.slots.items) |s| if (s.y == sh.y and s.key != no_key) {
                n += 1;
            };
            try self.evicted.ensureUnusedCapacity(self.allocator, n + 1);
            // Retire the shelf's slots: they become zero-width tombstones
            // that are never listed again.
            for (self.slots.items, 0..) |*s, i| {
                if (s.y != sh.y) continue;
                self.unlink(@intCast(i));
                if (s.key != no_key) {
                    self.evicted.appendAssumeCapacity(s.key);
                    self.stats.evictions += 1;
                }
                s.key = no_key;
                s.w = 0;
                s.y = std.math.maxInt(u32);
            }
            sh.cls = cls;
            sh.x = 0;
            self.clearRect(.{ .x = 0, .y = sh.y, .w = self.size, .h = sh.h });
            self.stats.shelf_reclaims += 1;
            return true;
        }
        return false;
    }

    fn claim(self: *Atlas, i: u32, w: u32, h: u32, key: u64) Alloc {
        const s = &self.slots.items[i];
        s.key = key;
        s.stamp = self.frame;
        s.refs = 0;
        // Wipe what a previous, larger glyph left in the slot.
        self.clearRect(.{ .x = s.x, .y = s.y, .w = s.w, .h = s.cls });
        self.pushTail(i);
        return .{ .slot = i, .rect = .{ .x = s.x, .y = s.y, .w = w, .h = h } };
    }

    fn clearRect(self: *Atlas, r_in: Rect) void {
        const r = Rect{ .x = r_in.x, .y = r_in.y, .w = @min(r_in.w, self.size -| r_in.x), .h = @min(r_in.h, self.size -| r_in.y) };
        if (r.w == 0 or r.h == 0) return;
        var y: u32 = 0;
        while (y < r.h) : (y += 1) {
            const o = (@as(usize, r.y + y) * self.size + r.x) * self.bpp;
            @memset(self.pixels[o..][0 .. r.w * self.bpp], 0);
        }
        self.markDirty(r);
    }

    /// Double the side length, keeping existing pixels in place (so
    /// already-issued rects stay valid; UVs must be renormalised).
    fn grow(self: *Atlas) !void {
        const new_size = @min(self.size * 2, self.max_size);
        const pixels = try self.allocator.alloc(u8, @as(usize, new_size) * new_size * self.bpp);
        @memset(pixels, 0);
        const row = @as(usize, self.size) * self.bpp;
        var y: usize = 0;
        while (y < self.size) : (y += 1) {
            @memcpy(pixels[y * new_size * self.bpp ..][0..row], self.pixels[y * row ..][0..row]);
        }
        self.allocator.free(self.pixels);
        self.pixels = pixels;
        self.size = new_size;
        self.generation +%= 1;
        self.dirty_len = 0;
    }

    // -------------------------------------------------------------- pixels

    /// Copy RGBA rows into `r` (rgba atlas) and mark it dirty.
    pub fn write(self: *Atlas, r: Rect, rgba: []const u8) void {
        std.debug.assert(self.format == .rgba);
        std.debug.assert(rgba.len >= @as(usize, r.w) * r.h * 4);
        var y: u32 = 0;
        while (y < r.h) : (y += 1) {
            const dst = self.pixels[((r.y + y) * self.size + r.x) * 4 ..][0 .. r.w * 4];
            @memcpy(dst, rgba[y * r.w * 4 ..][0 .. r.w * 4]);
        }
        self.markDirty(r);
    }

    /// Write single-channel coverage (gray atlas).
    pub fn writeAlpha(self: *Atlas, r: Rect, alpha: []const u8) void {
        std.debug.assert(self.format == .gray);
        std.debug.assert(alpha.len >= @as(usize, r.w) * r.h);
        var y: u32 = 0;
        while (y < r.h) : (y += 1) {
            @memcpy(self.pixels[(r.y + y) * self.size + r.x ..][0..r.w], alpha[y * r.w ..][0..r.w]);
        }
        self.markDirty(r);
    }

    fn markDirty(self: *Atlas, r: Rect) void {
        if (r.w == 0 or r.h == 0) return;
        // Merge with an overlapping or touching rect; otherwise append.
        for (self.dirty[0..self.dirty_len]) |*d| {
            if (r.x <= d.x + d.w and d.x <= r.x + r.w and r.y <= d.y + d.h and d.y <= r.y + r.h) {
                d.* = unite(d.*, r);
                return;
            }
        }
        if (self.dirty_len < max_dirty) {
            self.dirty[self.dirty_len] = r;
            self.dirty_len += 1;
            return;
        }
        // Full: merge the two rects (the new one included) whose union adds
        // the least area, so scattered LRU slots don't fold into one
        // atlas-sized upload.
        var all: [max_dirty + 1]Rect = undefined;
        @memcpy(all[0..max_dirty], self.dirty[0..max_dirty]);
        all[max_dirty] = r;
        var best_i: usize = 0;
        var best_j: usize = 1;
        var best_cost: u64 = std.math.maxInt(u64);
        for (all, 0..) |a, i| {
            for (all[i + 1 ..], i + 1..) |b, j| {
                const cost = area(unite(a, b)) - @min(area(unite(a, b)), area(a) + area(b));
                if (cost < best_cost) {
                    best_cost = cost;
                    best_i = i;
                    best_j = j;
                }
            }
        }
        all[best_i] = unite(all[best_i], all[best_j]);
        all[best_j] = all[max_dirty];
        @memcpy(self.dirty[0..max_dirty], all[0..max_dirty]);
    }

    fn area(r: Rect) u64 {
        return @as(u64, r.w) * r.h;
    }

    fn unite(a: Rect, b: Rect) Rect {
        const x0 = @min(a.x, b.x);
        const y0 = @min(a.y, b.y);
        const x1 = @max(a.x + a.w, b.x + b.w);
        const y1 = @max(a.y + a.h, b.y + b.h);
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    /// Regions written since the last call. The slice is valid until the
    /// next write.
    pub fn takeDirty(self: *Atlas) []const Rect {
        const n = self.dirty_len;
        self.dirty_len = 0;
        return self.dirty[0..n];
    }

    /// Coverage (gray) or RGBA texel at (x, y), as 4 bytes. Gray atlases
    /// return (a, a, a, a).
    pub fn texel(self: *const Atlas, x: u32, y: u32) [4]u8 {
        const o = (@as(usize, y) * self.size + x) * self.bpp;
        if (self.bpp == 1) {
            const a = self.pixels[o];
            return .{ a, a, a, a };
        }
        return self.pixels[o..][0..4].*;
    }
};

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn fillGlyph(a: *Atlas, r: Rect, v: u8) void {
    var buf: [64 * 64]u8 = undefined;
    @memset(buf[0 .. r.w * r.h], v);
    a.writeAlpha(r, buf[0 .. r.w * r.h]);
}

fn glyphIs(a: *const Atlas, r: Rect, v: u8) bool {
    var y: u32 = 0;
    while (y < r.h) : (y += 1) {
        var x: u32 = 0;
        while (x < r.w) : (x += 1) if (a.texel(r.x + x, r.y + y)[3] != v) return false;
    }
    return true;
}

test "shelf packing places glyphs side by side without overlap" {
    var a = try Atlas.init(testing.allocator, .gray, 64, 64);
    defer a.deinit();
    const r1 = (try a.alloc(10, 12, 1)).?.rect;
    const r2 = (try a.alloc(10, 12, 2)).?.rect;
    const r3 = (try a.alloc(10, 30, 3)).?.rect;
    try testing.expectEqual(@as(u32, 0), r1.x);
    try testing.expectEqual(r1.y, r2.y);
    try testing.expect(r2.x >= r1.x + r1.w + Atlas.padding);
    try testing.expect(r3.y >= r1.y + r1.h); // taller glyph opens a new shelf
}

test "atlas grows and keeps existing pixels" {
    var a = try Atlas.init(testing.allocator, .gray, 16, 64);
    defer a.deinit();
    const r = (try a.alloc(4, 4, 1)).?.rect;
    fillGlyph(&a, r, 200);
    const gen = a.generation;
    _ = (try a.alloc(30, 30, 2)).?;
    try testing.expect(a.size > 16);
    try testing.expect(a.generation != gen);
    try testing.expectEqual(@as(u8, 200), a.texel(r.x + 1, r.y + 1)[3]);
}

test "full atlas evicts the least recently used glyph of the bucket" {
    var a = try Atlas.init(testing.allocator, .gray, 32, 32);
    defer a.deinit();
    // 15x15 (+1 padding) → 16 px bucket: 2 shelves of 2 slots.
    var got: [4]Alloc = undefined;
    for (&got, 0..) |*g, k| g.* = (try a.alloc(15, 15, k)).?;
    a.beginFrame();
    // Use 1, 2, 3 again (in that order) this "frame": 0 is the LRU one.
    for (got[1..]) |g| a.touch(g.slot);
    a.beginFrame();
    const n = (try a.alloc(15, 15, 99)).?;
    try testing.expectEqual(got[0].slot, n.slot);
    try testing.expectEqualSlices(u64, &.{0}, a.evicted.items);
    try testing.expectEqual(@as(u64, 1), a.stats.evictions);
}

test "glyphs used by the frame being built or pinned are never evicted" {
    var a = try Atlas.init(testing.allocator, .gray, 32, 32);
    defer a.deinit();
    var got: [4]Alloc = undefined;
    for (&got, 0..) |*g, k| g.* = (try a.alloc(15, 15, k)).?;
    // Same frame: all four were just placed, nothing may be taken.
    try testing.expect((try a.alloc(15, 15, 50)) == null);
    a.beginFrame();
    a.pin(got[0].slot);
    a.pin(got[1].slot);
    a.touch(got[2].slot);
    const n = (try a.alloc(15, 15, 60)).?;
    try testing.expectEqual(got[3].slot, n.slot);
    // 0,1 pinned; 2 touched; 3 just reused this frame: full.
    try testing.expect((try a.alloc(15, 15, 61)) == null);
    a.beginFrame();
    a.unpin(got[1].slot);
    const m = (try a.alloc(15, 15, 62)).?;
    // 2 is older than 1 on the list (1 was released after), so 2 goes.
    try testing.expectEqual(got[2].slot, m.slot);
}

test "random churn keeps every live glyph intact" {
    var a = try Atlas.init(testing.allocator, .gray, 64, 128);
    defer a.deinit();
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    // Model: key → (rect, value, slot).
    const Live = struct { rect: Rect, v: u8, slot: u32 };
    var live = std.AutoHashMap(u64, Live).init(testing.allocator);
    defer live.deinit();
    var pinned = std.ArrayList(u32).init(testing.allocator);
    defer pinned.deinit();
    var key: u64 = 0;
    for (0..20_000) |step| {
        if (step % 50 == 0) a.beginFrame();
        const w = rnd.intRangeAtMost(u32, 2, 20);
        const h = rnd.intRangeAtMost(u32, 4, 30);
        key += 1;
        const got = (try a.alloc(w, h, key)) orelse {
            // Everything in use: unpin a few and retry next frame.
            for (pinned.items) |s| a.unpin(s);
            pinned.clearRetainingCapacity();
            continue;
        };
        for (a.evicted.items) |k| try testing.expect(live.remove(k));
        a.evicted.clearRetainingCapacity();
        const v: u8 = @intCast(key % 251 + 1);
        fillGlyph(&a, got.rect, v);
        try live.put(key, .{ .rect = got.rect, .v = v, .slot = got.slot });
        if (rnd.boolean() and pinned.items.len < 40) {
            a.pin(got.slot);
            try pinned.append(got.slot);
        }
        if (pinned.items.len > 0 and rnd.intRangeAtMost(u8, 0, 3) == 0) {
            a.unpin(pinned.swapRemove(rnd.uintLessThan(usize, pinned.items.len)));
        }
    }
    try testing.expect(a.stats.evictions > 1000);
    var it = live.iterator();
    while (it.next()) |e| {
        try testing.expect(glyphIs(&a, e.value_ptr.rect, e.value_ptr.v));
        try testing.expectEqual(e.key_ptr.*, a.slots.items[e.value_ptr.slot].key);
    }
    try testing.expectEqual(live.count(), a.liveSlots());
}

test "reclaiming a shelf moves it to another bucket" {
    var a = try Atlas.init(testing.allocator, .gray, 32, 32);
    defer a.deinit();
    // Fill both 16 px shelves with 15x15 glyphs.
    for (0..4) |k| _ = (try a.alloc(15, 15, k)).?;
    a.beginFrame();
    // A 12 px bucket glyph wider than any free slot: no shelf of its own,
    // no room, nothing to borrow, so a free 16 px shelf is handed over.
    const g = (try a.alloc(20, 11, 100)).?;
    try testing.expectEqual(@as(u64, 1), a.stats.shelf_reclaims);
    try testing.expectEqual(@as(usize, 2), a.evicted.items.len);
    try testing.expect(g.rect.w == 20);
}

test "orphaned slots are reused first" {
    var a = try Atlas.init(testing.allocator, .gray, 32, 32);
    defer a.deinit();
    var got: [4]Alloc = undefined;
    for (&got, 0..) |*g, k| g.* = (try a.alloc(15, 15, k)).?;
    a.pin(got[3].slot);
    a.orphanAll();
    a.beginFrame();
    const n = (try a.alloc(15, 15, 9)).?;
    try testing.expect(n.slot != got[3].slot);
    // Orphans are not reported as evictions (their keys are gone already).
    try testing.expectEqual(@as(usize, 0), a.evicted.items.len);
}

test "dirty rects merge when touching, nearest pairs merge when the list is full" {
    var a = try Atlas.init(testing.allocator, .gray, 256, 256);
    defer a.deinit();
    a.writeAlpha(.{ .x = 2, .y = 2, .w = 2, .h = 2 }, &([_]u8{1} ** 4));
    a.writeAlpha(.{ .x = 4, .y = 2, .w = 1, .h = 1 }, &[_]u8{1});
    a.writeAlpha(.{ .x = 100, .y = 100, .w = 1, .h = 1 }, &[_]u8{1});
    const d = a.takeDirty();
    try testing.expectEqual(@as(usize, 2), d.len);
    try testing.expectEqual(Rect{ .x = 2, .y = 2, .w = 3, .h = 2 }, d[0]);
    try testing.expectEqual(@as(usize, 0), a.takeDirty().len);
    var i: u32 = 0;
    while (i < Atlas.max_dirty + 5) : (i += 1) a.writeAlpha(.{ .x = i * 4, .y = i * 4, .w = 1, .h = 1 }, &[_]u8{1});
    const folded = a.takeDirty();
    try testing.expect(folded.len <= Atlas.max_dirty);
    // Nearest rects merge: no atlas-sized bounding box.
    var total: u64 = 0;
    for (folded) |r| total += @as(u64, r.w) * r.h;
    try testing.expect(total < 400);
    // Every written texel is still covered.
    i = 0;
    while (i < Atlas.max_dirty + 5) : (i += 1) {
        var hit = false;
        for (folded) |r| hit = hit or (i * 4 >= r.x and i * 4 < r.x + r.w and i * 4 >= r.y and i * 4 < r.y + r.h);
        try testing.expect(hit);
    }
}

test "rgba atlas stores four bytes per texel" {
    var a = try Atlas.init(testing.allocator, .rgba, 16, 16);
    defer a.deinit();
    const g = (try a.alloc(1, 1, 1)).?;
    a.write(g.rect, &.{ 10, 20, 30, 40 });
    try testing.expectEqual([4]u8{ 10, 20, 30, 40 }, a.texel(g.rect.x, g.rect.y));
}

test "a bucket with no free slot borrows one from a taller bucket" {
    var a = try Atlas.init(std.testing.allocator, .gray, 64, 64);
    defer a.deinit();
    // Fill the whole atlas with 15-px glyphs (bucket 16).
    var key: u64 = 1;
    while (try a.alloc(15, 15, key)) |_| key += 1;
    a.beginFrame();
    // A 3-px glyph has no shelf of its own and no room for one.
    const got = (try a.alloc(15, 3, 9999)).?;
    try std.testing.expectEqual(@as(u32, 3), got.rect.h);
    try std.testing.expectEqual(@as(usize, 1), a.evicted.items.len);
    try std.testing.expectEqual(@as(u64, 0), a.stats.resets);
}

test "glyphs between half and a full cell share the cell bucket" {
    var a = try Atlas.init(std.testing.allocator, .gray, 64, 64);
    defer a.deinit();
    a.cell_h = 19; // bucket 20
    try std.testing.expectEqual(@as(u32, 20), a.classOf(16));
    try std.testing.expectEqual(@as(u32, 20), a.classOf(11));
    try std.testing.expectEqual(@as(u32, 8), a.classOf(6));
    try std.testing.expectEqual(@as(u32, 24), a.classOf(21));
}

test "many narrow free slots do not hide a wide one" {
    var a = try Atlas.init(std.testing.allocator, .gray, 512, 512);
    defer a.deinit();
    var key: u64 = 1;
    // 600 narrow glyphs first (least recently used), then wide ones until full.
    while (key <= 600) : (key += 1) _ = (try a.alloc(6, 15, key)).?;
    while (try a.alloc(15, 15, key)) |_| key += 1;
    a.beginFrame();
    const got = (try a.alloc(15, 15, key)).?;
    try std.testing.expect(a.slots.items[got.slot].w >= 16);
    try std.testing.expectEqual(@as(usize, 1), a.evicted.items.len);
    // The evicted glyph was a wide one: the oldest narrow glyph is still there.
    try std.testing.expect(a.evicted.items[0] > 600);
}
