//! Terminal emulator core: screen grid, cursor, modes, and the
//! interpretation of parser actions (xterm-compatible subset).

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const ansi_parser = @import("ansi_parser.zig");
const unicode = @import("unicode.zig");
const color = @import("color.zig");
const scrollback_mod = @import("scrollback.zig");
const reflow = @import("reflow.zig");
const pty_mod = @import("pty.zig");
const io = @import("../platform/io.zig");
pub const shell_integration = @import("shell_integration.zig");

pub const PTY = pty_mod.PTY;

/// A desktop notification requested by the guest (OSC 9 or OSC 777).
pub const UserNotice = struct {
    title: [80]u8 = [_]u8{0} ** 80,
    title_len: u8 = 0,
    body: [200]u8 = [_]u8{0} ** 200,
    body_len: u8 = 0,

    pub fn titleSlice(self: *const UserNotice) []const u8 {
        return self.title[0..self.title_len];
    }

    pub fn bodySlice(self: *const UserNotice) []const u8 {
        return self.body[0..self.body_len];
    }
};
const CSIParams = ansi_parser.CSIParams;

/// Cell represents a single character cell in the terminal
/// Fired when OSC 133 C is parsed, before the rest of that buffer is applied.
pub const CommandStartFn = *const fn (ctx: *anyopaque) void;

pub const Cell = struct {
    char: u21, // Unicode codepoint
    fg_color: u32,
    bg_color: u32,
    bold: bool,
    italic: bool,
    underline: bool,
    faint: bool = false,
    blink: bool = false,
    inverse: bool = false,
    hidden: bool = false,
    strikethrough: bool = false,
    /// Columns this cell's glyph covers: 1 normally, 2 for the leading half
    /// of a wide character, 0 for the trailing spacer of a wide character
    /// (spacers hold ' ' so renderers that ignore `width` draw a blank).
    width: u2 = 1,
    /// Combining marks attached to `char` (0 = empty slot). Extra marks
    /// beyond the slots are dropped.
    combining: [max_combining]u21 = .{0} ** max_combining,
    /// OSC 8 hyperlink: 0 = none, otherwise index+1 into `Terminal.links`.
    link: u16 = 0,
    /// Underline style when `underline` is set (SGR 4:n / 21).
    underline_style: UnderlineStyle = .single,
    /// SGR 58 underline colour, or `color.none` to use the foreground.
    underline_color: u32 = color.none,
    /// Set on a row's last cell when the text auto-wrapped onto the next
    /// row, so selection/search/URLs can join the two rows.
    soft_wrap: bool = false,

    /// Room for a flag pair or a ZWJ sequence (base plus ZWJ, emoji, modifiers).
    /// Longer sequences drop the extra codepoints.
    pub const max_combining = 8;

    pub fn init() Cell {
        return Cell{
            .char = ' ',
            .fg_color = color.default_fg,
            .bg_color = color.default_bg,
            .bold = false,
            .italic = false,
            .underline = false,
        };
    }

    pub fn isSpacer(self: Cell) bool {
        return self.width == 0;
    }

    /// Final colors after inverse / faint / hidden are applied.
    pub const Colors = struct { fg: u32, bg: u32 };

    pub fn resolvedColors(self: Cell) Colors {
        return self.resolvedColorsIn(&color.default_palette);
    }

    /// Same, resolving palette/default colours through `pal`.
    pub fn resolvedColorsIn(self: Cell, pal: *const color.Palette) Colors {
        var fg = pal.resolve(self.fg_color);
        var bg = pal.resolve(self.bg_color);
        if (self.faint) fg = color.dim(fg);
        if (self.inverse) {
            const t = fg;
            fg = bg;
            bg = t;
        }
        if (self.hidden) fg = bg;
        return .{ .fg = fg, .bg = bg };
    }

    /// Append `char` and its combining marks to `writer` as UTF-8.
    pub fn writeUtf8(self: Cell, writer: anytype) !void {
        try writeCodepoint(writer, self.char);
        for (self.combining) |cp| {
            if (cp == 0) break;
            try writeCodepoint(writer, cp);
        }
    }
};

fn writeCodepoint(writer: anytype, cp: u21) !void {
    if (cp < 0x20 or cp == 0x7F) return writer.writeByte(' ');
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return writer.writeAll("\u{FFFD}");
    try writer.writeAll(buf[0..n]);
}

pub const UnderlineStyle = enum(u3) { single, double, curly, dotted, dashed };

/// DEC double-size line (`ESC # 3/4/5/6`). Indexed by logical row.
pub const LineSize = enum(u2) { normal, double_width, double_height_top, double_height_bottom };

/// Current graphic rendition ("pen") applied to newly written cells.
pub const Pen = struct {
    fg: u32 = color.default_fg,
    bg: u32 = color.default_bg,
    bold: bool = false,
    faint: bool = false,
    italic: bool = false,
    underline: bool = false,
    blink: bool = false,
    inverse: bool = false,
    hidden: bool = false,
    strikethrough: bool = false,
    link: u16 = 0,
    underline_style: UnderlineStyle = .single,
    underline_color: u32 = color.none,
};

pub const CursorShape = enum { block, underline, bar };

pub const MouseTracking = enum {
    off,
    /// ?9: press only
    x10,
    /// ?1000: press + release
    normal,
    /// ?1002: + motion while a button is held
    button,
    /// ?1003: + all motion
    any,
};

pub const Charset = enum { ascii, dec_special };

pub const Modes = struct {
    /// DECCKM: cursor keys send ESC O x
    app_cursor: bool = false,
    /// DECKPAM: keypad sends application sequences
    app_keypad: bool = false,
    /// DECOM: cursor addressing relative to the scroll region
    origin: bool = false,
    /// DECAWM
    autowrap: bool = true,
    /// IRM
    insert: bool = false,
    /// LNM: LF also returns the carriage
    newline: bool = false,
    bracketed_paste: bool = false,
    mouse: MouseTracking = .off,
    /// ?1006 SGR mouse encoding
    mouse_sgr: bool = false,
    /// ?1004
    focus_events: bool = false,
    /// DECSCNM
    reverse_video: bool = false,
    cursor_blink: bool = false,
    /// DECCOLM state (?3): 132-column mode.
    col132: bool = false,
    /// ?40: DECCOLM allowed (reset to `Terminal.allow_column_switch`).
    allow_deccolm: bool = true,
    /// DECLRMM (?69): DECSLRM left/right margins are active.
    lr_margin: bool = false,
};

pub const ClipboardTargets = packed struct {
    clipboard: bool = false,
    primary: bool = false,

    /// OSC 52 Pc: 'c' clipboard, 'p'/'s' primary/selection; empty = "s0"
    /// which xterm maps to the clipboard for most setups.
    pub fn parse(pc: []const u8) ClipboardTargets {
        var t = ClipboardTargets{};
        for (pc) |b| switch (b) {
            'c' => t.clipboard = true,
            'p', 's' => t.primary = true,
            else => {},
        };
        if (!t.clipboard and !t.primary) t.clipboard = true;
        return t;
    }
};

/// A verified report from the built-in SSH client (OSC 7799).
pub const SshEvent = struct {
    pub const Kind = enum { connect, disconnect };
    kind: Kind,
    target_buf: [200]u8 = undefined,
    target_len: u8 = 0,

    pub fn target(self: *const SshEvent) []const u8 {
        return self.target_buf[0..self.target_len];
    }
};

pub const ClipboardOp = union(enum) {
    set: struct { targets: ClipboardTargets, data: []u8 },
    query: ClipboardTargets,
};

const SavedCursor = struct {
    row: u16 = 0,
    col: u16 = 0,
    wrap_pending: bool = false,
    pen: Pen = .{},
    origin: bool = false,
    charsets: [2]Charset = .{ .ascii, .ascii },
    gl: u1 = 0,
};

const MAX_LINKS = 4096;
const MAX_LINK_LEN = 2048;
const MAX_TITLE_LEN = 1024;

/// Allocator for scrollback rows. A row of more than 64 cells is bigger
/// than a page, which the GeneralPurposeAllocator serves with one mmap and
/// munmap each; that made a 10k-line reflow ~5x slower than the reflow
/// itself. Release builds with libc use malloc for rows. Debug and test
/// builds keep the caller's allocator, so leak checking still covers them.
fn rowAllocator(a: std.mem.Allocator) std.mem.Allocator {
    if (builtin.link_libc and builtin.mode != .Debug and !builtin.is_test) return std.heap.c_allocator;
    return a;
}

