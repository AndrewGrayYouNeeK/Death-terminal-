//! Re-wrapping of soft-wrapped lines at a new width (window resize).
//!
//! Produces exactly the rows the original per-row algorithm did, but:
//! - a history row that is a whole logical line and still fits the new width
//!   is moved, not copied (one integer compare plus a short trim scan);
//! - consumed history buffers are recycled for output rows, and output rows
//!   are sized to their content, so most lines cost at most one allocation;
//! - single-row lines are re-wrapped straight from the source row (no
//!   per-line scratch copy).
//!
//! `Terminal.resize` uses it for the full reflow, and the live-resize path
//! uses it to re-wrap only the last few hundred lines while a window drag
//! is in progress (see `Terminal.resizeLive` / `finishReflow`).

const std = @import("std");
const terminal = @import("terminal.zig");
const scrollback_mod = @import("scrollback.zig");
const Cell = terminal.Cell;
const Line = scrollback_mod.Line;

pub const isBlankCell = terminal.Terminal.isBlankCell;

/// Rows to re-wrap: `hist` history rows (oldest first) followed by `used`
/// rows of a screen grid.
pub const Source = struct {
    hist: []Line,
    /// Take ownership of history buffers (moved into the output or recycled).
    /// The caller must then treat `hist` entries as empty.
    consume: bool,
    screen: []const Cell = &.{},
    screen_map: ?[]const u16 = null,
    screen_cols: u16 = 0,
    used: usize = 0,

    fn total(self: Source) usize {
        return self.hist.len + self.used;
    }

    fn row(self: Source, phys: usize) []const Cell {
        if (phys < self.hist.len) return self.hist[phys].cells();
        const r = phys - self.hist.len;
        const pr: usize = if (self.screen_map) |m| m[r] else r;
        return self.screen[pr * self.screen_cols ..][0..self.screen_cols];
    }
};

pub const Result = struct {
    /// Output row of the cursor (null when the cursor row was not in the source).
    cursor_abs: ?usize = null,
    cursor_col: u16 = 0,
    /// Output row holding the old screen's top-left cell.
    anchor: usize = 0,
};