/// Terminal represents the core terminal emulator functionality
pub const Terminal = struct {
    allocator: std.mem.Allocator,
    rows: u16,
    cols: u16,
    /// Active screen (points at `primary` or `alt`). Rows are stored in
    /// physical order; `map` gives the physical row of each logical row so
    /// scrolling rotates indices instead of moving cells.
    buffer: []Cell,
    primary: []Cell,
    alt: []Cell,
    map: []u16,
    primary_map: []u16,
    alt_map: []u16,
    /// Used extent of each physical row of `primary` / `alt` (indexed like
    /// the cell buffer, not through `map`): every cell at or after this
    /// column is exactly `Cell.init()`. Newline/scroll/erase then clear only
    /// the used part of a row, and scrollback pushes skip the blank tail.
    /// Writers raise it (`bumpHi`); `rowSlice`/`screenRow` hand out whole
    /// rows and so mark them fully used.
    hi_primary: []u16,
    hi_alt: []u16,
    /// Tests turn this off to compare against clearing whole rows.
    lazy_clear: bool = true,
    /// Bumped whenever the grid is reflowed/resized; absolute line numbers
    /// from before are invalid afterwards.
    layout_gen: u32 = 0,
    /// Set while a burst of `resizeLive` calls (window drag) is in progress:
    /// only the newest history was re-wrapped; `finishReflow` does the rest.
    live: ?LiveReflow = null,
    alt_active: bool = false,
    cursor_row: u16 = 0,
    cursor_col: u16 = 0,
    /// Set after writing the last column with autowrap on; the next printable
    /// character wraps first (xterm "pending wrap").
    wrap_pending: bool = false,
    pen: Pen = .{},
    saved: [2]SavedCursor = .{ .{}, .{} },
    scroll_top: u16 = 0,
    scroll_bottom: u16,
    /// Inclusive left/right margins. Full width unless DECLRMM is on.
    margin_left: u16 = 0,
    margin_right: u16 = 0,
    /// One entry per logical row. Parallel to `map`, not to the cell buffer.
    line_size: []LineSize,
    tabs: []bool,
    modes: Modes = .{},
    charsets: [2]Charset = .{ .ascii, .ascii },
    gl: u1 = 0,
    last_char: u21 = 0,
    pty: ?PTY = null,
    parser: ansi_parser.Parser,
    scrollback: scrollback_mod.Scrollback,
    initialized: bool,
    title: []u8,
    title_changed: bool = false,
    /// Working directory reported by the shell via OSC 7 (file:// URI).
    cwd_uri: []u8,
    /// Theme colours, used to answer OSC 10/11 queries.
    palette: color.Palette = .{},
    cursor_visible: bool = true,
    cursor_shape: CursorShape = .block,
    /// Shape for DECSCUSR 0 and RIS (config.lua `cursor.shape`).
    default_cursor_shape: CursorShape = .block,
    /// Config `window.allow_column_switch`: whether DECCOLM (?3) is
    /// honoured; also the value ?40 returns to on RIS.
    allow_column_switch: bool = true,
    /// Whether DECCOLM resizes this grid. Headless terminals (whose size is
    /// virtual) do; GUI panes follow the window layout, so there DECCOLM
    /// only has its side effects (clear, home, reset margins).
    deccolm_resizes: bool = true,
    bell: bool = false,
    /// Bumped on every BEL (the front end diffs it).
    bell_count: u32 = 0,
    /// OSC 9 / OSC 777 notifications waiting for the front end.
    notices: [4]UserNotice = .{ .{}, .{}, .{}, .{} },
    notice_count: u8 = 0,
    /// Secret the built-in SSH client puts in its OSC 7799 connect /
    /// disconnect reports (DT_SSH_NONCE), so remote output can't fake them.
    /// Empty = reports are ignored.
    ssh_nonce: [64]u8 = undefined,
    ssh_nonce_len: u8 = 0,
    /// Verified SSH session reports, oldest first (drained by the front end).
    ssh_events: std.ArrayListUnmanaged(SshEvent) = .{},
    /// Bytes to send back to the application (DA, DSR, ...).
    replies: std.ArrayList(u8),
    /// OSC 8 hyperlink targets, referenced by `Cell.link`.
    links: std.ArrayList([]u8),
    /// OSC 52 requests waiting for the front end (which applies the
    /// configured policy).
    clipboard_ops: std.ArrayList(ClipboardOp),
    /// OSC 133 prompt/command tracking (see shell_integration.zig).
    shell: shell_integration.State,
    /// Optional hook for OSC 133 C (Time Travel snapshots). Null in tests.
    command_start: ?CommandStartFn = null,
    command_start_ctx: ?*anyopaque = null,

    pub fn init(allocator: std.mem.Allocator) !Terminal {
        return initWithSize(allocator, 24, 80, 10_000);
    }

    /// Terminal without a PTY (tests, headless replays).
    pub fn initBuffer(allocator: std.mem.Allocator, rows_in: u16, cols_in: u16, scrollback_lines: usize) !Terminal {
        const rows = @max(rows_in, 1);
        const cols = @max(cols_in, 1);
        const primary = try allocator.alloc(Cell, @as(usize, rows) * cols);
        errdefer allocator.free(primary);
        const alt = try allocator.alloc(Cell, @as(usize, rows) * cols);
        errdefer allocator.free(alt);
        @memset(primary, Cell.init());
        @memset(alt, Cell.init());
        const tabs = try allocator.alloc(bool, cols);
        errdefer allocator.free(tabs);
        resetTabs(tabs);
        const line_size = try allocator.alloc(LineSize, rows);
        errdefer allocator.free(line_size);
        @memset(line_size, .normal);
        const pmap = try identityMap(allocator, rows);
        errdefer allocator.free(pmap);
        const amap = try identityMap(allocator, rows);
        errdefer allocator.free(amap);
        const hi_p = try allocator.alloc(u16, rows);
        errdefer allocator.free(hi_p);
        const hi_a = try allocator.alloc(u16, rows);
        errdefer allocator.free(hi_a);
        @memset(hi_p, 0); // buffers start all Cell.init()
        @memset(hi_a, 0);

        const title = try allocator.dupe(u8, "YouNeeK Death Terminal");
        errdefer allocator.free(title);
        const cwd = try allocator.alloc(u8, 0);

        return Terminal{
            .allocator = allocator,
            .rows = rows,
            .cols = cols,
            .buffer = primary,
            .primary = primary,
            .alt = alt,
            .map = pmap,
            .primary_map = pmap,
            .alt_map = amap,
            .hi_primary = hi_p,
            .hi_alt = hi_a,
            .scroll_bottom = rows - 1,
            .margin_right = cols - 1,
            .line_size = line_size,
            .tabs = tabs,
            .parser = ansi_parser.Parser.init(allocator),
            .scrollback = scrollback_mod.Scrollback.init(rowAllocator(allocator), scrollback_lines),
            .initialized = true,
            .title = title,
            .cwd_uri = cwd,
            .shell = shell_integration.State.init(allocator),
            .replies = std.ArrayList(u8).init(allocator),
            .links = std.ArrayList([]u8).init(allocator),
            .clipboard_ops = std.ArrayList(ClipboardOp).init(allocator),
        };
    }

    pub fn initWithSize(allocator: std.mem.Allocator, rows: u16, cols: u16, scrollback_lines: usize) !Terminal {
        return initWithShell(allocator, rows, cols, scrollback_lines, .{});
    }

    /// Terminal running `shell` (config.lua `shell.*`) in a new PTY.
    pub fn initWithShell(allocator: std.mem.Allocator, rows: u16, cols: u16, scrollback_lines: usize, shell: pty_mod.ShellOptions) !Terminal {
        std.debug.print("  → Initializing terminal core...\n", .{});

        var term = try initBuffer(allocator, rows, cols, scrollback_lines);
        errdefer term.deinit();

        var pty = try PTY.open();
        errdefer pty.close();
        try pty.setWindowSize(rows, cols);
        try pty.spawnShell(allocator, shell);
        term.pty = pty;

        std.debug.print("  → Terminal core initialized ({d}x{d}, TERM=xterm-256color)\n", .{ cols, rows });
        return term;
    }

    pub fn deinit(self: *Terminal) void {
        self.dropLive();
        self.parser.deinit();
        self.scrollback.deinit();
        self.allocator.free(self.primary);
        self.allocator.free(self.alt);
        self.allocator.free(self.primary_map);
        self.allocator.free(self.alt_map);
        self.allocator.free(self.hi_primary);
        self.allocator.free(self.hi_alt);
        self.allocator.free(self.tabs);
        self.allocator.free(self.line_size);
        self.allocator.free(self.title);
        self.allocator.free(self.cwd_uri);
        self.ssh_events.deinit(self.allocator);
        self.shell.deinit();
        self.replies.deinit();
        for (self.links.items) |l| self.allocator.free(l);
        self.links.deinit();
        for (self.clipboard_ops.items) |op| switch (op) {
            .set => |cs| self.allocator.free(cs.data),
            .query => {},
        };
        self.clipboard_ops.deinit();
        if (self.pty) |*pty| pty.close();
        self.initialized = false;
    }

    pub fn getPtyFd(self: *const Terminal) ?io.Fd {
        if (self.pty) |pty| return pty.fd();
        return null;
    }

    pub fn scrollbackLen(self: *const Terminal) usize {
        return self.scrollback.len();
    }

    pub fn write(self: *Terminal, data: []const u8) !void {
        if (self.pty) |pty| {
            var off: usize = 0;
            while (off < data.len) {
                const n = pty.write(data[off..]) catch |err| switch (err) {
                    error.WouldBlock => {
                        var fds = [_]io.PollFd{io.pollFd(pty.fd(), io.POLL.OUT)};
                        _ = io.poll(&fds, 100);
                        continue;
                    },
                    else => return err,
                };
                off += n;
            }
        }
    }

    pub fn read(self: *Terminal, buffer: []u8) !usize {
        if (self.pty) |pty| return try pty.read(buffer);
        return 0;
    }

    // ------------------------------------------------------------ grid access

    fn cellIndex(self: *const Terminal, row: u16, col: u16) usize {
        return @as(usize, self.map[row]) * @as(usize, self.cols) + col;
    }

    /// Cells of screen row `row` (0 = top) of the active screen. The slice
    /// is writable, so the row counts as fully used afterwards.
    pub fn screenRow(self: *const Terminal, row: u16) []Cell {
        self.hiOf(self.buffer)[self.map[row]] = self.cols;
        return self.rawRow(row);
    }

    /// Row cells without marking them used (internal reads / bounded writes).
    fn rawRow(self: *const Terminal, row: u16) []Cell {
        const start = self.cellIndex(row, 0);
        return self.buffer[start .. start + self.cols];
    }

    pub fn getCell(self: *Terminal, row: u16, col: u16) ?*Cell {
        if (row >= self.rows or col >= self.cols) return null;
        self.bumpHi(row, col + 1);
        return &self.buffer[self.cellIndex(row, col)];
    }

    pub fn setCell(self: *Terminal, row: u16, col: u16, cell: Cell) void {
        if (row >= self.rows or col >= self.cols) return;
        self.bumpHi(row, col + 1);
        self.buffer[self.cellIndex(row, col)] = cell;
    }

    fn rowSlice(self: *Terminal, row: u16) []Cell {
        return self.screenRow(row);
    }

    // ------------------------------------------------------------ used extents

    /// Test helper: every cell at or after a row's extent is `Cell.init()`.
    fn extentsHold(self: *const Terminal) bool {
        for ([_][]const Cell{ self.primary, self.alt }) |buf| {
            const hi = self.hiOf(buf);
            for (hi, 0..) |h, p| {
                for (buf[p * self.cols ..][h..self.cols]) |c| if (!isInitCell(c)) return false;
            }
        }
        return true;
    }

    fn hiOf(self: *const Terminal, buf: []const Cell) []u16 {
        return if (buf.ptr == self.alt.ptr) self.hi_alt else self.hi_primary;
    }

    fn hiRef(self: *const Terminal, row: u16) *u16 {
        return &self.hiOf(self.buffer)[self.map[row]];
    }

    /// Cells [0, end) of `row` are about to be written.
    fn bumpHi(self: *Terminal, row: u16, end: u16) void {
        const h = self.hiRef(row);
        if (h.* < end) h.* = @min(end, self.cols);
    }

    fn isInitCell(c: Cell) bool {
        return std.meta.eql(c, Cell.init());
    }

    /// The used part of `row`; the rest is blank (`Cell.init()`).
    fn usedRow(self: *const Terminal, row: u16) []const Cell {
        if (!self.lazy_clear) return self.rawRow(row);
        return self.rawRow(row)[0..self.hiRef(row).*];
    }

    /// Fill `row` with `blank`, touching only its used part when `blank`
    /// is the default cell.
    fn clearRow(self: *Terminal, row: u16, blank: Cell) void {
        const h = self.hiRef(row);
        const cells = self.rawRow(row);
        if (self.lazy_clear and isInitCell(blank)) {
            @memset(cells[0..h.*], blank);
            h.* = 0;
        } else {
            @memset(cells, blank);
            h.* = self.cols;
        }
    }

    /// Fill cells [col, cols) of `row` with `blank`.
    fn clearRowFrom(self: *Terminal, row: u16, col: u16, blank: Cell) void {
        const h = self.hiRef(row);
        const cells = self.rawRow(row);
        if (self.lazy_clear and isInitCell(blank)) {
            if (col < h.*) @memset(cells[col..h.*], blank);
            h.* = @min(h.*, col);
        } else {
            @memset(cells[col..], blank);
            h.* = self.cols;
        }
    }

    /// Fill a whole screen buffer and set its extents to match.
    fn fillBuffer(self: *Terminal, buf: []Cell, cell: Cell) void {
        if (self.lazy_clear and isInitCell(cell)) {
            const hi = self.hiOf(buf);
            // Only rows with used cells need writing.
            for (hi, 0..) |*h, p| {
                if (h.* > 0) @memset(buf[p * self.cols ..][0..h.*], cell);
                h.* = 0;
            }
        } else {
            @memset(buf, cell);
            @memset(self.hiOf(buf), self.cols);
        }
    }

    /// Cell written by erase operations: blank with the current background
    /// (xterm "bce"), all other attributes default.
    fn eraseCell(self: *const Terminal) Cell {
        var cell = Cell.init();
        cell.bg_color = self.pen.bg;
        return cell;
    }

    fn penCell(self: *const Terminal, cp: u21) Cell {
        const p = self.pen;
        return Cell{
            .char = cp,
            .fg_color = p.fg,
            .bg_color = p.bg,
            .bold = p.bold,
            .italic = p.italic,
            .underline = p.underline,
            .faint = p.faint,
            .blink = p.blink,
            .inverse = p.inverse,
            .hidden = p.hidden,
            .strikethrough = p.strikethrough,
            .link = p.link,
            .underline_style = p.underline_style,
            .underline_color = p.underline_color,
        };
    }

    pub fn moveCursor(self: *Terminal, row: u16, col: u16) void {
        self.cursor_row = @min(row, self.rows - 1);
        self.cursor_col = @min(col, self.cols - 1);
        self.wrap_pending = false;
    }

    // ------------------------------------------------------------ output

    /// Process PTY output and update terminal state. Replies (DA, DSR, ...)
    /// are written back to the PTY when one is attached, otherwise they stay
    /// in `replies` for the caller.
    pub fn processOutput(self: *Terminal, data: []const u8) !void {
        var i: usize = 0;
        while (i < data.len) {
            // Fast path: runs of printable ASCII in the ground state skip the
            // per-byte state machine.
            if (self.parser.state == .Ground and self.parser.utf8_need == 0) {
                const b = data[i];
                if (isPrintableAscii(b)) {
                    var j = i + 1;
                    while (j < data.len and isPrintableAscii(data[j])) j += 1;
                    try self.printAscii(data[i..j]);
                    i = j;
                    continue;
                }
                if (b == '\r' or b == '\n') {
                    try self.execute(b);
                    i += 1;
                    continue;
                }
            }
            if (try self.parser.advance(data[i])) |action| try self.handleAction(action);
            if (self.parser.takePending()) |action| try self.handleAction(action);
            i += 1;
        }
        if (self.pty != null and self.replies.items.len > 0) {
            self.write(self.replies.items) catch {};
            self.replies.clearRetainingCapacity();
        }
    }

    fn reply(self: *Terminal, comptime fmt: []const u8, args: anytype) void {
        self.replies.writer().print(fmt, args) catch {};
    }

    pub fn handleAction(self: *Terminal, action: ansi_parser.Action) !void {
        switch (action) {
            .Print => |cp| try self.putChar(cp),
            .Execute => |byte| try self.execute(byte),
            .Esc => |e| try self.escDispatch(e.intermediate, e.final),
            .CSI => |c| try self.csiDispatch(c.params, c.final_byte),
            .OSC => |data| try self.oscDispatch(data),
        }
    }

    fn execute(self: *Terminal, byte: u8) !void {
        switch (byte) {
            0x07 => {
                self.bell = true;
                self.bell_count +%= 1;
            },
            0x08 => self.backspace(),
            0x09 => self.tabForward(1),
            0x0A, 0x0B, 0x0C => try self.newline(),
            0x0D => self.carriageReturn(),
            0x0E => self.gl = 1, // SO
            0x0F => self.gl = 0, // SI
            else => {},
        }
    }

    // ------------------------------------------------------------ printing

    fn translateCharset(self: *const Terminal, cp: u21) u21 {
        if (self.charsets[self.gl] != .dec_special) return cp;
        if (cp < 0x5F or cp > 0x7E) return cp;
        const table = [_]u21{
            0x00A0, 0x25C6, 0x2592, 0x2409, 0x240C, 0x240D, 0x240A, 0x00B0, // _ ` a b c d e f
            0x00B1, 0x2424, 0x240B, 0x2518, 0x2510, 0x250C, 0x2514, 0x253C, // g h i j k l m n
            0x23BA, 0x23BB, 0x2500, 0x23BC, 0x23BD, 0x251C, 0x2524, 0x2534, // o p q r s t u v
            0x252C, 0x2502, 0x2264, 0x2265, 0x03C0, 0x2260, 0x00A3, 0x00B7, // w x y z { | } ~
        };
        return table[cp - 0x5F];
    }

    fn isPrintableAscii(b: u8) bool {
        return b >= 0x20 and b < 0x7F;
    }

    /// `putChar` for a run of printable ASCII (all width 1), writing whole
    /// row segments at a time.
    fn printAscii(self: *Terminal, run: []const u8) !void {
        if (run.len == 0) return;
        if (self.modes.insert or self.charsets[self.gl] == .dec_special) {
            for (run) |b| try self.putChar(b);
            return;
        }
        var tmpl = self.penCell(' ');
        tmpl.width = 1;
        var i: usize = 0;
        while (i < run.len) {
            if (self.wrap_pending and self.modes.autowrap) {
                self.markWrap();
                self.cursor_col = self.leftLimit();
                try self.index();
            }
            self.wrap_pending = false;
            const right = self.rightLimit();
            if (self.cursor_col > right) self.cursor_col = right;
            const col = self.cursor_col;
            const room: usize = @as(usize, right) + 1 - col;
            const n: u16 = @intCast(@min(room, run.len - i));
            // Only the ends of the segment can cut a wide pair in half.
            self.breakWideAt(self.cursor_row, col);
            self.breakWideAt(self.cursor_row, col + n - 1);
            self.bumpHi(self.cursor_row, col + n);
            const dst = self.rawRow(self.cursor_row)[col..][0..n];
            for (dst, run[i..][0..n]) |*c, b| {
                c.* = tmpl;
                c.char = b;
            }
            i += n;
            if (col + n > right) {
                self.cursor_col = right;
                self.wrap_pending = self.modes.autowrap;
            } else {
                self.cursor_col = col + n;
            }
        }
        self.last_char = run[run.len - 1];
    }

    pub fn putChar(self: *Terminal, ch: u21) !void {
        var cp = self.translateCharset(ch);
        if (self.absorbCluster(cp)) return;
        var w: u16 = unicode.width(cp);
        if (w == 0) return self.attachCombining(cp);
        if (w == 2 and self.cols < 2) {
            cp = unicode.replacement_char;
            w = 1;
        }

        if (self.wrap_pending and self.modes.autowrap) {
            self.markWrap();
            self.cursor_col = self.leftLimit();
            try self.index();
        }
        self.wrap_pending = false;

        const right = self.rightLimit();
        const width_limit: u16 = right + 1;
        if (self.cursor_col + w > width_limit) {
            if (self.modes.autowrap) {
                // A wide char that doesn't fit in the last column: blank that
                // column and wrap, like xterm.
                self.breakWideAt(self.cursor_row, self.cursor_col);
                const ec = @min(self.cursor_col, self.cols - 1);
                self.bumpHi(self.cursor_row, ec + 1);
                self.buffer[self.cellIndex(self.cursor_row, ec)] = self.eraseCell();
                self.markWrap();
                self.cursor_col = self.leftLimit();
                try self.index();
            } else {
                self.cursor_col = width_limit - w;
            }
        }

        if (self.modes.insert) self.insertBlanks(w);

        const row = self.cursor_row;
        const col = self.cursor_col;
        self.breakWideAt(row, col);
        if (w == 2) self.breakWideAt(row, col + 1);

        var cell = self.penCell(cp);
        cell.width = @intCast(w);
        self.bumpHi(row, col + w);
        self.buffer[self.cellIndex(row, col)] = cell;
        if (w == 2) {
            var spacer = self.penCell(' ');
            spacer.width = 0;
            self.buffer[self.cellIndex(row, col + 1)] = spacer;
        }
        self.last_char = cp;

        if (col + w > right) {
            self.cursor_col = right;
            self.wrap_pending = self.modes.autowrap;
        } else {
            self.cursor_col = col + w;
        }
    }

    /// Before overwriting (row, col), dissolve any wide pair it belongs to
    /// so no orphaned half is left behind.
    fn breakWideAt(self: *Terminal, row: u16, col: u16) void {
        if (row >= self.rows or col >= self.cols) return;
        const cell = &self.buffer[self.cellIndex(row, col)];
        if (cell.width == 0 and col > 0) {
            const lead = &self.buffer[self.cellIndex(row, col - 1)];
            if (lead.width == 2) lead.* = blankLike(lead.*);
        } else if (cell.width == 2 and col + 1 < self.cols) {
            const spacer = &self.buffer[self.cellIndex(row, col + 1)];
            if (spacer.width == 0) spacer.* = blankLike(spacer.*);
        }
    }

    fn blankLike(cell: Cell) Cell {
        var out = cell;
        out.char = ' ';
        out.width = 1;
        out.combining = .{0} ** Cell.max_combining;
        return out;
    }

    /// Fold a flag half, a ZWJ follower, or a skin-tone modifier into the
    /// previous cell so HarfBuzz shapes one glyph. Returns true when `cp`
    /// was absorbed and the cursor must not advance.
    fn absorbCluster(self: *Terminal, cp: u21) bool {
        if (self.wrap_pending) return false;
        const cell = self.previousCell() orelse return false;
        if (unicode.isRegionalIndicator(cp) and unicode.isRegionalIndicator(cell.char) and clusterLen(cell) == 1) {
            if (!appendCluster(cell, cp)) return false;
            self.widenFlag(cell);
            return true;
        }
        if (endsWithZwj(cell) or (unicode.isEmojiModifier(cp) and unicode.width(cell.char) == 2)) {
            return appendCluster(cell, cp);
        }
        return false;
    }

    fn previousCell(self: *Terminal) ?*Cell {
        if (self.cursor_col == 0) return null;
        var col = self.cursor_col - 1;
        if (self.buffer[self.cellIndex(self.cursor_row, col)].width == 0 and col > 0) col -= 1;
        self.bumpHi(self.cursor_row, col + 1);
        return &self.buffer[self.cellIndex(self.cursor_row, col)];
    }

    fn clusterLen(cell: *const Cell) usize {
        var n: usize = 1;
        for (cell.combining) |m| {
            if (m == 0) break;
            n += 1;
        }
        return n;
    }

    fn endsWithZwj(cell: *const Cell) bool {
        var last: u21 = 0;
        for (cell.combining) |m| {
            if (m == 0) break;
            last = m;
        }
        return last == 0x200D;
    }

    fn appendCluster(cell: *Cell, cp: u21) bool {
        for (&cell.combining) |*slot| {
            if (slot.* == 0) {
                slot.* = cp;
                return true;
            }
        }
        return false;
    }

    /// A completed flag is one wide glyph. A lone indicator that was one
    /// column wide grows into the next column when that column is empty.
    fn widenFlag(self: *Terminal, cell: *Cell) void {
        if (cell.width == 2) return;
        if (self.cursor_col == 0) return;
        var col = self.cursor_col - 1;
        if (self.buffer[self.cellIndex(self.cursor_row, col)].width == 0 and col > 0) col -= 1;
        if (col + 1 >= self.cols) return;
        self.bumpHi(self.cursor_row, col + 2);
        const next = &self.buffer[self.cellIndex(self.cursor_row, col + 1)];
        if (!(next.char == ' ' or next.char == 0 or next.width == 0)) return;
        cell.width = 2;
        next.* = self.penCell(' ');
        next.width = 0;
        if (self.cursor_col == col + 1) self.cursor_col = col + 2;
    }

    /// Attach a zero-width codepoint to the previously written cell.
    fn attachCombining(self: *Terminal, cp: u21) void {
        var col: u16 = undefined;
        if (self.wrap_pending) {
            col = self.cursor_col;
        } else {
            if (self.cursor_col == 0) return; // nothing to combine with on this row
            col = self.cursor_col - 1;
        }
        if (self.buffer[self.cellIndex(self.cursor_row, col)].width == 0 and col > 0) col -= 1;
        self.bumpHi(self.cursor_row, col + 1);
        const cell = &self.buffer[self.cellIndex(self.cursor_row, col)];
        for (&cell.combining) |*slot| {
            if (slot.* == 0) {
                slot.* = cp;
                return;
            }
        }
    }

    /// Repair wide pairs on one row after a bulk erase/move touched it.
    fn fixWideRow(self: *Terminal, row: u16) void {
        if (row >= self.rows) return;
        // Wide leads and spacers are never in the blank tail.
        const end = if (self.lazy_clear) self.hiRef(row).* else self.cols;
        var col: u16 = 0;
        while (col < end) : (col += 1) {
            const cell = &self.buffer[self.cellIndex(row, col)];
            if (cell.width == 2) {
                const ok = col + 1 < self.cols and self.buffer[self.cellIndex(row, col + 1)].width == 0;
                if (!ok) cell.* = blankLike(cell.*) else col += 1;
            } else if (cell.width == 0) {
                cell.* = blankLike(cell.*); // spacer without a lead
            }
        }
    }

    // ------------------------------------------------------------ cursor

    pub fn backspace(self: *Terminal) void {
        self.wrap_pending = false;
        const limit = self.leftLimit();
        if (self.cursor_col > limit) self.cursor_col -= 1;
    }

    pub fn carriageReturn(self: *Terminal) void {
        self.cursor_col = self.leftLimit();
        self.wrap_pending = false;
    }

    fn leftLimit(self: *const Terminal) u16 {
        if (!self.modes.lr_margin or self.cols == 0) return 0;
        return @min(self.margin_left, self.cols - 1);
    }

    fn rightLimit(self: *const Terminal) u16 {
        if (!self.modes.lr_margin or self.cols == 0) return self.cols -| 1;
        const right = @min(self.margin_right, self.cols - 1);
        return @max(right, self.leftLimit());
    }

    fn markWrap(self: *Terminal) void {
        const col = @min(self.rightLimit(), self.cols -| 1);
        self.bumpHi(self.cursor_row, col + 1);
        self.buffer[self.cellIndex(self.cursor_row, col)].soft_wrap = true;
    }

    /// LF / VT / FF.
    pub fn newline(self: *Terminal) !void {
        try self.index();
        if (self.modes.newline) self.cursor_col = self.leftLimit();
    }

    /// Backwards-compatible alias for `newline`.
    pub fn lineFeed(self: *Terminal) !void {
        try self.newline();
    }

    /// IND: move down one line, scrolling the region at its bottom margin.
    pub fn index(self: *Terminal) !void {
        self.wrap_pending = false;
        if (self.cursor_row == self.scroll_bottom) {
            try self.scrollUp(1);
        } else if (self.cursor_row + 1 < self.rows) {
            self.cursor_row += 1;
        }
    }

    /// RI: move up one line, scrolling the region down at its top margin.
    pub fn reverseIndex(self: *Terminal) void {
        self.wrap_pending = false;
        if (self.cursor_row == self.scroll_top) {
            self.scrollDown(1);
        } else if (self.cursor_row > 0) {
            self.cursor_row -= 1;
        }
    }

    pub fn cursorUp(self: *Terminal, n: u32) void {
        const limit: u16 = if (self.cursor_row >= self.scroll_top) self.scroll_top else 0;
        const d: u16 = @intCast(@min(n, self.rows));
        self.cursor_row = if (self.cursor_row >= limit + d) self.cursor_row - d else limit;
        self.wrap_pending = false;
    }

    pub fn cursorDown(self: *Terminal, n: u32) void {
        const limit: u16 = if (self.cursor_row <= self.scroll_bottom) self.scroll_bottom else self.rows - 1;
        const d: u16 = @intCast(@min(n, self.rows));
        self.cursor_row = @min(self.cursor_row + d, limit);
        self.wrap_pending = false;
    }

    pub fn cursorForward(self: *Terminal, n: u32) void {
        const inside = self.cursor_col >= self.leftLimit() and self.cursor_col <= self.rightLimit();
        const limit: u16 = if (inside) self.rightLimit() else self.cols -| 1;
        const d: u16 = @intCast(@min(n, self.cols));
        self.cursor_col = @min(self.cursor_col +| d, limit);
        self.wrap_pending = false;
    }

    pub fn cursorBack(self: *Terminal, n: u32) void {
        const inside = self.cursor_col >= self.leftLimit() and self.cursor_col <= self.rightLimit();
        const limit: u16 = if (inside) self.leftLimit() else 0;
        const d: u16 = @intCast(@min(n, self.cols));
        self.cursor_col = if (self.cursor_col >= limit + d) self.cursor_col - d else limit;
        self.wrap_pending = false;
    }

    /// CUP / HVP with 1-based coordinates, honoring origin mode.
    pub fn setCursorPos(self: *Terminal, row1: u32, col1: u32) void {
        var top: u32 = 0;
        var bottom: u32 = self.rows - 1;
        var left: u32 = 0;
        var right: u32 = if (self.cols == 0) 0 else self.cols - 1;
        if (self.modes.origin) {
            top = self.scroll_top;
            bottom = self.scroll_bottom;
            if (self.modes.lr_margin) {
                left = self.leftLimit();
                right = self.rightLimit();
            }
        }
        const r = @min(top + (@max(row1, 1) - 1), bottom);
        const c = @min(left + (@max(col1, 1) - 1), right);
        self.cursor_row = @intCast(r);
        self.cursor_col = @intCast(c);
        self.wrap_pending = false;
    }

    fn setCursorRow(self: *Terminal, row1: u32) void {
        self.setCursorPos(row1, @as(u32, self.cursor_col) + 1);
    }

    fn setCursorCol(self: *Terminal, col1: u32) void {
        self.cursor_col = @intCast(@min(@max(col1, 1) - 1, self.cols - 1));
        self.wrap_pending = false;
    }

    pub fn saveCursor(self: *Terminal) void {
        self.saved[@intFromBool(self.alt_active)] = .{
            .row = self.cursor_row,
            .col = self.cursor_col,
            .wrap_pending = self.wrap_pending,
            .pen = self.pen,
            .origin = self.modes.origin,
            .charsets = self.charsets,
            .gl = self.gl,
        };
    }

    pub fn restoreCursor(self: *Terminal) void {
        const s = self.saved[@intFromBool(self.alt_active)];
        self.cursor_row = @min(s.row, self.rows - 1);
        self.cursor_col = @min(s.col, self.cols - 1);
        self.wrap_pending = s.wrap_pending;
        self.pen = s.pen;
        self.modes.origin = s.origin;
        self.charsets = s.charsets;
        self.gl = s.gl;
    }

    // ------------------------------------------------------------ tabs

    pub fn isBlankCell(c: Cell) bool {
        return (c.char == ' ' or c.char == 0) and c.width == 1 and c.combining[0] == 0 and
            c.bg_color == color.default_bg and !c.underline and !c.inverse and !c.strikethrough and c.link == 0;
    }

    fn rowIsBlank(row: []const Cell) bool {
        for (row) |c| if (!isBlankCell(c)) return false;
        return true;
    }

    /// Append `line` wrapped at `cols` to `out` (at least one row). Returns the
    /// position of logical offset `cursor` (or of the line end) in the output.
    fn rewrapLine(alloc: std.mem.Allocator, out: *std.ArrayList([]Cell), line_in: []const Cell, cols: u16, cursor: ?usize, mark: ?usize) !struct { row: usize, col: u16, mark_row: usize } {
        // Trailing blanks are not content; a cursor past the text is placed
        // after it (clamped to the last column).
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
            const row = try alloc.alloc(Cell, cols);
            errdefer alloc.free(row);
            @memset(row, Cell.init());
            var col: u16 = 0;
            while (i < line.len and col < cols) {
                const c = line[i];
                if (c.width == 2 and col + 1 >= cols) {
                    if (cols < 2) {
                        // Cannot hold a wide char at all.
                        row[col] = Cell.init();
                        row[col].char = 0xFFFD;
                        i += 2;
                        col += 1;
                    }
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
            try out.append(row);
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

    fn identityMap(allocator: std.mem.Allocator, rows: u16) ![]u16 {
        const m = try allocator.alloc(u16, rows);
        for (m, 0..) |*v, i| v.* = @intCast(i);
        return m;
    }

    fn resetTabs(tabs: []bool) void {
        for (tabs, 0..) |*t, i| t.* = i % 8 == 0 and i != 0;
    }

    pub fn tabForward(self: *Terminal, n: u32) void {
        var left = n;
        while (left > 0 and self.cursor_col + 1 < self.cols) : (left -= 1) {
            var c = self.cursor_col + 1;
            while (c < self.cols - 1 and !self.tabs[c]) c += 1;
            self.cursor_col = c;
        }
        self.wrap_pending = false;
    }

    pub fn tabBack(self: *Terminal, n: u32) void {
        var left = n;
        while (left > 0 and self.cursor_col > 0) : (left -= 1) {
            var c = self.cursor_col - 1;
            while (c > 0 and !self.tabs[c]) c -= 1;
            self.cursor_col = c;
        }
        self.wrap_pending = false;
    }

    // ------------------------------------------------------------ scrolling

    /// Shift rows [top, bottom] up by n, blanking the bottom n rows.
    fn shiftUp(self: *Terminal, top: u16, bottom: u16, n_in: u32, to_scrollback: bool) !void {
        if (top > bottom) return;
        const height: u32 = @as(u32, bottom) - top + 1;
        const n: u16 = @intCast(@min(n_in, height));
        if (n == 0) return;
        if (to_scrollback) {
            // History is about to change: finish a deferred resize reflow first.
            if (self.live != null) try self.finishReflow();
            var r: u16 = 0;
            while (r < n) : (r += 1) try self.scrollback.pushLine(self.usedRow(top + r));
        }
        // Rotate row indices: O(rows), independent of the width.
        std.mem.rotate(u16, self.map[top .. @as(usize, bottom) + 1], n);
        self.rotateLineSize(top, bottom, n);
        const blank = self.eraseCell();
        var r: u16 = bottom + 1 - n;
        while (r <= bottom) : (r += 1) {
            self.clearRow(r, blank);
            self.line_size[r] = .normal;
        }
    }

    /// Shift rows [top, bottom] down by n, blanking the top n rows.
    fn shiftDown(self: *Terminal, top: u16, bottom: u16, n_in: u32) void {
        if (top > bottom) return;
        const height: u32 = @as(u32, bottom) - top + 1;
        const n: u16 = @intCast(@min(n_in, height));
        if (n == 0) return;
        std.mem.rotate(u16, self.map[top .. @as(usize, bottom) + 1], height - n);
        self.rotateLineSize(top, bottom, height - n);
        const blank = self.eraseCell();
        var r: u16 = top;
        while (r < top + n) : (r += 1) {
            self.clearRow(r, blank);
            self.line_size[r] = .normal;
        }
    }

    fn rotateLineSize(self: *Terminal, top: u16, bottom: u16, amount: usize) void {
        if (self.line_size.len != self.rows or top > bottom) return;
        const slice = self.line_size[top .. @as(usize, bottom) + 1];
        if (amount == 0 or slice.len == 0) return;
        std.mem.rotate(LineSize, slice, amount % slice.len);
    }

    /// SU / scroll the region up. Lines leaving a full-height primary-screen
    /// region go to scrollback.
    pub fn scrollUp(self: *Terminal, n: u32) !void {
        const keep = self.scroll_top == 0 and !self.alt_active;
        try self.shiftUp(self.scroll_top, self.scroll_bottom, n, keep);
    }

    /// SD / scroll the region down.
    pub fn scrollDown(self: *Terminal, n: u32) void {
        self.shiftDown(self.scroll_top, self.scroll_bottom, n);
    }

    fn cursorInRegion(self: *const Terminal) bool {
        return self.cursor_row >= self.scroll_top and self.cursor_row <= self.scroll_bottom;
    }

    /// IL
    pub fn insertLines(self: *Terminal, n: u32) void {
        if (!self.cursorInRegion()) return;
        self.shiftDown(self.cursor_row, self.scroll_bottom, n);
        self.cursor_col = 0;
        self.wrap_pending = false;
    }

    /// DL
    pub fn deleteLines(self: *Terminal, n: u32) !void {
        if (!self.cursorInRegion()) return;
        try self.shiftUp(self.cursor_row, self.scroll_bottom, n, false);
        self.cursor_col = 0;
        self.wrap_pending = false;
    }

    /// ICH / insert-mode helper: shift the rest of the line right by n.
    fn insertBlanks(self: *Terminal, n_in: u32) void {
        const row = self.rowSlice(self.cursor_row);
        const col = self.cursor_col;
        const n: u16 = @intCast(@min(n_in, self.cols - col));
        self.breakWideAt(self.cursor_row, col);
        if (col + n < self.cols) {
            std.mem.copyBackwards(Cell, row[col + n ..], row[col .. self.cols - n]);
        }
        @memset(row[col .. col + n], self.eraseCell());
        self.fixWideRow(self.cursor_row);
    }

    pub fn insertChars(self: *Terminal, n: u32) void {
        self.wrap_pending = false;
        self.insertBlanks(n);
    }

    /// DCH
    pub fn deleteChars(self: *Terminal, n_in: u32) void {
        self.wrap_pending = false;
        const row = self.rowSlice(self.cursor_row);
        const col = self.cursor_col;
        const n: u16 = @intCast(@min(n_in, self.cols - col));
        self.breakWideAt(self.cursor_row, col);
        if (col + n < self.cols) {
            std.mem.copyForwards(Cell, row[col .. self.cols - n], row[col + n ..]);
        }
        @memset(row[self.cols - n ..], self.eraseCell());
        self.fixWideRow(self.cursor_row);
    }

    /// ECH
    pub fn eraseChars(self: *Terminal, n_in: u32) void {
        self.wrap_pending = false;
        const row = self.rowSlice(self.cursor_row);
        const col = self.cursor_col;
        const n: u16 = @intCast(@min(n_in, self.cols - col));
        @memset(row[col .. col + n], self.eraseCell());
        self.fixWideRow(self.cursor_row);
    }

    // ------------------------------------------------------------ erase

    pub fn clear(self: *Terminal) !void {
        self.fillBuffer(self.buffer, self.eraseCell());
        self.cursor_row = 0;
        self.cursor_col = 0;
        self.wrap_pending = false;
    }

    pub fn eraseDisplay(self: *Terminal, mode: u32) !void {
        const blank = self.eraseCell();
        switch (mode) {
            0 => {
                self.clearRowFrom(self.cursor_row, self.cursor_col, blank);
                var r = self.cursor_row + 1;
                while (r < self.rows) : (r += 1) self.clearRow(r, blank);
            },
            1 => {
                var r: u16 = 0;
                while (r < self.cursor_row) : (r += 1) self.clearRow(r, blank);
                @memset(self.rowSlice(self.cursor_row)[0 .. @as(usize, self.cursor_col) + 1], blank);
            },
            2 => self.fillBuffer(self.buffer, blank),
            3 => {
                self.dropLive();
                self.scrollback.clear();
            },
            else => return,
        }
        self.wrap_pending = false;
        self.fixWideRow(self.cursor_row);
    }

    pub fn eraseLine(self: *Terminal, mode: u32) !void {
        const col = self.cursor_col;
        switch (mode) {
            0 => self.clearRowFrom(self.cursor_row, col, self.eraseCell()),
            1 => @memset(self.rowSlice(self.cursor_row)[0 .. col + 1], self.eraseCell()),
            2 => self.clearRow(self.cursor_row, self.eraseCell()),
            else => return,
        }
        self.wrap_pending = false;
        self.fixWideRow(self.cursor_row);
    }

    // ------------------------------------------------------------ screens

    fn enterAlt(self: *Terminal, clear_it: bool) void {
        if (!self.alt_active) {
            self.buffer = self.alt;
            self.map = self.alt_map;
            self.alt_active = true;
        }
        if (clear_it) self.fillBuffer(self.alt, self.eraseCell());
    }

    fn leaveAlt(self: *Terminal, clear_it: bool) void {
        if (!self.alt_active) return;
        if (clear_it) self.fillBuffer(self.alt, self.eraseCell());
        self.buffer = self.primary;
        self.map = self.primary_map;
        self.alt_active = false;
    }

    /// DECSTR
    pub fn softReset(self: *Terminal) void {
        self.cursor_visible = true;
        self.modes.insert = false;
        self.modes.origin = false;
        self.modes.autowrap = true;
        self.modes.app_cursor = false;
        self.modes.app_keypad = false;
        self.scroll_top = 0;
        self.scroll_bottom = self.rows - 1;
        self.modes.lr_margin = false;
        self.margin_left = 0;
        self.margin_right = self.cols -| 1;
        self.resetLineSizes();
        self.pen = .{};
        self.charsets = .{ .ascii, .ascii };
        self.gl = 0;
        self.saved = .{ .{}, .{} };
        self.wrap_pending = false;
    }

    /// RIS
    pub fn fullReset(self: *Terminal) void {
        self.leaveAlt(true);
        self.softReset();
        self.modes = .{ .allow_deccolm = self.allow_column_switch };
        self.cursor_shape = self.default_cursor_shape;
        resetTabs(self.tabs);
        self.fillBuffer(self.primary, Cell.init());
        self.fillBuffer(self.alt, Cell.init());
        self.cursor_row = 0;
        self.cursor_col = 0;
        self.parser.reset();
        self.shell.reset();
    }

    pub fn resize(self: *Terminal, rows_in: u16, cols_in: u16) !void {
        try self.finishReflow();
        return self.resizeImpl(rows_in, cols_in, .full);
    }

    /// Resize for one step of a burst (an interactive window drag): only the
    /// screen and the newest ~`live_tail_lines` lines of history are
    /// re-wrapped, so a step costs a few ms whatever the scrollback size.
    /// Older history keeps its old width (readers already accept rows of any
    /// width) until `finishReflow`, which the caller runs once the burst
    /// ends. Every step re-wraps from the state before the burst, so the
    /// final result is the same as one `resize` to the last size.
    pub fn resizeLive(self: *Terminal, rows_in: u16, cols_in: u16) !void {
        return self.resizeImpl(rows_in, cols_in, .live);
    }

    pub fn reflowPending(self: *const Terminal) bool {
        return self.live != null;
    }

    const ReflowMode = enum { full, live, legacy };

    fn resizeImpl(self: *Terminal, rows_in: u16, cols_in: u16, mode: ReflowMode) !void {
        const new_rows = @max(rows_in, 1);
        const new_cols = @max(cols_in, 1);
        if (new_rows == self.rows and new_cols == self.cols) return;

        if (self.pty) |pty| try pty.setWindowSize(new_rows, new_cols);

        const new_alt = try self.allocator.alloc(Cell, @as(usize, new_rows) * new_cols);
        errdefer self.allocator.free(new_alt);
        const new_amap = try identityMap(self.allocator, new_rows);
        errdefer self.allocator.free(new_amap);
        const new_tabs = try self.allocator.alloc(bool, new_cols);
        errdefer self.allocator.free(new_tabs);
        resetTabs(new_tabs);
        const new_ls = try self.allocator.alloc(LineSize, new_rows);
        errdefer self.allocator.free(new_ls);
        @memset(new_ls, .normal);
        // New grids: extents start "fully used" (exact, but cheap enough).
        const new_hi_p = try self.allocator.alloc(u16, new_rows);
        errdefer self.allocator.free(new_hi_p);
        const new_hi_a = try self.allocator.alloc(u16, new_rows);
        errdefer self.allocator.free(new_hi_a);
        @memset(new_hi_p, new_cols);
        @memset(new_hi_a, new_cols);

        // Primary screen + scrollback: re-wrap logical lines at the new width.
        const pcur: SavedCursor = if (self.alt_active) self.saved[0] else .{ .row = self.cursor_row, .col = self.cursor_col };
        const re = switch (mode) {
            .full => try self.reflowPrimary(new_rows, new_cols, pcur.row, pcur.col),
            .live => try self.reflowLive(new_rows, new_cols, pcur.row, pcur.col),
            .legacy => try self.reflowPrimaryLegacy(new_rows, new_cols, pcur.row, pcur.col),
        };
        errdefer {
            self.allocator.free(re.cells);
            self.allocator.free(re.map);
        }

        // Alternate screen: full-screen apps redraw on SIGWINCH, so just
        // keep the cursor on screen (dropping rows off the top if needed).
        const acur_row = if (self.alt_active) self.cursor_row else self.saved[1].row;
        const shift: u16 = if (acur_row >= new_rows) acur_row - new_rows + 1 else 0;
        copyGridMapped(new_alt, new_rows, new_cols, self.alt, self.alt_map, self.rows, self.cols, shift);

        self.allocator.free(self.primary);
        self.allocator.free(self.alt);
        self.allocator.free(self.primary_map);
        self.allocator.free(self.alt_map);
        self.allocator.free(self.tabs);
        self.allocator.free(self.hi_primary);
        self.allocator.free(self.hi_alt);
        self.hi_primary = new_hi_p;
        self.hi_alt = new_hi_a;
        self.primary = re.cells;
        self.primary_map = re.map;
        self.alt = new_alt;
        self.alt_map = new_amap;
        self.tabs = new_tabs;
        self.buffer = if (self.alt_active) new_alt else re.cells;
        self.map = if (self.alt_active) new_amap else re.map;
        self.rows = new_rows;
        self.cols = new_cols;
        if (self.alt_active) {
            self.cursor_row = @min(self.cursor_row - shift, new_rows - 1);
            self.cursor_col = @min(self.cursor_col, new_cols - 1);
            self.saved[0].row = re.cursor_row;
            self.saved[0].col = re.cursor_col;
        } else {
            self.cursor_row = re.cursor_row;
            self.cursor_col = re.cursor_col;
            self.saved[1].row = @min(self.saved[1].row, new_rows - 1);
            self.saved[1].col = @min(self.saved[1].col, new_cols - 1);
        }
        self.wrap_pending = false;
        self.scroll_top = 0;
        self.scroll_bottom = new_rows - 1;
        self.margin_left = 0;
        self.margin_right = new_cols - 1;
        self.allocator.free(self.line_size);
        self.line_size = new_ls;
        self.layout_gen +%= 1;
        // Wide pairs cut by the alt-screen crop.
        const keep_buf = self.buffer;
        const keep_map = self.map;
        self.buffer = new_alt;
        self.map = new_amap;
        var r: u16 = 0;
        while (r < new_rows) : (r += 1) self.fixWideRow(r);
        self.buffer = keep_buf;
        self.map = keep_map;
    }

    const Reflowed = struct { cells: []Cell, map: []u16, cursor_row: u16, cursor_col: u16 };

    /// Rebuild scrollback + primary grid with every soft-wrapped logical
    /// line re-wrapped at `new_cols`. The cursor keeps its place in the
    /// text and, where possible, its row on screen.
    fn reflowPrimary(self: *Terminal, new_rows: u16, new_cols: u16, cur_row: u16, cur_col: u16) !Reflowed {
        const used = usedRows(self.primary, self.primary_map, self.rows, self.cols, cur_row);
        self.scrollback.linearize();
        const hist = self.scrollback.lines.items;
        var rf = reflow.Reflower.init(self.scrollback.allocator, new_cols);
        defer rf.deinit();
        // History buffers are consumed as we go; on failure drop what is left.
        errdefer self.scrollback.clear();
        const res = try rf.run(.{
            .hist = hist,
            .consume = true,
            .screen = self.primary,
            .screen_map = self.primary_map,
            .screen_cols = self.cols,
            .used = used,
        }, .{ .row = hist.len + cur_row, .col = cur_col }, hist.len);
        const old_total = self.scrollback.total;
        const old_len = hist.len;
        self.scrollback.clear(); // every entry was moved out (empty)
        const re = try self.placeReflowed(&rf, res, new_rows, new_cols, true);
        self.scrollback.total = old_total - old_len + self.scrollback.len();
        return re;
    }

    /// Old screen rows that matter: up to the cursor or the last non-blank
    /// row, whichever is lower.
    fn usedRows(grid: []const Cell, map: ?[]const u16, rows: u16, cols: u16, cur_row: u16) usize {
        var used: u16 = cur_row + 1;
        var r: u16 = rows;
        while (r > used) : (r -= 1) {
            const pr: usize = if (map) |m| m[r - 1] else r - 1;
            if (!rowIsBlank(grid[pr * cols ..][0..cols])) {
                used = r;
                break;
            }
        }
        return used;
    }

    /// Pick the screen rows out of a reflow's output (keep the old top line
    /// at the top, scroll only as far as needed to keep the cursor on
    /// screen, so history is never pulled into view) and append the rows
    /// above them to the scrollback (capped at `max_lines` when `cap`).
    fn placeReflowed(self: *Terminal, rf: *reflow.Reflower, res: reflow.Result, new_rows: u16, new_cols: u16, cap: bool) !Reflowed {
        const alloc = self.allocator;
        const out = rf.out.items;
        const n_out = out.len;
        const c_abs = res.cursor_abs orelse n_out;
        const top: usize = @max(@min(res.anchor, c_abs), c_abs -| (new_rows - 1));

        const cells = try alloc.alloc(Cell, @as(usize, new_rows) * new_cols);
        errdefer alloc.free(cells);
        @memset(cells, Cell.init());
        const map = try identityMap(alloc, new_rows);
        errdefer alloc.free(map);
        var r: usize = 0;
        while (r < new_rows and top + r < n_out) : (r += 1) {
            const row = out[top + r].cells();
            @memcpy(cells[r * new_cols ..][0..row.len], row);
        }

        const first = if (cap and top > self.scrollback.max_lines) top - self.scrollback.max_lines else 0;
        try self.scrollback.lines.ensureUnusedCapacity(top - first);
        for (out[first..top]) |*line| {
            self.scrollback.lines.appendAssumeCapacity(line.*);
            line.* = .{ .buf = &.{}, .len = 0 };
        }

        const crow: u16 = if (c_abs >= top) @intCast(@min(c_abs - top, new_rows - 1)) else 0;
        return .{ .cells = cells, .map = map, .cursor_row = crow, .cursor_col = @min(res.cursor_col, new_cols - 1) };
    }

    // ------------------------------------------------------------ live resize

    /// How many of the newest history lines a live resize step re-wraps
    /// (rounded up to a logical-line boundary).
    pub const live_tail_lines = 200;

    pub const LiveReflow = struct {
        /// `scrollback.lines.items[0..head_len]`: history not yet re-wrapped
        /// (still at the widths it had before the burst).
        head_len: usize,
        /// `scrollback.total - scrollback.len()` before the burst.
        total_base: u64,
        /// Source for every step: the newest history lines and the primary
        /// screen (row order) as they were before the burst (or as output
        /// left them, see `rebaseLive`).
        tail: []scrollback_mod.Line,
        screen: []Cell,
        rows: u16,
        cols: u16,
        cur_row: u16,
        cur_col: u16,
        /// The primary grid (row order) and cursor the last step produced;
        /// if the screen differs at the next step, output changed it.
        last: []Cell,
        last_row: u16 = 0,
        last_col: u16 = 0,
    };

    fn lineWrapped(line: scrollback_mod.Line) bool {
        const c = line.cells();
        return c.len > 0 and c[c.len - 1].soft_wrap;
    }

    fn copyPrimaryRows(self: *const Terminal, dst: []Cell) void {
        var r: u16 = 0;
        while (r < self.rows) : (r += 1) @memcpy(dst[@as(usize, r) * self.cols ..][0..self.cols], self.primaryRow(r));
    }

    fn beginLive(self: *Terminal, cur_row: u16, cur_col: u16) !void {
        const alloc = self.allocator;
        self.scrollback.linearize();
        const lines = &self.scrollback.lines;
        const n = lines.items.len;
        // Split on a logical-line boundary so both halves re-wrap alone.
        var split = n -| live_tail_lines;
        while (split > 0 and lineWrapped(lines.items[split - 1])) split -= 1;
        const cells_n = @as(usize, self.rows) * self.cols;
        const screen = try alloc.alloc(Cell, cells_n);
        errdefer alloc.free(screen);
        const last = try alloc.alloc(Cell, cells_n);
        errdefer alloc.free(last);
        const tail = try alloc.dupe(scrollback_mod.Line, lines.items[split..]);
        self.copyPrimaryRows(screen);
        @memcpy(last, screen);
        lines.shrinkRetainingCapacity(split);
        self.live = .{
            .head_len = split,
            .total_base = self.scrollback.total - n,
            .tail = tail,
            .screen = screen,
            .rows = self.rows,
            .cols = self.cols,
            .cur_row = cur_row,
            .cur_col = cur_col,
            .last = last,
            .last_row = cur_row,
            .last_col = cur_col,
        };
    }

    /// Output arrived between steps (e.g. the shell redrew its prompt after
    /// SIGWINCH): take the current tail + screen as the new source.
    fn liveChanged(self: *const Terminal, lv: *const LiveReflow, cur_row: u16, cur_col: u16) bool {
        if (cur_row != lv.last_row or cur_col != lv.last_col) return true;
        if (lv.last.len != @as(usize, self.rows) * self.cols) return true;
        var r: u16 = 0;
        while (r < self.rows) : (r += 1) {
            const a = std.mem.sliceAsBytes(lv.last[@as(usize, r) * self.cols ..][0..self.cols]);
            if (!std.mem.eql(u8, a, std.mem.sliceAsBytes(self.primaryRow(r)))) return true;
        }
        return false;
    }

    fn rebaseLive(self: *Terminal, cur_row: u16, cur_col: u16) !void {
        const alloc = self.allocator;
        const lv = &self.live.?;
        const lines = &self.scrollback.lines;
        const cells_n = @as(usize, self.rows) * self.cols;
        const screen = try alloc.alloc(Cell, cells_n);
        errdefer alloc.free(screen);
        const tail = try alloc.dupe(scrollback_mod.Line, lines.items[lv.head_len..]);
        for (lv.tail) |l| self.scrollback.allocator.free(l.buf);
        alloc.free(lv.tail);
        alloc.free(lv.screen);
        lines.shrinkRetainingCapacity(lv.head_len);
        self.copyPrimaryRows(screen);
        lv.tail = tail;
        lv.screen = screen;
        lv.rows = self.rows;
        lv.cols = self.cols;
        lv.cur_row = cur_row;
        lv.cur_col = cur_col;
    }

    fn reflowLive(self: *Terminal, new_rows: u16, new_cols: u16, cur_row: u16, cur_col: u16) !Reflowed {
        const alloc = self.allocator;
        if (self.live) |*lv| {
            if (self.liveChanged(lv, cur_row, cur_col)) try self.rebaseLive(cur_row, cur_col) else {
                // Drop the previous step's re-wrapped tail.
                const lines = &self.scrollback.lines;
                for (lines.items[lv.head_len..]) |l| self.scrollback.allocator.free(l.buf);
                lines.shrinkRetainingCapacity(lv.head_len);
            }
        } else try self.beginLive(cur_row, cur_col);
        const lv = &self.live.?;
        const last = try alloc.realloc(lv.last, @as(usize, new_rows) * new_cols);
        lv.last = last;

        const used = usedRows(lv.screen, null, lv.rows, lv.cols, lv.cur_row);
        var rf = reflow.Reflower.init(self.scrollback.allocator, new_cols);
        defer rf.deinit();
        const res = try rf.run(.{
            .hist = lv.tail,
            .consume = false,
            .screen = lv.screen,
            .screen_cols = lv.cols,
            .used = used,
        }, .{ .row = lv.tail.len + lv.cur_row, .col = lv.cur_col }, lv.tail.len);
        const re = try self.placeReflowed(&rf, res, new_rows, new_cols, false);
        self.scrollback.total = lv.total_base + self.scrollback.len();
        @memcpy(lv.last, re.cells);
        lv.last_row = re.cursor_row;
        lv.last_col = re.cursor_col;
        return re;
    }

    /// Finish a burst of `resizeLive` steps: re-wrap the rest of the history
    /// at the current width. No-op when nothing is pending. Only history
    /// changes; the screen is already final.
    pub fn finishReflow(self: *Terminal) !void {
        const lv = self.live orelse return;
        defer self.dropLive();
        const sb = &self.scrollback;
        const alloc = sb.allocator; // rows and the line list belong to the scrollback
        const head = sb.lines.items[0..lv.head_len];
        var rf = reflow.Reflower.init(alloc, self.cols);
        defer rf.deinit();
        errdefer sb.clear();
        _ = try rf.run(.{ .hist = head, .consume = true }, null, null);

        const tail_n = sb.lines.items.len - lv.head_len;
        const combined = rf.out.items.len + tail_n;
        const drop = combined -| sb.max_lines;
        var lines = try std.ArrayList(scrollback_mod.Line).initCapacity(alloc, combined - drop);
        for (rf.out.items, 0..) |*l, i| {
            if (i >= drop) lines.appendAssumeCapacity(l.*) else alloc.free(l.buf);
            l.* = .{ .buf = &.{}, .len = 0 };
        }
        for (sb.lines.items[lv.head_len..], rf.out.items.len..) |l, i| {
            if (i >= drop) lines.appendAssumeCapacity(l) else alloc.free(l.buf);
        }
        sb.lines.deinit(); // head entries were all moved out (empty)
        sb.lines = lines;
        sb.head = 0;
        sb.total = lv.total_base + sb.len();
        self.layout_gen +%= 1;
    }

    /// Forget the live-resize source (the scrollback is left as it is).
    fn dropLive(self: *Terminal) void {
        const lv = self.live orelse return;
        for (lv.tail) |l| self.scrollback.allocator.free(l.buf);
        self.allocator.free(lv.tail);
        self.allocator.free(lv.screen);
        self.allocator.free(lv.last);
        self.live = null;
    }

    /// The original per-row reflow, kept as the reference the optimised
    /// `reflowPrimary` is tested against (tests only).
    fn reflowPrimaryLegacy(self: *Terminal, new_rows: u16, new_cols: u16, cur_row: u16, cur_col: u16) !Reflowed {
        const alloc = self.allocator;
        const row_alloc = self.scrollback.allocator; // rows end up in the scrollback
        var out_rows = std.ArrayList([]Cell).init(alloc);
        defer {
            for (out_rows.items) |row| row_alloc.free(row);
            out_rows.deinit();
        }
        var logical = std.ArrayList(Cell).init(alloc);
        defer logical.deinit();

        // Old screen rows that matter: up to the cursor or the last
        // non-blank row, whichever is lower.
        var used: u16 = cur_row + 1;
        {
            var r: u16 = self.rows;
            while (r > used) : (r -= 1) {
                if (!rowIsBlank(self.primaryRow(r - 1))) {
                    used = r;
                    break;
                }
            }
        }

        const hist_len = self.scrollback.len();
        const total_phys = hist_len + used;
        var cursor_abs: ?usize = null; // output row of the cursor
        var cursor_col_out: u16 = 0;
        var pending_cursor: ?usize = null;
        var pending_top: ?usize = null;
        var anchor: usize = 0; // output row holding the old screen's top-left
        var phys: usize = 0;
        while (phys < total_phys) : (phys += 1) {
            const row: []const Cell = if (phys < hist_len) self.scrollback.getLine(phys).? else self.primaryRow(@intCast(phys - hist_len));
            const wrapped = row.len > 0 and row[row.len - 1].soft_wrap;
            const is_cursor_row = phys == hist_len + cur_row;
            var cursor_off: ?usize = null;
            if (is_cursor_row) cursor_off = logical.items.len + @min(cur_col, row.len);
            if (phys == hist_len) pending_top = logical.items.len;
            var take = row.len;
            if (wrapped and phys + 1 < total_phys) {
                // A wide char that didn't fit left a blank pad in the last column.
                const next: []const Cell = if (phys + 1 < hist_len) self.scrollback.getLine(phys + 1).? else self.primaryRow(@intCast(phys + 1 - hist_len));
                if (next.len > 0 and next[0].width == 2 and isBlankCell(row[row.len - 1])) take -= 1;
            }
            try logical.appendSlice(row[0..take]);
            if (logical.items.len > 0) logical.items[logical.items.len - 1].soft_wrap = false;
            // Remember the cursor as an offset into the logical line.
            if (cursor_off) |off| pending_cursor = off;
            if (wrapped and phys + 1 < total_phys) continue;
            const line_start_row = out_rows.items.len;
            const pos = try rewrapLine(row_alloc, &out_rows, logical.items, new_cols, pending_cursor, pending_top);
            if (pending_cursor != null) {
                cursor_abs = line_start_row + pos.row;
                cursor_col_out = pos.col;
                pending_cursor = null;
            }
            if (pending_top != null) {
                anchor = line_start_row + pos.mark_row;
                pending_top = null;
            }
            logical.clearRetainingCapacity();
        }

        // Choose which output rows form the screen: keep the old top line
        // at the top, scrolling only as far as needed to keep the cursor
        // on screen (so history is never pulled into view).
        const n_out = out_rows.items.len;
        const c_abs = cursor_abs orelse n_out;
        const top: usize = @max(@min(anchor, c_abs), c_abs -| (new_rows - 1));

        const cells = try alloc.alloc(Cell, @as(usize, new_rows) * new_cols);
        errdefer alloc.free(cells);
        @memset(cells, Cell.init());
        const map = try identityMap(alloc, new_rows);
        errdefer alloc.free(map);
        var r: usize = 0;
        while (r < new_rows and top + r < n_out) : (r += 1) {
            @memcpy(cells[r * new_cols ..][0..new_cols], out_rows.items[top + r]);
        }

        // History = rows above `top` (newest kept when over the limit).
        const old_total = self.scrollback.total;
        const old_len = self.scrollback.len();
        self.scrollback.clear();
        const first = if (top > self.scrollback.max_lines) top - self.scrollback.max_lines else 0;
        try self.scrollback.lines.ensureTotalCapacity(top - first);
        for (out_rows.items[first..top]) |*row| {
            try self.scrollback.appendOwned(row.*);
            row.* = &.{};
        }
        self.scrollback.total = old_total - old_len + self.scrollback.len();

        const crow: u16 = if (c_abs >= top) @intCast(@min(c_abs - top, new_rows - 1)) else 0;
        return .{ .cells = cells, .map = map, .cursor_row = crow, .cursor_col = @min(cursor_col_out, new_cols - 1) };
    }

    fn primaryRow(self: *const Terminal, row: u16) []Cell {
        const start = @as(usize, self.primary_map[row]) * self.cols;
        return self.primary[start .. start + self.cols];
    }

    fn copyGrid(dst: []Cell, dst_rows: u16, dst_cols: u16, src: []const Cell, src_rows: u16, src_cols: u16, src_row_offset: u16) void {
        @memset(dst, Cell.init());
        const cols = @min(dst_cols, src_cols);
        var r: u16 = 0;
        while (r < dst_rows and r + src_row_offset < src_rows) : (r += 1) {
            const s = @as(usize, r + src_row_offset) * src_cols;
            const d = @as(usize, r) * dst_cols;
            @memcpy(dst[d .. d + cols], src[s .. s + cols]);
        }
    }

    fn copyGridMapped(dst: []Cell, dst_rows: u16, dst_cols: u16, src: []const Cell, src_map: []const u16, src_rows: u16, src_cols: u16, src_row_offset: u16) void {
        @memset(dst, Cell.init());
        const cols = @min(dst_cols, src_cols);
        var r: u16 = 0;
        while (r < dst_rows and r + src_row_offset < src_rows) : (r += 1) {
            const s = @as(usize, src_map[r + src_row_offset]) * src_cols;
            const d = @as(usize, r) * dst_cols;
            @memcpy(dst[d .. d + cols], src[s .. s + cols]);
            if (cols < src_cols) dst[d + cols - 1].soft_wrap = false;
        }
    }

    // ------------------------------------------------------------ ESC

    fn escDispatch(self: *Terminal, intermediate: u8, final: u8) !void {
        switch (intermediate) {
            0 => switch (final) {
                '7' => self.saveCursor(),
                '8' => self.restoreCursor(),
                'D' => try self.index(),
                'E' => {
                    self.carriageReturn();
                    try self.index();
                },
                'H' => self.tabs[self.cursor_col] = true,
                'M' => self.reverseIndex(),
                'c' => self.fullReset(),
                '=' => self.modes.app_keypad = true,
                '>' => self.modes.app_keypad = false,
                else => {},
            },
            '(', ')' => {
                const slot: usize = if (intermediate == '(') 0 else 1;
                self.charsets[slot] = if (final == '0') .dec_special else .ascii;
            },
            '#' => switch (final) {
                '3' => self.setLineSize(.double_height_top),
                '4' => self.setLineSize(.double_height_bottom),
                '5' => self.setLineSize(.normal),
                '6' => self.setLineSize(.double_width),
                '8' => self.decaln(),
                else => {},
            },
            else => {},
        }
    }

    /// DECALN: fill the screen with 'E' (alignment test).
    fn decaln(self: *Terminal) void {
        var cell = Cell.init();
        cell.char = 'E';
        self.fillBuffer(self.buffer, cell);
        self.resetLineSizes();
        self.scroll_top = 0;
        self.scroll_bottom = self.rows - 1;
        self.margin_left = 0;
        self.margin_right = self.cols -| 1;
        self.cursor_row = 0;
        self.cursor_col = 0;
        self.wrap_pending = false;
    }

    // ------------------------------------------------------------ CSI

    fn csiDispatch(self: *Terminal, p: CSIParams, final: u8) !void {
        if (p.intermediate != 0) return self.csiIntermediate(p, final);
        switch (p.private) {
            0 => {},
            '?' => return self.csiPrivate(p, final),
            '>' => {
                switch (final) {
                    'c' => self.reply("\x1b[>1;10;0c", .{}), // DA2: VT220, version 10
                    'q' => self.reply("\x1bP>|YouNeeK Death Terminal 0.1.0\x1b\\", .{}), // XTVERSION
                    else => {},
                }
                return;
            },
            else => return,
        }

        const n1 = p.getNonZero(0, 1);
        switch (final) {
            '@' => self.insertChars(n1),
            'A' => self.cursorUp(n1),
            'B', 'e' => self.cursorDown(n1),
            'C', 'a' => self.cursorForward(n1),
            'D' => self.cursorBack(n1),
            'E' => {
                self.cursorDown(n1);
                self.cursor_col = 0;
            },
            'F' => {
                self.cursorUp(n1);
                self.cursor_col = 0;
            },
            'G', '`' => self.setCursorCol(n1),
            'H', 'f' => self.setCursorPos(p.getNonZero(0, 1), p.getNonZero(1, 1)),
            'I' => self.tabForward(n1),
            'J' => try self.eraseDisplay(p.getParam(0, 0)),
            'K' => try self.eraseLine(p.getParam(0, 0)),
            'L' => self.insertLines(n1),
            'M' => try self.deleteLines(n1),
            'P' => self.deleteChars(n1),
            'S' => try self.scrollUp(n1),
            'T' => if (p.param_count <= 1) self.scrollDown(n1),
            'X' => self.eraseChars(n1),
            'Z' => self.tabBack(n1),
            'b' => {
                if (self.last_char != 0) {
                    var i: u32 = 0;
                    const count = @min(n1, @as(u32, self.rows) * self.cols);
                    while (i < count) : (i += 1) try self.putChar(self.last_char);
                }
            },
            'c' => if (p.getParam(0, 0) == 0) self.reply("\x1b[?62;22c", .{}), // DA1: VT220 + ANSI color
            'd' => self.setCursorRow(n1),
            'g' => switch (p.getParam(0, 0)) {
                0 => self.tabs[self.cursor_col] = false,
                3 => @memset(self.tabs, false),
                else => {},
            },
            'h' => self.setAnsiModes(p, true),
            'l' => self.setAnsiModes(p, false),
            'm' => self.sgr(p),
            'n' => switch (p.getParam(0, 0)) {
                5 => self.reply("\x1b[0n", .{}),
                6 => self.reply("\x1b[{d};{d}R", .{ self.reportRow(), @as(u32, self.cursor_col) + 1 }),
                else => {},
            },
            'r' => self.setScrollRegion(p.getNonZero(0, 1), p.getNonZero(1, self.rows)),
            // DECSLRM when DECLRMM is on; otherwise ANSI save-cursor.
            's' => if (self.modes.lr_margin)
                self.setLeftRightMargins(p.getNonZero(0, 1), p.getParam(1, self.cols))
            else
                self.saveCursor(),
            'u' => self.restoreCursor(),
            't' => switch (p.getParam(0, 0)) {
                18 => self.reply("\x1b[8;{d};{d}t", .{ self.rows, self.cols }),
                else => {},
            },
            else => {},
        }
    }

    fn reportRow(self: *const Terminal) u32 {
        const base: u16 = if (self.modes.origin) self.scroll_top else 0;
        return @as(u32, self.cursor_row - base) + 1;
    }

    fn csiIntermediate(self: *Terminal, p: CSIParams, final: u8) !void {
        switch (p.intermediate) {
            ' ' => if (final == 'q' and p.private == 0) {
                // DECSCUSR
                const v = p.getParam(0, 0);
                self.cursor_shape = switch (v) {
                    0 => self.default_cursor_shape,
                    3, 4 => .underline,
                    5, 6 => .bar,
                    else => .block,
                };
                self.modes.cursor_blink = v == 0 or v % 2 == 1;
            },
            '!' => if (final == 'p') self.softReset(),
            '$' => if (final == 'p') {
                // DECRQM
                const mode = p.getParam(0, 0);
                const state: u8 = if (p.private == '?') self.privateModeState(mode) else self.ansiModeState(mode);
                if (p.private == '?') {
                    self.reply("\x1b[?{d};{d}$y", .{ mode, state });
                } else {
                    self.reply("\x1b[{d};{d}$y", .{ mode, state });
                }
            },
            else => {},
        }
    }

    fn setScrollRegion(self: *Terminal, top1: u32, bottom1: u32) void {
        const bottom = @min(bottom1, self.rows);
        if (top1 >= bottom) return;
        self.scroll_top = @intCast(top1 - 1);
        self.scroll_bottom = @intCast(bottom - 1);
        self.setCursorPos(1, 1);
    }

    // ------------------------------------------------------------ modes

    fn setAnsiModes(self: *Terminal, p: CSIParams, on: bool) void {
        var i: u8 = 0;
        while (i < p.param_count) : (i += 1) switch (p.params[i]) {
            4 => self.modes.insert = on,
            20 => self.modes.newline = on,
            else => {},
        };
    }

    fn ansiModeState(self: *const Terminal, mode: u32) u8 {
        return switch (mode) {
            4 => if (self.modes.insert) 1 else 2,
            20 => if (self.modes.newline) 1 else 2,
            else => 0,
        };
    }

    fn csiPrivate(self: *Terminal, p: CSIParams, final: u8) !void {
        switch (final) {
            'h', 'l' => {
                const on = final == 'h';
                var i: u8 = 0;
                while (i < p.param_count) : (i += 1) self.setPrivateMode(p.params[i], on);
            },
            'J' => try self.eraseDisplay(p.getParam(0, 0)), // DECSED (no protection)
            'K' => try self.eraseLine(p.getParam(0, 0)), // DECSEL
            'n' => switch (p.getParam(0, 0)) {
                6 => self.reply("\x1b[?{d};{d}R", .{ self.reportRow(), @as(u32, self.cursor_col) + 1 }),
                15 => self.reply("\x1b[?13n", .{}), // no printer
                26 => self.reply("\x1b[?27;1;0;0n", .{}), // US keyboard
                else => {},
            },
            else => {},
        }
    }

    fn setPrivateMode(self: *Terminal, mode: u32, on: bool) void {
        switch (mode) {
            1 => self.modes.app_cursor = on,
            // DECCOLM: 80/132 columns when allowed (config + ?40), like
            // xterm; ignored entirely otherwise.
            3 => self.setColumnMode(on),
            5 => self.modes.reverse_video = on,
            6 => {
                self.modes.origin = on;
                self.setCursorPos(1, 1);
            },
            7 => {
                self.modes.autowrap = on;
                if (!on) self.wrap_pending = false;
            },
            9 => self.modes.mouse = if (on) .x10 else .off,
            12 => self.modes.cursor_blink = on,
            25 => self.cursor_visible = on,
            40 => self.modes.allow_deccolm = on and self.allow_column_switch,
            69 => {
                self.modes.lr_margin = on;
                if (!on) {
                    self.margin_left = 0;
                    self.margin_right = self.cols -| 1;
                }
            },
            47 => if (on) self.enterAlt(false) else self.leaveAlt(false),
            1047 => if (on) self.enterAlt(false) else self.leaveAlt(true),
            1048 => if (on) self.saveCursor() else self.restoreCursor(),
            1049 => if (on) {
                if (!self.alt_active) {
                    self.saveCursor();
                    self.enterAlt(true);
                }
            } else if (self.alt_active) {
                self.leaveAlt(false);
                self.restoreCursor();
            },
            1000 => self.modes.mouse = if (on) .normal else .off,
            1002 => self.modes.mouse = if (on) .button else .off,
            1003 => self.modes.mouse = if (on) .any else .off,
            1004 => self.modes.focus_events = on,
            1006 => self.modes.mouse_sgr = on,
            2004 => self.modes.bracketed_paste = on,
            else => {},
        }
    }

    /// DECCOLM. The width changes (if this grid may resize) and, as on a
    /// VT100, the screen is cleared, the cursor homed and the margins reset.
    fn setColumnMode(self: *Terminal, on: bool) void {
        if (!self.modes.allow_deccolm) return;
        self.modes.col132 = on;
        const want: u16 = if (on) 132 else 80;
        if (self.deccolm_resizes and self.cols != want) self.resize(self.rows, want) catch {};
        self.scroll_top = 0;
        self.scroll_bottom = self.rows - 1;
        self.margin_left = 0;
        self.margin_right = self.cols -| 1;
        self.resetLineSizes();
        self.fillBuffer(self.buffer, self.eraseCell());
        self.setCursorPos(1, 1);
    }

    fn setLineSize(self: *Terminal, size: LineSize) void {
        if (self.cursor_row < self.line_size.len) self.line_size[self.cursor_row] = size;
    }

    fn resetLineSizes(self: *Terminal) void {
        @memset(self.line_size, .normal);
    }

    fn setLeftRightMargins(self: *Terminal, left1: u32, right1: u32) void {
        if (!self.modes.lr_margin or self.cols < 2) return;
        const left = @max(left1, 1);
        const right = @min(@max(right1, 1), self.cols);
        if (left >= right) return;
        self.margin_left = @intCast(left - 1);
        self.margin_right = @intCast(right - 1);
        self.setCursorPos(1, 1);
    }

    /// True when a blink phase should run: SGR blink cells or a blinking cursor.
    pub fn wantsBlink(self: *const Terminal) bool {
        if (self.modes.cursor_blink) return true;
        for (self.buffer) |c| if (c.blink and c.width != 0 and c.char != ' ') return true;
        return false;
    }

    fn privateModeState(self: *const Terminal, mode: u32) u8 {
        const m = self.modes;
        const v: ?bool = switch (mode) {
            1 => m.app_cursor,
            3 => m.col132,
            40 => m.allow_deccolm,
            69 => m.lr_margin,
            5 => m.reverse_video,
            6 => m.origin,
            7 => m.autowrap,
            9 => m.mouse == .x10,
            12 => m.cursor_blink,
            25 => self.cursor_visible,
            47, 1047, 1049 => self.alt_active,
            1000 => m.mouse == .normal,
            1002 => m.mouse == .button,
            1003 => m.mouse == .any,
            1004 => m.focus_events,
            1006 => m.mouse_sgr,
            2004 => m.bracketed_paste,
            else => null,
        };
        const b = v orelse return 0;
        return if (b) 1 else 2;
    }

    // ------------------------------------------------------------ SGR

    /// Parse an extended color starting at params[i] (the 38/48/58 itself).
    /// Returns the color (null = invalid) and the index of the last consumed
    /// parameter.
    fn extendedColor(p: CSIParams, i: u8) struct { color: ?u32, last: u8 } {
        if (i + 1 >= p.param_count) return .{ .color = null, .last = i };
        if (p.isSub(i + 1)) {
            // Colon form: 38:5:n or 38:2:[cs]:r:g:b
            var last = i + 1;
            while (last + 1 < p.param_count and p.isSub(last + 1)) last += 1;
            const subs = last - i; // number of sub-params incl. the mode
            switch (p.params[i + 1]) {
                5 => if (subs >= 2) return .{ .color = color.indexed(p.params[i + 2]), .last = last },
                2 => {
                    if (subs >= 5) return .{ .color = color.rgb(p.params[i + 3], p.params[i + 4], p.params[i + 5]), .last = last };
                    if (subs == 4) return .{ .color = color.rgb(p.params[i + 2], p.params[i + 3], p.params[i + 4]), .last = last };
                },
                else => {},
            }
            return .{ .color = null, .last = last };
        }
        switch (p.params[i + 1]) {
            5 => {
                if (i + 2 < p.param_count) return .{ .color = color.indexed(p.params[i + 2]), .last = i + 2 };
                return .{ .color = null, .last = p.param_count - 1 };
            },
            2 => {
                if (i + 4 < p.param_count) return .{ .color = color.rgb(p.params[i + 2], p.params[i + 3], p.params[i + 4]), .last = i + 4 };
                return .{ .color = null, .last = p.param_count - 1 };
            },
            else => return .{ .color = null, .last = i + 1 },
        }
    }

    fn sgr(self: *Terminal, p: CSIParams) void {
        if (p.param_count == 0) {
            self.resetPen();
            return;
        }
        var i: u8 = 0;
        while (i < p.param_count) : (i += 1) {
            const v = p.params[i];
            switch (v) {
                0 => self.resetPen(),
                1 => self.pen.bold = true,
                2 => self.pen.faint = true,
                3 => self.pen.italic = true,
                4 => {
                    // 4:0 = no underline, 4:1..5 = styles
                    if (i + 1 < p.param_count and p.isSub(i + 1)) {
                        const style = p.params[i + 1];
                        self.pen.underline = style != 0;
                        self.pen.underline_style = switch (style) {
                            2 => .double,
                            3 => .curly,
                            4 => .dotted,
                            5 => .dashed,
                            else => .single,
                        };
                        i += 1;
                        while (i + 1 < p.param_count and p.isSub(i + 1)) i += 1;
                    } else {
                        self.pen.underline = true;
                        self.pen.underline_style = .single;
                    }
                },
                5, 6 => self.pen.blink = true,
                7 => self.pen.inverse = true,
                8 => self.pen.hidden = true,
                9 => self.pen.strikethrough = true,
                21 => {
                    self.pen.underline = true;
                    self.pen.underline_style = .double;
                },
                22 => {
                    self.pen.bold = false;
                    self.pen.faint = false;
                },
                23 => self.pen.italic = false,
                24 => self.pen.underline = false,
                25 => self.pen.blink = false,
                27 => self.pen.inverse = false,
                28 => self.pen.hidden = false,
                29 => self.pen.strikethrough = false,
                30...37 => self.pen.fg = color.indexed(v - 30),
                38 => {
                    const r = extendedColor(p, i);
                    if (r.color) |c| self.pen.fg = c;
                    i = r.last;
                },
                39 => self.pen.fg = color.default_fg,
                40...47 => self.pen.bg = color.indexed(v - 40),
                48 => {
                    const r = extendedColor(p, i);
                    if (r.color) |c| self.pen.bg = c;
                    i = r.last;
                },
                49 => self.pen.bg = color.default_bg,
                58 => {
                    const r = extendedColor(p, i);
                    if (r.color) |c| self.pen.underline_color = c;
                    i = r.last;
                },
                59 => self.pen.underline_color = color.none,
                90...97 => self.pen.fg = color.indexed(v - 90 + 8),
                100...107 => self.pen.bg = color.indexed(v - 100 + 8),
                else => {
                    // Skip sub-params of unknown attributes.
                    while (i + 1 < p.param_count and p.isSub(i + 1)) i += 1;
                },
            }
        }
    }

    fn resetPen(self: *Terminal) void {
        const link = self.pen.link; // hyperlinks are not SGR state
        self.pen = .{};
        self.pen.link = link;
    }

    // ------------------------------------------------------------ OSC

    fn oscDispatch(self: *Terminal, data: []const u8) !void {
        const sep = std.mem.indexOfScalar(u8, data, ';') orelse return;
        const cmd = std.fmt.parseInt(u32, data[0..sep], 10) catch return;
        const arg = data[sep + 1 ..];
        switch (cmd) {
            0, 2 => try self.setTitle(arg),
            7 => {
                const v = arg[0..@min(arg.len, MAX_LINK_LEN)];
                const copy = try self.allocator.dupe(u8, v);
                self.allocator.free(self.cwd_uri);
                self.cwd_uri = copy;
            },
            8 => try self.setHyperlink(arg),
            9 => self.pushNotice("Notification", arg),
            133 => self.shellMark(arg),
            777 => self.notifyOsc(arg),
            7799 => self.sshEventOsc(arg),
            52 => try self.clipboardOsc(arg),
            10, 11 => if (std.mem.eql(u8, arg, "?")) {
                const c = if (cmd == 10) self.palette.fg else self.palette.bg;
                const r = (c >> 16) & 0xFF;
                const g = (c >> 8) & 0xFF;
                const b = c & 0xFF;
                self.reply("\x1b]{d};rgb:{x:0>2}{x:0>2}/{x:0>2}{x:0>2}/{x:0>2}{x:0>2}\x1b\\", .{ cmd, r, r, g, g, b, b });
            },
            else => {},
        }
    }

    /// OSC 777 ; notify ; title ; body (urxvt). Other 777 commands are ignored.
    fn notifyOsc(self: *Terminal, arg: []const u8) void {
        var it = std.mem.splitScalar(u8, arg, ';');
        const kind = it.next() orelse return;
        if (!std.mem.eql(u8, kind, "notify")) return;
        const title = it.next() orelse "Notification";
        const body = it.rest();
        self.pushNotice(if (title.len > 0) title else "Notification", body);
    }

    fn pushNotice(self: *Terminal, title: []const u8, body: []const u8) void {
        if (self.notice_count >= self.notices.len) return;
        var n = UserNotice{};
        n.title_len = @intCast(copyPlain(&n.title, title));
        n.body_len = @intCast(copyPlain(&n.body, body));
        self.notices[self.notice_count] = n;
        self.notice_count += 1;
    }

    pub fn takeNotices(self: *Terminal, out: []UserNotice) u8 {
        const n: u8 = @intCast(@min(out.len, self.notice_count));
        @memcpy(out[0..n], self.notices[0..n]);
        self.notice_count = 0;
        return n;
    }

    fn copyPlain(dst: []u8, src: []const u8) usize {
        var n: usize = 0;
        for (src) |ch| {
            if (n == dst.len) break;
            dst[n] = if (ch < 0x20 or ch == 0x7f) ' ' else ch;
            n += 1;
        }
        return n;
    }

    /// OSC 7799 ; <nonce> ; connect|disconnect ; <user@host:port> from the
    /// built-in SSH client (see `ssh_nonce`).
    fn sshEventOsc(self: *Terminal, arg: []const u8) void {
        if (self.ssh_nonce_len == 0) return;
        var it = std.mem.splitScalar(u8, arg, ';');
        const nonce = it.next() orelse return;
        if (!std.crypto.utils.timingSafeEql([64]u8, padNonce(nonce), padNonce(self.ssh_nonce[0..self.ssh_nonce_len])) or nonce.len != self.ssh_nonce_len) return;
        const kind_s = it.next() orelse return;
        const kind: SshEvent.Kind = if (std.mem.eql(u8, kind_s, "connect")) .connect else if (std.mem.eql(u8, kind_s, "disconnect")) .disconnect else return;
        const target = it.rest();
        if (self.ssh_events.items.len >= 16) return;
        var ev = SshEvent{ .kind = kind };
        const n = @min(target.len, ev.target_buf.len);
        @memcpy(ev.target_buf[0..n], target[0..n]);
        ev.target_len = @intCast(n);
        self.ssh_events.append(self.allocator, ev) catch {};
    }

    fn padNonce(s: []const u8) [64]u8 {
        var b = [_]u8{0} ** 64;
        const n = @min(s.len, 64);
        @memcpy(b[0..n], s[0..n]);
        return b;
    }

    pub fn setSshNonce(self: *Terminal, nonce: []const u8) void {
        const n = @min(nonce.len, self.ssh_nonce.len);
        @memcpy(self.ssh_nonce[0..n], nonce[0..n]);
        self.ssh_nonce_len = @intCast(n);
    }

    /// OSC 52 ; Pc ; Pd — Pd is base64 text to store, or "?" to query.
    fn clipboardOsc(self: *Terminal, arg: []const u8) !void {
        const sep = std.mem.indexOfScalar(u8, arg, ';') orelse return;
        const targets = ClipboardTargets.parse(arg[0..sep]);
        const data = arg[sep + 1 ..];
        if (self.clipboard_ops.items.len >= 16) return; // front end not draining
        if (std.mem.eql(u8, data, "?")) {
            try self.clipboard_ops.append(.{ .query = targets });
            return;
        }
        // Accept padded and unpadded base64.
        const trimmed = std.mem.trimRight(u8, data, "=");
        const nopad = std.base64.standard_no_pad.Decoder;
        const size = nopad.calcSizeForSlice(trimmed) catch return;
        const buf = try self.allocator.alloc(u8, size);
        nopad.decode(buf, trimmed) catch {
            self.allocator.free(buf);
            return;
        };
        try self.clipboard_ops.append(.{ .set = .{ .targets = targets, .data = buf } });
    }

    /// Hand pending OSC 52 requests to the caller (who frees `set.data`
    /// with `freeClipboardOp`).
    pub fn takeClipboardOps(self: *Terminal) ![]ClipboardOp {
        return self.clipboard_ops.toOwnedSlice();
    }

    pub fn freeClipboardOps(self: *Terminal, ops: []ClipboardOp) void {
        for (ops) |op| switch (op) {
            .set => |s| self.allocator.free(s.data),
            .query => {},
        };
        self.allocator.free(ops);
    }

    // ------------------------------------------------- shell integration

    /// Position just after the cursor (where the next character goes).
    pub fn cursorMark(self: *const Terminal) shell_integration.Mark {
        const col: u16 = if (self.wrap_pending) self.cols else self.cursor_col;
        return .{ .line = self.screenTop() + self.cursor_row, .col = col, .gen = self.layout_gen };
    }

    fn shellMark(self: *Terminal, arg: []const u8) void {
        if (arg.len == 0 or self.alt_active) return;
        const sh = &self.shell;
        sh.seen = true;
        switch (arg[0]) {
            'A' => {
                if (sh.phase == .running) self.finishCommand(null);
                sh.phase = .prompt;
                sh.input_start = null;
            },
            'B' => {
                sh.phase = .input;
                sh.input_start = self.cursorMark();
            },
            'C' => {
                if (sh.pending) |p| self.allocator.free(p);
                sh.pending = null;
                if (self.validMark(sh.input_start)) |start| {
                    if (self.textBetween(self.allocator, start, self.cursorMark(), true)) |t| {
                        const trimmed = std.mem.trim(u8, t, " \t\r\n");
                        sh.pending = keepSlice(self.allocator, t, trimmed[0..@min(trimmed.len, shell_integration.max_command)]);
                    } else |_| {}
                }
                sh.output_start = self.cursorMark();
                sh.phase = .running;
                sh.started +%= 1;
                if (self.command_start) |cb| if (self.command_start_ctx) |ctx| cb(ctx);
            },
            'D' => {
                if (sh.phase == .running or sh.pending != null) self.finishCommand(shell_integration.parseExit(arg));
                sh.phase = .none;
            },
            else => {},
        }
    }

    fn finishCommand(self: *Terminal, exit_code: ?i32) void {
        const sh = &self.shell;
        const text = sh.pending orelse {
            sh.output_start = null;
            return;
        };
        sh.pending = null;
        var output: []u8 = &.{};
        const span = if (sh.output_start) |start| self.outputSpan(start) else null;
        if (self.validMark(sh.output_start)) |start| {
            if (self.textBetween(self.allocator, start, self.cursorMark(), true)) |t| {
                const trimmed = std.mem.trim(u8, t, " \r\n");
                var tail = trimmed;
                if (tail.len > shell_integration.max_output) {
                    var cut = tail.len - shell_integration.max_output;
                    while (cut < tail.len and (tail[cut] & 0xC0) == 0x80) cut += 1;
                    tail = tail[cut..];
                }
                output = keepSlice(self.allocator, t, tail) orelse &.{};
            } else |_| {}
        }
        sh.output_start = null;
        if (output.len == 0) output = self.allocator.alloc(u8, 0) catch {
            self.allocator.free(text);
            return;
        };
        sh.pushCommand(text, exit_code, output, span);
    }

    /// Absolute lines from an OSC 133 `C` mark up to the cursor (the row
    /// the cursor is on is excluded when the cursor is in column 0, so the
    /// trailing newline is not an extra blank line).
    pub fn outputSpan(self: *const Terminal, start: shell_integration.Mark) ?shell_integration.OutputSpan {
        if (self.validMark(start) == null) return null;
        const end_mark = self.cursorMark();
        var end_line = end_mark.line;
        if (end_mark.col == 0 and end_line > start.line) end_line -= 1;
        if (end_line < start.line) return null;
        return .{ .start = start.line, .end = end_line, .col = start.col, .gen = self.layout_gen };
    }

    pub fn validMark(self: *const Terminal, m: ?shell_integration.Mark) ?shell_integration.Mark {
        const mark = m orelse return null;
        if (mark.gen != self.layout_gen) return null;
        if (mark.line < self.historyTop()) return null;
        return mark;
    }

    /// Text of the cells from `from` up to (not including) `to`. Rows that
    /// soft-wrapped are joined; other row ends become '\n'. With
    /// `trim_lines`, blanks at the end of each row are dropped (the last
    /// row is never trimmed, so typed trailing spaces survive).
    pub fn textBetween(self: *const Terminal, allocator: std.mem.Allocator, from: shell_integration.Mark, to: shell_integration.Mark, trim_lines: bool) ![]u8 {
        var out = std.ArrayList(u8).init(allocator);
        errdefer out.deinit();
        if (to.line < from.line or (to.line == from.line and to.col <= from.col)) return out.toOwnedSlice();
        var line = from.line;
        while (line <= to.line) : (line += 1) {
            const cells = self.lineAt(line) orelse continue;
            const c0: usize = if (line == from.line) @min(from.col, cells.len) else 0;
            const c1: usize = if (line == to.line) @min(to.col, cells.len) else cells.len;
            const seg_start = out.items.len;
            if (c0 < c1) for (cells[c0..c1]) |cell| {
                if (cell.width == 0) continue;
                try appendCodepoint(&out, if (cell.char == 0) ' ' else cell.char);
                for (cell.combining) |m| if (m != 0) try appendCodepoint(&out, m);
            };
            if (line == to.line) break;
            const wrapped = cells.len > 0 and cells[cells.len - 1].soft_wrap;
            if (wrapped) continue;
            if (trim_lines) {
                var end = out.items.len;
                while (end > seg_start and out.items[end - 1] == ' ') end -= 1;
                out.shrinkRetainingCapacity(end);
            }
            try out.append('\n');
        }
        return out.toOwnedSlice();
    }

    fn appendCodepoint(out: *std.ArrayList(u8), cp: u21) !void {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return;
        try out.appendSlice(buf[0..n]);
    }

    /// Whether the rest of the cursor row (and any rows it soft-wraps
    /// into) is blank, i.e. the cursor is at the end of the typed text.
    fn restOfInputBlank(self: *const Terminal) bool {
        var row = self.cursor_row;
        var col: usize = if (self.wrap_pending) self.cols else self.cursor_col;
        while (row < self.rows) : (row += 1) {
            const cells = self.screenRow(row);
            for (cells[@min(col, cells.len)..]) |c| if (c.char != ' ' and c.char != 0) return false;
            if (cells.len == 0 or !cells[cells.len - 1].soft_wrap) return true;
            col = 0;
        }
        return true;
    }

    /// The command line being typed at the prompt, or null when the user
    /// is not at a prompt (a command is running, the alternate screen is
    /// up, or the cursor is not at the end of the input). Uses the OSC 133
    /// marks when the shell sends them, else guesses from the cursor row.
    pub fn currentInput(self: *const Terminal, allocator: std.mem.Allocator) !?[]u8 {
        if (self.alt_active) return null;
        if (!self.restOfInputBlank()) return null;
        const cur = self.cursorMark();
        if (self.shell.seen) {
            if (self.shell.phase != .input) return null;
            if (self.validMark(self.shell.input_start)) |start| {
                const t = try self.textBetween(allocator, start, cur, true);
                if (t.len > shell_integration.max_command or std.mem.indexOfScalar(u8, t, '\n') != null) {
                    allocator.free(t);
                    return null;
                }
                return t;
            }
        }
        const row_text = try self.textBetween(allocator, .{ .line = cur.line, .col = 0, .gen = cur.gen }, cur, false);
        defer allocator.free(row_text);
        const input = shell_integration.heuristicInput(row_text) orelse return null;
        return try allocator.dupe(u8, input);
    }

    /// The last `n` rows up to the cursor row, blank tails trimmed (for
    /// context when the shell sends no command marks).
    pub fn recentText(self: *const Terminal, allocator: std.mem.Allocator, n: u16) ![]u8 {
        const cur = self.cursorMark();
        const first = @max(self.historyTop(), cur.line - @as(i64, n) + 1);
        const t = try self.textBetween(allocator, .{ .line = first, .col = 0, .gen = cur.gen }, .{ .line = cur.line, .col = self.cols, .gen = cur.gen }, true);
        defer allocator.free(t);
        return allocator.dupe(u8, std.mem.trim(u8, t, " \n"));
    }

    /// Copy `part` (a slice of `whole`) into its own allocation and free
    /// `whole`. null if out of memory (`whole` is freed either way).
    fn keepSlice(allocator: std.mem.Allocator, whole: []u8, part: []const u8) ?[]u8 {
        defer allocator.free(whole);
        return allocator.dupe(u8, part) catch null;
    }

    // ------------------------------------------------------------ lines

    /// Absolute number of the screen's first row. Scrollback lines are
    /// numbered below it (oldest retained = `historyTop`).
    pub fn screenTop(self: *const Terminal) i64 {
        return @intCast(self.scrollback.total);
    }

    pub fn historyTop(self: *const Terminal) i64 {
        return self.screenTop() - @as(i64, @intCast(self.scrollback.len()));
    }

    /// Cells of absolute line `line` (scrollback or active screen), or
    /// null when it is out of range. Scrollback rows keep the width they
    /// had when they scrolled off.
    pub fn lineAt(self: *const Terminal, line: i64) ?[]const Cell {
        const top = self.screenTop();
        if (line >= top) {
            const r = line - top;
            if (r >= self.rows) return null;
            return self.screenRow(@intCast(r));
        }
        if (self.alt_active) return null;
        const hist = self.historyTop();
        if (line < hist) return null;
        return self.scrollback.getLine(@intCast(line - hist));
    }

    /// OSC 8 ; params ; URI — an empty URI ends the link.
    fn setHyperlink(self: *Terminal, arg: []const u8) !void {
        const sep = std.mem.indexOfScalar(u8, arg, ';') orelse return;
        const uri = arg[sep + 1 ..];
        if (uri.len == 0 or uri.len > MAX_LINK_LEN) {
            self.pen.link = 0;
            return;
        }
        for (uri) |b| if (b < 0x20 or b == 0x7F) {
            self.pen.link = 0;
            return;
        };
        for (self.links.items, 0..) |existing, idx| {
            if (std.mem.eql(u8, existing, uri)) {
                self.pen.link = @intCast(idx + 1);
                return;
            }
        }
        if (self.links.items.len >= MAX_LINKS) {
            self.pen.link = 0;
            return;
        }
        try self.links.append(try self.allocator.dupe(u8, uri));
        self.pen.link = @intCast(self.links.items.len);
    }

    pub fn linkTarget(self: *const Terminal, link: u16) ?[]const u8 {
        if (link == 0 or link > self.links.items.len) return null;
        return self.links.items[link - 1];
    }

    pub fn setTitle(self: *Terminal, title: []const u8) !void {
        const t = title[0..@min(title.len, MAX_TITLE_LEN)];
        // Keep only valid UTF-8 and no control characters.
        var out = std.ArrayList(u8).init(self.allocator);
        defer out.deinit();
        var it = std.unicode.Utf8View.init(t) catch {
            for (t) |b| try out.append(if (b >= 0x20 and b < 0x7F) b else '?');
            return self.replaceTitle(try out.toOwnedSlice());
        };
        var cps = it.iterator();
        while (cps.nextCodepointSlice()) |s| {
            if (s.len == 1 and (s[0] < 0x20 or s[0] == 0x7F)) continue;
            try out.appendSlice(s);
        }
        try self.replaceTitle(try out.toOwnedSlice());
    }

    fn replaceTitle(self: *Terminal, owned: []u8) !void {
        self.allocator.free(self.title);
        self.title = owned;
        self.title_changed = true;
    }

    // ------------------------------------------------------------ text

    /// The grid as UTF-8 text, one line per row. Wide-char spacers are
    /// skipped (the wide glyph already covers two columns).
    pub fn visibleText(self: *const Terminal, allocator: std.mem.Allocator) ![]u8 {
        var list = std.ArrayList(u8).init(allocator);
        errdefer list.deinit();
        var row: u16 = 0;
        while (row < self.rows) : (row += 1) {
            try appendRowText(self.buffer[self.cellIndex(row, 0)..][0..self.cols], list.writer());
            if (row + 1 < self.rows) try list.append('\n');
        }
        return list.toOwnedSlice();
    }
};

/// Write a row of cells as UTF-8, skipping wide-char spacers.
pub fn appendRowText(cells: []const Cell, writer: anytype) !void {
    for (cells) |cell| {
        if (cell.isSpacer()) continue;
        try cell.writeUtf8(writer);
    }
}

test {
    _ = @import("vt_test.zig");
    _ = @import("shell_integration_test.zig");
    _ = shell_integration;
    _ = pty_mod;
}

test "OSC 7799 SSH reports need the nonce; OSC 133 C counts starts; BEL counts" {
    var term = try Terminal.initBuffer(std.testing.allocator, 4, 20, 10);
    defer term.deinit();
    try term.processOutput("\x1b]7799;abc;connect;me@host:22\x07");
    try std.testing.expectEqual(@as(usize, 0), term.ssh_events.items.len); // no nonce set
    term.setSshNonce("secret123");
    try term.processOutput("\x1b]7799;guess;connect;evil\x07\x1b]7799;secret12;connect;evil\x07");
    try std.testing.expectEqual(@as(usize, 0), term.ssh_events.items.len);
    try term.processOutput("\x1b]7799;secret123;connect;me@host:22\x07\x1b]7799;secret123;disconnect;me@host:22\x1b\\");
    try std.testing.expectEqual(@as(usize, 2), term.ssh_events.items.len);
    try std.testing.expectEqualStrings("me@host:22", term.ssh_events.items[0].target());
    try std.testing.expectEqual(SshEvent.Kind.disconnect, term.ssh_events.items[1].kind);
    try term.processOutput("\x1b]133;A\x07$ \x1b]133;B\x07ls\r\n\x1b]133;C\x07\x07out\r\n\x1b]133;D;0\x07");
    try std.testing.expectEqual(@as(u64, 1), term.shell.started);
    try std.testing.expectEqual(@as(u64, 1), term.shell.finished);
    try std.testing.expectEqual(@as(u32, 1), term.bell_count);
}

// ------------------------------------------------------------ reflow tests

/// Deterministic mixed history: ASCII of every length (short, exact-width,
/// long soft-wrapped), CJK and emoji (wide chars that leave pad cells at a
/// wrap), combining marks, colours, styled trailing blanks, tabs and blank
/// lines; then a prompt with the cursor mid-screen.
fn reflowTestOutput(alloc: std.mem.Allocator, lines: usize) ![]u8 {
    var out = std.ArrayList(u8).init(alloc);
    errdefer out.deinit();
    const w = out.writer();
    var rng = std.Random.DefaultPrng.init(0x5eed);
    const r = rng.random();
    for (0..lines) |i| {
        switch (i % 9) {
            0 => {}, // blank line
            1, 2 => {
                const n = r.uintLessThan(usize, 260);
                for (0..n) |k| try w.writeByte(@intCast('!' + (k + i) % 90));
            },
            3 => {
                const n = r.uintLessThan(usize, 90);
                for (0..n) |k| try w.writeAll(if ((k + i) % 3 == 0) "日" else if ((k + i) % 3 == 1) "a" else "語");
            },
            4 => try w.print("\x1b[3{d}mcolour {d}\x1b[0m e\u{301}\u{301} \t tab \x1b[44m    \x1b[0m", .{ i % 8, i }),
            5 => {
                const n = r.uintLessThan(usize, 40);
                for (0..n) |_| try w.writeAll("😀x中");
            },
            6 => try w.writeAll("x" ** 120), // exactly the old width
            7 => try w.writeAll("y" ** 119 ++ "中"), // wide char at the edge
            else => try w.print("{d:>8} The quick brown fox jumps over the lazy dog", .{i}),
        }
        try w.writeAll("\r\n");
    }
    try w.writeAll("\x1b[4mprompt\x1b[0m$ some typed command that is fairly long " ++ "z" ** 70);
    try w.writeAll("\x1b[3A\x1b[5D"); // cursor up into earlier text
    return out.toOwnedSlice();
}

fn expectSameTerm(a: *const Terminal, b: *const Terminal) !void {
    const t = std.testing;
    try t.expectEqual(b.rows, a.rows);
    try t.expectEqual(b.cols, a.cols);
    try t.expectEqual(b.cursor_row, a.cursor_row);
    try t.expectEqual(b.cursor_col, a.cursor_col);
    try t.expectEqual(b.scrollback.len(), a.scrollback.len());
    try t.expectEqual(b.scrollback.total, a.scrollback.total);
    for (0..b.scrollback.len()) |i| {
        const x = a.scrollback.getLine(i).?;
        const y = b.scrollback.getLine(i).?;
        if (x.len != y.len) std.debug.print("history line {d}: len {d} vs {d}\n", .{ i, x.len, y.len });
        try t.expectEqual(y.len, x.len);
        for (x, y) |cx, cy| try t.expect(std.meta.eql(cx, cy));
    }
    for (0..b.rows) |r| {
        for (a.screenRow(@intCast(r)), b.screenRow(@intCast(r))) |cx, cy| try t.expect(std.meta.eql(cx, cy));
    }
}

fn reflowTestPair(rows: u16, cols: u16, max_lines: usize, lines: usize) ![2]Terminal {
    const alloc = std.testing.allocator;
    const data = try reflowTestOutput(alloc, lines);
    defer alloc.free(data);
    var a = try Terminal.initBuffer(alloc, rows, cols, max_lines);
    errdefer a.deinit();
    var b = try Terminal.initBuffer(alloc, rows, cols, max_lines);
    errdefer b.deinit();
    try a.processOutput(data);
    try b.processOutput(data);
    return .{ a, b };
}

test "optimised reflow matches the original algorithm byte-for-byte" {
    for ([_]usize{ 10_000, 300 }) |max_lines| {
        var p = try reflowTestPair(30, 120, max_lines, 3000);
        defer p[0].deinit();
        defer p[1].deinit();
        try std.testing.expect(p[0].scrollback.len() > 200);
        for ([_][2]u16{ .{ 30, 80 }, .{ 30, 120 }, .{ 40, 33 }, .{ 12, 7 }, .{ 12, 2 }, .{ 12, 1 }, .{ 50, 200 }, .{ 30, 120 } }) |sz| {
            try p[0].resize(sz[0], sz[1]);
            try p[1].resizeImpl(sz[0], sz[1], .legacy);
            try expectSameTerm(&p[0], &p[1]);
        }
    }
}

test "live resize: visible rows match a full reflow; finishReflow matches one resize" {
    for ([_]usize{ 10_000, 400 }) |max_lines| {
        for ([_][]const [2]u16{
            &.{ .{ 30, 119 }, .{ 31, 110 }, .{ 29, 97 }, .{ 30, 80 } }, // narrowing drag
            &.{ .{ 30, 90 }, .{ 30, 150 }, .{ 28, 133 } }, // back and forth
            &.{ .{ 30, 121 }, .{ 30, 160 }, .{ 40, 200 } }, // widening drag
        }) |steps| {
            var p = try reflowTestPair(30, 120, max_lines, 3000);
            defer p[0].deinit();
            defer p[1].deinit();
            for (steps) |sz| try p[0].resizeLive(sz[0], sz[1]);
            try std.testing.expect(p[0].reflowPending());
            const last = steps[steps.len - 1];
            try p[1].resizeImpl(last[0], last[1], .legacy);
            // Mid-burst: the screen, cursor and the re-wrapped newest history
            // already match a full reflow.
            try std.testing.expectEqual(p[1].cursor_row, p[0].cursor_row);
            try std.testing.expectEqual(p[1].cursor_col, p[0].cursor_col);
            for (0..p[1].rows) |r| {
                for (p[0].screenRow(@intCast(r)), p[1].screenRow(@intCast(r))) |x, y| try std.testing.expect(std.meta.eql(x, y));
            }
            const ta = p[0].scrollback.len() - p[0].live.?.head_len;
            try std.testing.expect(ta > 50 and ta < p[0].scrollback.len());
            for (0..ta) |k| {
                const x = p[0].scrollback.getLine(p[0].scrollback.len() - 1 - k).?;
                const y = p[1].scrollback.getLine(p[1].scrollback.len() - 1 - k).?;
                try std.testing.expectEqual(y.len, x.len);
                for (x, y) |cx, cy| try std.testing.expect(std.meta.eql(cx, cy));
            }
            // Deferred full pass: identical to one resize with the old code.
            try p[0].finishReflow();
            try std.testing.expect(!p[0].reflowPending());
            try expectSameTerm(&p[0], &p[1]);
        }
    }
}

test "live resize with the alternate screen active" {
    var p = try reflowTestPair(30, 120, 10_000, 1000);
    defer p[0].deinit();
    defer p[1].deinit();
    for (&p) |*t| try t.processOutput("\x1b[?1049h\x1b[Hfull screen app");
    try p[0].resizeLive(30, 100);
    try p[0].resizeLive(25, 81);
    try p[0].finishReflow();
    try p[1].resizeImpl(25, 81, .legacy);
    try expectSameTerm(&p[0], &p[1]);
    for (&p) |*t| try t.processOutput("\x1b[?1049l");
    try expectSameTerm(&p[0], &p[1]);
}

test "live resize: output between steps is kept; scrolling output commits first" {
    // Prompt redraw (no scroll) between steps: kept, still consistent.
    {
        var p = try reflowTestPair(30, 120, 10_000, 2000);
        defer p[0].deinit();
        defer p[1].deinit();
        try p[0].resizeLive(30, 90);
        try p[1].resizeImpl(30, 90, .legacy);
        for (&p) |*t| try t.processOutput("\r\x1b[K\x1b[32mredrawn prompt\x1b[0m$ ");
        try p[0].resizeLive(30, 70);
        try p[0].finishReflow();
        try p[1].resizeImpl(30, 70, .legacy);
        try expectSameTerm(&p[0], &p[1]);
    }
    // Output that pushes lines into history finishes the reflow first.
    {
        var p = try reflowTestPair(30, 120, 10_000, 2000);
        defer p[0].deinit();
        defer p[1].deinit();
        try p[0].resizeLive(30, 77);
        try p[1].resizeImpl(30, 77, .legacy);
        for (&p) |*t| try t.processOutput("\r\n" ** 40 ++ "after");
        try std.testing.expect(!p[0].reflowPending());
        try expectSameTerm(&p[0], &p[1]);
    }
    // ED 3 (clear scrollback) mid-burst; a plain resize mid-burst.
    {
        var p = try reflowTestPair(30, 120, 10_000, 2000);
        defer p[0].deinit();
        defer p[1].deinit();
        try p[0].resizeLive(30, 100);
        try p[0].processOutput("\x1b[3J");
        try std.testing.expectEqual(@as(usize, 0), p[0].scrollback.len());
        try p[0].resizeLive(30, 90);
        try p[0].resize(20, 60);
        try std.testing.expect(!p[0].reflowPending());
    }
}

// ------------------------------------------------------------ lazy row clearing

fn lazyFuzzOutput(alloc: std.mem.Allocator, seed: u64, ops: usize) ![]u8 {
    var out = std.ArrayList(u8).init(alloc);
    errdefer out.deinit();
    const w = out.writer();
    var rng = std.Random.DefaultPrng.init(seed);
    const r = rng.random();
    for (0..ops) |_| {
        switch (r.uintLessThan(u8, 40)) {
            0...9 => {
                const n = r.uintLessThan(usize, 40);
                for (0..n) |k| try w.writeByte(@intCast('a' + (k % 26)));
            },
            10, 11 => try w.writeAll("\r\n"),
            12 => try w.writeAll("\n"),
            13 => try w.writeAll(switch (r.uintLessThan(u8, 5)) {
                0 => "日本",
                1 => "😀",
                2 => "e\u{301}",
                3 => "\u{1F1FA}\u{1F1F8}",
                else => "👩\u{200D}💻",
            }),
            14 => try w.print("\x1b[{d};{d}H", .{ r.uintLessThan(u8, 14) + 1, r.uintLessThan(u8, 34) + 1 }),
            15 => try w.print("\x1b[{d}G", .{r.uintLessThan(u8, 34) + 1}),
            16 => try w.print("\x1b[{d}`", .{r.uintLessThan(u8, 34) + 1}),
            17 => try w.print("\x1b[{d}C", .{r.uintLessThan(u8, 10)}),
            18 => try w.writeAll("\t"),
            19 => try w.print("\x1b[{d}K", .{r.uintLessThan(u8, 3)}),
            20 => try w.print("\x1b[{d}J", .{r.uintLessThan(u8, 4)}),
            21 => try w.print("\x1b[{d}@", .{r.uintLessThan(u8, 6)}),
            22 => try w.print("\x1b[{d}P", .{r.uintLessThan(u8, 6)}),
            23 => try w.print("\x1b[{d}X", .{r.uintLessThan(u8, 6)}),
            24 => try w.print("\x1b[{d}L", .{r.uintLessThan(u8, 4)}),
            25 => try w.print("\x1b[{d}M", .{r.uintLessThan(u8, 4)}),
            26 => try w.print("\x1b[{d}S", .{r.uintLessThan(u8, 4)}),
            27 => try w.print("\x1b[{d}T", .{r.uintLessThan(u8, 4)}),
            28 => {
                const top = r.uintLessThan(u8, 6) + 1;
                try w.print("\x1b[{d};{d}r", .{ top, top + r.uintLessThan(u8, 8) });
            },
            29 => try w.writeAll("\x1b[r"),
            30 => try w.print("\x1b[4{d}m", .{r.uintLessThan(u8, 8)}), // background colour: BCE
            31 => try w.writeAll("\x1b[0m"),
            32 => try w.writeAll(if (r.boolean()) "\x1b[?1049h" else "\x1b[?1049l"),
            33 => try w.writeAll(if (r.boolean()) "\x1b[4h" else "\x1b[4l"), // insert mode
            34 => try w.writeAll(if (r.boolean()) "\x1b[?7l" else "\x1b[?7h"), // autowrap
            35 => try w.writeAll(if (r.boolean()) "\x1b[?69h\x1b[5;25s" else "\x1b[?69l"), // left/right margins
            36 => try w.writeAll(if (r.uintLessThan(u8, 8) == 0) "\x1b#8" else "\x1b[1;31;4mX\x1b[24m "),
            37 => try w.writeAll(if (r.uintLessThan(u8, 10) == 0) "\x1bc" else "\x1bM"), // RIS (rare) / reverse index
            38 => try w.writeAll("\x1b]8;;http://x\x1b\\link\x1b]8;;\x1b\\"),
            else => try w.writeAll("\x1b[2J\x1b[H"),
        }
    }
    return out.toOwnedSlice();
}

fn expectSameScreenAndHistory(a: *const Terminal, b: *const Terminal) !void {
    const t = std.testing;
    try t.expectEqual(b.rows, a.rows);
    try t.expectEqual(b.cols, a.cols);
    try t.expectEqual(b.cursor_row, a.cursor_row);
    try t.expectEqual(b.cursor_col, a.cursor_col);
    try t.expectEqual(b.alt_active, a.alt_active);
    for ([_][2][]const Cell{ .{ a.primary, b.primary }, .{ a.alt, b.alt } }) |pair| {
        // Compare in screen order (maps are identical: same operations).
        for (pair[0], pair[1]) |x, y| try t.expect(std.meta.eql(x, y));
    }
    try t.expectEqual(b.scrollback.len(), a.scrollback.len());
    try t.expectEqual(b.scrollback.total, a.scrollback.total);
    for (0..b.scrollback.len()) |i| {
        const x = a.scrollback.getLine(i).?;
        const y = b.scrollback.getLine(i).?;
        try t.expectEqual(y.len, x.len);
        for (x, y) |cx, cy| try t.expect(std.meta.eql(cx, cy));
    }
}

test "lazy row clearing matches eager clearing (fuzz: erase/BCE, jumps, wide chars, regions, margins, alt screen, IL/DL/ICH/DCH, resize)" {
    const alloc = std.testing.allocator;
    for (0..12) |seed| {
        var lazy = try Terminal.initBuffer(alloc, 14, 34, 200);
        defer lazy.deinit();
        var eager = try Terminal.initBuffer(alloc, 14, 34, 200);
        defer eager.deinit();
        eager.lazy_clear = false;
        @memset(eager.hi_primary, eager.cols);
        @memset(eager.hi_alt, eager.cols);
        for (0..40) |round| {
            const data = try lazyFuzzOutput(alloc, seed * 1000 + round, 60);
            defer alloc.free(data);
            try lazy.processOutput(data);
            try eager.processOutput(data);
            try std.testing.expect(lazy.extentsHold());
            try expectSameScreenAndHistory(&lazy, &eager);
            if (round % 13 == 12) {
                // Resize (reflow) both, alternating live and full.
                const c: u16 = if (lazy.cols == 34) 21 else 34;
                if (round % 2 == 0) {
                    try lazy.resizeLive(14, c);
                    try eager.resizeLive(14, c);
                    try lazy.finishReflow();
                    try eager.finishReflow();
                } else {
                    try lazy.resize(14, c);
                    try eager.resize(14, c);
                }
                try std.testing.expect(lazy.extentsHold());
                try expectSameScreenAndHistory(&lazy, &eager);
            }
        }
    }
}

test "lazy row clearing: yes-style flood clears and pushes only used cells" {
    var term = try Terminal.initBuffer(std.testing.allocator, 5, 40, 100);
    defer term.deinit();
    try term.processOutput("\x1b[44m" ++ "b" ** 40 ++ "\x1b[0m\r\n"); // full-width coloured row
    for (0..20) |_| try term.processOutput("y\r\n");
    try std.testing.expect(term.extentsHold());
    // Every visible row but the last holds just "y"; extents reflect that.
    for (0..4) |r| {
        try std.testing.expectEqual(@as(u21, 'y'), term.rawRow(@intCast(r))[0].char);
        try std.testing.expect(term.hiRef(@intCast(r)).* <= 1);
    }
    try std.testing.expectEqual(@as(usize, 1), term.scrollback.getLine(term.scrollback.len() - 1).?.len);
    // BCE: a scroll with a coloured background fills the whole new row.
    try term.processOutput("\x1b[41m\n\x1b[0m");
    for (term.rawRow(4)) |c| try std.testing.expectEqual(color.indexed(1), c.bg_color);
    try std.testing.expect(term.extentsHold());
    // EL with the default background after a jump keeps earlier text.
    try term.processOutput("\x1b[1;1Habcdef\x1b[1;3H\x1b[K");
    try std.testing.expectEqual(@as(u21, 'b'), term.rawRow(0)[1].char);
    try std.testing.expectEqual(@as(u21, ' '), term.rawRow(0)[2].char);
    try std.testing.expect(term.extentsHold());
    // A combining mark on a blank cell reached by a cursor jump.
    try term.processOutput("\x1b[2;30H\u{301}");
    try std.testing.expect(term.extentsHold());
}