pub const Reflower = struct {
    alloc: std.mem.Allocator,
    cols: u16,
    out: std.ArrayListUnmanaged(Line) = .{},
    scratch: std.ArrayListUnmanaged(Cell) = .{},
    pool: std.ArrayListUnmanaged([]Cell) = .{},

    pub fn init(alloc: std.mem.Allocator, cols: u16) Reflower {
        return .{ .alloc = alloc, .cols = cols };
    }

    /// Frees everything still owned (output rows not taken by the caller).
    pub fn deinit(self: *Reflower) void {
        for (self.out.items) |l| self.alloc.free(l.buf);
        self.out.deinit(self.alloc);
        self.scratch.deinit(self.alloc);
        for (self.pool.items) |b| self.alloc.free(b);
        self.pool.deinit(self.alloc);
    }

    pub fn release(self: *Reflower, buf: []Cell) void {
        if (buf.len == 0) return;
        self.pool.append(self.alloc, buf) catch self.alloc.free(buf);
    }

    fn newRow(self: *Reflower, n: usize) ![]Cell {
        if (n == 0) return @as([]Cell, &.{});
        while (self.pool.popOrNull()) |b| {
            if (b.len >= n) return b;
            // Large rows are page-granular, so growing usually fits in place.
            if (self.alloc.resize(b, n)) return b.ptr[0..n];
            self.alloc.free(b);
        }
        return self.alloc.alloc(Cell, n);
    }

    fn push(self: *Reflower, line: Line) !void {
        self.out.append(self.alloc, line) catch |e| {
            self.alloc.free(line.buf);
            return e;
        };
    }

    /// Re-wrap every row of `src`. `cursor` / `top` are physical rows (of
    /// `src`) whose position to report; see `Result`.
    pub fn run(self: *Reflower, src: Source, cursor: ?struct { row: usize, col: u16 }, top_phys: ?usize) !Result {
        var res = Result{};
        const total = src.total();
        try self.out.ensureUnusedCapacity(self.alloc, total + total / 4 + 8);
        var pending_cursor: ?usize = null;
        var pending_top: ?usize = null;
        var in_line = false; // scratch holds the start of a wrapped logical line
        self.scratch.clearRetainingCapacity();

        var phys: usize = 0;
        while (phys < total) : (phys += 1) {
            const row = src.row(phys);
            const has_next = phys + 1 < total;
            const wrapped = row.len > 0 and row[row.len - 1].soft_wrap and has_next;
            const is_cursor_row = if (cursor) |c| phys == c.row else false;
            const is_top = if (top_phys) |t| phys == t else false;
            const owned = src.consume and phys < src.hist.len;

            if (!in_line and !wrapped) {
                // Whole logical line in one row.
                const line_start = self.out.items.len;
                const cur: ?usize = if (is_cursor_row) @min(cursor.?.col, row.len) else null;
                const mark: ?usize = if (is_top) 0 else null;
                if (cur == null and mark == null and phys < src.hist.len) {
                    if (try self.fastFit(src, phys)) continue;
                }
                const pos = try self.rewrap(row, cur, mark);
                if (owned) {
                    self.release(src.hist[phys].buf);
                    src.hist[phys] = .{ .buf = &.{}, .len = 0 };
                }
                if (cur != null) {
                    res.cursor_abs = line_start + pos.row;
                    res.cursor_col = pos.col;
                }
                if (mark != null) res.anchor = line_start + pos.mark_row;
                continue;
            }

            // Part of a multi-row logical line: gather into scratch.
            in_line = true;
            var take = row.len;
            if (wrapped) {
                // A wide char that didn't fit left a blank pad in the last column.
                const next = src.row(phys + 1);
                if (next.len > 0 and next[0].width == 2 and isBlankCell(row[row.len - 1])) take -= 1;
            }
            if (is_cursor_row) pending_cursor = self.scratch.items.len + @min(cursor.?.col, row.len);
            if (is_top) pending_top = self.scratch.items.len;
            try self.scratch.appendSlice(self.alloc, row[0..take]);
            if (owned) {
                self.release(src.hist[phys].buf);
                src.hist[phys] = .{ .buf = &.{}, .len = 0 };
            }
            if (wrapped) continue;

            const line_start = self.out.items.len;
            const pos = try self.rewrap(self.scratch.items, pending_cursor, pending_top);
            if (pending_cursor != null) {
                res.cursor_abs = line_start + pos.row;
                res.cursor_col = pos.col;
                pending_cursor = null;
            }
            if (pending_top != null) {
                res.anchor = line_start + pos.mark_row;
                pending_top = null;
            }
            self.scratch.clearRetainingCapacity();
            in_line = false;
        }
        return res;
    }

    /// History row `phys` is a whole logical line: when its text fits the new
    /// width it is emitted unchanged (moved when consuming). Returns false
    /// when it needs real re-wrapping.
    fn fastFit(self: *Reflower, src: Source, phys: usize) !bool {
        const cols = self.cols;
        if (cols < 2) return false;
        const row = src.hist[phys].cells();
        if (row.len > @as(usize, cols) * 2) return false; // cheap reject before trimming
        var len = row.len;
        while (len > 0 and isBlankCell(row[len - 1])) len -= 1;
        if (len > cols) return false;
        if (len == cols and row[len - 1].width == 2) return false; // wide char in the last column wraps
        if (src.consume) {
            const buf = src.hist[phys].buf;
            for (buf[0..len]) |*c| c.soft_wrap = false;
            src.hist[phys] = .{ .buf = &.{}, .len = 0 };
            try self.push(.{ .buf = buf, .len = len });
        } else {
            const buf = try self.newRow(len);
            @memcpy(buf[0..len], row[0..len]);
            for (buf[0..len]) |*c| c.soft_wrap = false;
            try self.push(.{ .buf = buf, .len = len });
        }
        return true;
    }

    const Pos = struct { row: usize, col: u16, mark_row: usize };

    /// Append `line_in` wrapped at `cols` (at least one row). Returns the
    /// position of logical offset `cursor` (or of the line end) in the
    /// output. Row-for-row identical to the original `rewrapLine`.
    fn rewrap(self: *Reflower, line_in: []const Cell, cursor: ?usize, mark: ?usize) !Pos {
        const cols = self.cols;
        if (cols < 2) return self.rewrapNarrow(line_in, cursor, mark);
        var len = line_in.len;
        while (len > 0 and isBlankCell(line_in[len - 1])) len -= 1;
        const line = line_in[0..len];

        var pos_row: usize = 0;
        var pos_col: u16 = 0;
        var found = false;
        var mark_row: usize = 0;
        var row_i: usize = 0;
        var i: usize = 0;
        while (true) {
            // Measure the row, then copy it in one go.
            const start = i;
            var col: u16 = 0;
            while (i < line.len and col < cols) {
                const c = line[i];
                if (c.width == 2 and col + 1 >= cols) break;
                if (mark) |m| {
                    if (i <= m) mark_row = row_i;
                }
                if (cursor != null and !found and i == cursor.?) {
                    pos_row = row_i;
                    pos_col = col;
                    found = true;
                }
                col += 1;
                i += 1;
                if (c.width == 2 and i < line.len and line[i].width == 0) {
                    col += 1;
                    i += 1;
                }
            }
            const more = i < line.len;
            const n: usize = if (more) cols else col;
            const row = try self.newRow(n);
            @memcpy(row[0..col], line[start..i]);
            for (row[0..col]) |*c| c.soft_wrap = false;
            if (more) {
                @memset(row[col..cols], Cell.init());
                row[cols - 1].soft_wrap = true;
            }
            try self.push(.{ .buf = row, .len = n });
            if (!more) {
                if (!found) {
                    // Cursor at/after the end of the text.
                    const extra = if (cursor) |c| c -| i else 0;
                    var cc: usize = @as(usize, col) + extra;
                    var rr = row_i;
                    while (cc >= cols) {
                        if (cc == cols) {
                            cc = cols - 1;
                            break;
                        }
                        cc -= cols;
                        rr += 1;
                    }
                    pos_row = @min(rr, row_i);
                    pos_col = @intCast(if (rr > row_i) cols - 1 else cc);
                }
                break;
            }
            row_i += 1;
        }
        return .{ .row = pos_row, .col = pos_col, .mark_row = mark_row };
    }

    /// One-column grid: the original cell-by-cell loop (wide chars become U+FFFD).
    fn rewrapNarrow(self: *Reflower, line_in: []const Cell, cursor: ?usize, mark: ?usize) !Pos {
        const cols = self.cols;
        var len = line_in.len;
        while (len > 0 and isBlankCell(line_in[len - 1])) len -= 1;
        const line = line_in[0..len];
        var pos_row: usize = 0;
        var pos_col: u16 = 0;
        var found = false;
        var mark_row: usize = 0;
        var row_i: usize = 0;
        var i: usize = 0;
        while (true) {
            const row = try self.alloc.alloc(Cell, cols);
            @memset(row, Cell.init());
            var col: u16 = 0;
            while (i < line.len and col < cols) {
                const c = line[i];
                if (c.width == 2 and col + 1 >= cols) {
                    row[col] = Cell.init();
                    row[col].char = 0xFFFD;
                    i += 2;
                    col += 1;
                    break;
                }
                if (mark) |m| {
                    if (i <= m) mark_row = row_i;
                }
                if (cursor != null and !found and i == cursor.?) {
                    pos_row = row_i;
                    pos_col = col;
                    found = true;
                }
                row[col] = c;
                row[col].soft_wrap = false;
                col += 1;
                i += 1;
                if (c.width == 2 and i < line.len and line[i].width == 0) {
                    row[col] = line[i];
                    row[col].soft_wrap = false;
                    col += 1;
                    i += 1;
                }
            }
            const more = i < line.len;
            if (more) row[cols - 1].soft_wrap = true;
            var n: usize = cols;
            while (n > 0 and isDefaultBlank(row[n - 1])) n -= 1;
            try self.push(.{ .buf = row, .len = n });
            if (!more) {
                if (!found) {
                    const extra = if (cursor) |c| c -| i else 0;
                    var cc: usize = @as(usize, col) + extra;
                    var rr = row_i;
                    while (cc >= cols) {
                        if (cc == cols) {
                            cc = cols - 1;
                            break;
                        }
                        cc -= cols;
                        rr += 1;
                    }
                    pos_row = @min(rr, row_i);
                    pos_col = @intCast(if (rr > row_i) cols - 1 else cc);
                }
                break;
            }
            row_i += 1;
        }
        return .{ .row = pos_row, .col = pos_col, .mark_row = mark_row };
    }
};

fn isDefaultBlank(c: Cell) bool {
    return isBlankCell(c) and !c.soft_wrap;
}
