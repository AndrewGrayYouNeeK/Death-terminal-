//! PTY reading and VT parsing off the GUI thread.
//!
//! Every pane gets a `Reader` thread that waits on its PTY, reads, and
//! parses into the pane's `Terminal`. All terminals of a window share one
//! `Lock`: the GUI thread holds it while it handles events, input, resize
//! and composes the frame. It releases the lock before it rasterises and
//! presents, and while it sleeps. A reader holds the lock only to parse,
//! and only for a bounded slice: `slice_bytes` at a time. It gives the
//! lock up after `hold_ns`, or at once when the GUI asks for it
//! (`Lock.gui_wants`), so a flood can't starve input or frames.
//!
//! The GUI is woken through `Lock.wake` (a pipe on POSIX, a socket pair on
//! Windows, polled with everything else; Cocoa's waiter thread polls it
//! too). A reader signals only when a pane goes from "nothing new" to
//! "output pending", so the GUI wakes at most once per batch it hasn't
//! looked at. With no output, readers block in poll() and nothing wakes.

const std = @import("std");
const io = @import("../platform/io.zig");
const terminal = @import("../terminal/terminal.zig");

const Terminal = terminal.Terminal;
const Futex = std.Thread.Futex;
const Atomic = std.atomic.Value;

/// Longest a reader keeps the lock in one go.
pub const hold_ns: u64 = 2 * std.time.ns_per_ms;
/// Bytes parsed between checks for a waiting GUI.
pub const slice_bytes: usize = 16 * 1024;
const read_size: usize = 64 * 1024;
/// Waits on the futexes are bounded so a missed wake can only delay.
const wait_ns: u64 = 50 * std.time.ns_per_ms;

/// The terminals' lock, shared by the GUI thread and every reader.
pub const Lock = struct {
    mutex: std.Thread.Mutex = .{},
    /// 1 while the GUI waits for or holds the lock: readers stay away.
    gui_wants: Atomic(u32) = Atomic(u32).init(0),
    /// Bumped on every reader unlock (readers wait on it, never block in
    /// `mutex.lock`, so the GUI can join a reader while holding the lock).
    released: Atomic(u32) = Atomic(u32).init(0),
    gui_held: bool = false,
    /// Readers sleeping on `gui_wants` or `released`. Wakes are skipped
    /// when it is 0, so an idle GUI wake-up costs no futex calls.
    waiters: Atomic(u32) = Atomic(u32).init(0),
    /// Most bytes a reader parses in one hold (`read_budget_kb`), on top
    /// of the `hold_ns` time cap.
    budget: Atomic(usize) = Atomic(usize).init(1024 * 1024),
    /// Readers → GUI: some pane has output pending or exited.
    wake: io.Wake,

    pub fn init() !Lock {
        return .{ .wake = try io.Wake.init() };
    }

    pub fn deinit(self: *Lock) void {
        self.wake.deinit();
    }

    /// GUI thread: take the lock (readers yield within one slice).
    pub fn lockGui(self: *Lock) void {
        if (self.gui_held) return;
        self.gui_wants.store(1, .seq_cst);
        self.mutex.lock();
        self.gui_held = true;
    }

    pub fn unlockGui(self: *Lock) void {
        if (!self.gui_held) return;
        self.gui_held = false;
        self.gui_wants.store(0, .seq_cst);
        self.mutex.unlock();
        if (self.waiters.load(.seq_cst) != 0) Futex.wake(&self.gui_wants, std.math.maxInt(u32));
        self.bumpReleased();
    }

    pub fn heldByGui(self: *const Lock) bool {
        return self.gui_held;
    }

    fn bumpReleased(self: *Lock) void {
        _ = self.released.fetchAdd(1, .seq_cst);
        if (self.waiters.load(.seq_cst) != 0) Futex.wake(&self.released, 1);
    }

    /// Sleep while `*word == expect`. Registering in `waiters` before the
    /// futex re-checks the value means a waker that saw `waiters == 0`
    /// changed the word first, so the wait returns at once.
    fn sleep(self: *Lock, word: *const Atomic(u32), expect: u32) void {
        _ = self.waiters.fetchAdd(1, .seq_cst);
        Futex.timedWait(word, expect, wait_ns) catch {};
        _ = self.waiters.fetchSub(1, .seq_cst);
    }

    /// Reader: take the lock unless `stop` is set (then false).
    fn lockReader(self: *Lock, stop: *const Atomic(bool)) bool {
        while (true) {
            if (stop.load(.acquire)) return false;
            if (self.gui_wants.load(.seq_cst) != 0) {
                self.sleep(&self.gui_wants, 1);
                continue;
            }
            const seen = self.released.load(.seq_cst);
            if (self.mutex.tryLock()) {
                if (self.gui_wants.load(.seq_cst) == 0) return true;
                // The GUI arrived meanwhile: it goes first.
                self.unlockReader();
                continue;
            }
            self.sleep(&self.released, seen);
        }
    }

    fn unlockReader(self: *Lock) void {
        self.mutex.unlock();
        self.bumpReleased();
    }
};

pub const Reader = struct {
    allocator: std.mem.Allocator,
    lock: *Lock,
    term: *Terminal,
    fd: io.Fd,
    thread: ?std.Thread = null,
    stop_wake: io.Wake,
    stop: Atomic(bool) = Atomic(bool).init(false),
    buf: []u8,

    /// Output was parsed since the GUI last called `takePending`.
    pending: Atomic(bool) = Atomic(bool).init(false),
    /// The PTY reached end of file (the shell exited) or failed.
    exited: Atomic(bool) = Atomic(bool).init(false),
    /// Read and drop output instead of parsing it (a pane showing a
    /// joined share session drains its local shell).
    discard: Atomic(bool) = Atomic(bool).init(false),
    /// Counters for DT_PERF_STATS (bytes parsed, lock holds).
    bytes: Atomic(u64) = Atomic(u64).init(0),
    batches: Atomic(u64) = Atomic(u64).init(0),

    /// Start reading `term`'s PTY. The fd must be non-blocking.
    pub fn start(allocator: std.mem.Allocator, lock: *Lock, term: *Terminal) !*Reader {
        return startFd(allocator, lock, term, term.getPtyFd() orelse return error.NoPty);
    }

    /// Start parsing what arrives on `fd` (non-blocking) into `term`.
    pub fn startFd(allocator: std.mem.Allocator, lock: *Lock, term: *Terminal, fd: io.Fd) !*Reader {
        const r = try allocator.create(Reader);
        errdefer allocator.destroy(r);
        const buf = try allocator.alloc(u8, read_size);
        errdefer allocator.free(buf);
        var sw = try io.Wake.init();
        errdefer sw.deinit();
        r.* = .{ .allocator = allocator, .lock = lock, .term = term, .fd = fd, .stop_wake = sw, .buf = buf };
        r.thread = try std.Thread.spawn(.{}, run, .{r});
        return r;
    }

    /// Stop the thread and free the reader. Safe with or without the GUI
    /// holding the lock (the reader never blocks on the mutex itself).
    pub fn destroy(self: *Reader) void {
        self.stop.store(true, .release);
        self.stop_wake.signal();
        Futex.wake(&self.lock.gui_wants, std.math.maxInt(u32));
        Futex.wake(&self.lock.released, std.math.maxInt(u32));
        if (self.thread) |th| th.join();
        self.stop_wake.deinit();
        self.allocator.free(self.buf);
        self.allocator.destroy(self);
    }

    /// GUI, with the lock held: true once per batch of new output.
    pub fn takePending(self: *Reader) bool {
        return self.pending.swap(false, .acq_rel);
    }

    fn notify(self: *Reader) void {
        if (!self.pending.swap(true, .acq_rel)) self.lock.wake.signal();
    }

    fn run(self: *Reader) void {
        while (!self.stop.load(.acquire)) {
            var fds = [_]io.PollFd{ io.pollFd(self.fd, io.POLL.IN), io.pollFd(self.stop_wake.fd(), io.POLL.IN) };
            _ = io.poll(&fds, -1);
            if (self.stop.load(.acquire)) break;
            if (fds[1].revents != 0) self.stop_wake.drain();
            if (fds[0].revents == 0) continue;
            if (!self.service()) break;
        }
    }

    /// Read what the PTY has and parse it in bounded lock holds. False
    /// when the reader should end (exit, error or stop).
    fn service(self: *Reader) bool {
        var n = self.readSome() orelse return self.finish();
        if (n == 0) return true; // spurious wake-up
        if (self.discard.load(.acquire)) {
            while ((self.readSome() orelse return self.finish()) > 0) {}
            return true;
        }
        var off: usize = 0;
        while (true) {
            if (!self.lock.lockReader(&self.stop)) return false;
            const t0 = std.time.nanoTimestamp();
            var parsed: usize = 0;
            var eof = false;
            hold: while (true) {
                // Parse the buffer in slices, yielding to a waiting GUI.
                while (off < n) {
                    const end = @min(n, off + slice_bytes);
                    self.term.processOutput(self.buf[off..end]) catch |err| {
                        std.debug.print("pty reader: parse failed: {s}\n", .{@errorName(err)});
                    };
                    parsed += end - off;
                    off = end;
                    if (off < n and self.mustYield(t0, parsed)) break :hold;
                }
                if (self.mustYield(t0, parsed)) break :hold;
                // Buffer done and time left: read more without unlocking.
                const more = self.readSome() orelse {
                    eof = true;
                    break :hold;
                };
                if (more == 0) break :hold;
                n = more;
                off = 0;
            }
            self.lock.unlockReader();
            if (parsed > 0) {
                _ = self.bytes.fetchAdd(parsed, .monotonic);
                _ = self.batches.fetchAdd(1, .monotonic);
                self.notify();
            }
            if (eof) return self.finish();
            if (off >= n) {
                // All read data is parsed: read the next buffer outside the lock.
                n = self.readSome() orelse return self.finish();
                if (n == 0) return true;
                off = 0;
            }
        }
    }

    fn mustYield(self: *Reader, t0: i128, parsed: usize) bool {
        if (self.lock.gui_wants.load(.monotonic) != 0) return true;
        if (self.stop.load(.monotonic)) return true;
        if (parsed >= self.lock.budget.load(.monotonic)) return true;
        return std.time.nanoTimestamp() - t0 >= hold_ns;
    }

    /// Bytes read into `buf` (0 = nothing right now), null at end of file
    /// or on a read error.
    fn readSome(self: *Reader) ?usize {
        const n = io.read(self.fd, self.buf) catch |err| switch (err) {
            error.WouldBlock => return 0,
            // Linux reports EIO on the master once the shell exits.
            else => return null,
        };
        if (n == 0) return null;
        return n;
    }

    fn finish(self: *Reader) bool {
        self.exited.store(true, .release);
        self.pending.store(true, .release);
        self.lock.wake.signal();
        return false;
    }
};

// ------------------------------------------------------------------ tests

const builtin = @import("builtin");
const posix = std.posix;
const t = std.testing;

/// Output with long and short lines, colours, cursor moves and erases.
fn floodData(a: std.mem.Allocator, lines: usize) ![]u8 {
    var out = std.ArrayList(u8).init(a);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < lines) : (i += 1) {
        switch (i % 5) {
            0 => try out.writer().print("line {d:0>7} \x1b[31mred\x1b[0m and some plain text to wrap around the edge of the screen\r\n", .{i}),
            1 => try out.writer().print("\x1b[1;44mbold {d}\x1b[0m\x1b[K\r\n", .{i}),
            2 => try out.writer().print("{d}\x1b[5D\x1b[2Cx\r\n", .{i}),
            3 => try out.writer().print("\xe6\x97\xa5\xe6\x9c\xac {d} \xf0\x9f\x98\x80\r\n", .{i}),
            else => try out.writer().print("y\r\n", .{}),
        }
    }
    return out.toOwnedSlice();
}

fn screenText(term: *const Terminal, buf: *std.ArrayList(u8)) !void {
    buf.clearRetainingCapacity();
    var r: u16 = 0;
    while (r < term.rows) : (r += 1) {
        for (term.screenRow(r)) |c| try buf.writer().print("{u}", .{if (c.char == 0) ' ' else c.char});
        try buf.append('\n');
    }
}

const Writer = struct {
    fn run(fd: posix.fd_t, data: []const u8) void {
        var off: usize = 0;
        while (off < data.len) {
            // Uneven chunks, like a real program's writes.
            const want = @min(data.len - off, 1 + (off * 7919) % 9000);
            const n = posix.write(fd, data[off..][0..want]) catch |err| switch (err) {
                error.WouldBlock => {
                    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
                    _ = posix.poll(&fds, 100) catch {};
                    continue;
                },
                else => return,
            };
            off += n;
        }
        posix.close(fd);
    }
};

test "reader parses a flood while the GUI snapshots: same screen as a serial parse, GUI never starved" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = t.allocator;
    const data = try floodData(a, 60_000);
    defer a.free(data);

    var expect = try Terminal.initBuffer(a, 24, 80, 1000);
    defer expect.deinit();
    try expect.processOutput(data);

    var term = try Terminal.initBuffer(a, 24, 80, 1000);
    defer term.deinit();
    var lock = try Lock.init();
    defer lock.deinit();
    const p = try posix.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer posix.close(p[0]);
    const reader = try Reader.startFd(a, &lock, &term, p[0]);
    defer reader.destroy();
    const wt = try std.Thread.spawn(.{}, Writer.run, .{ p[1], data });
    defer wt.join();

    var snap = std.ArrayList(u8).init(a);
    defer snap.deinit();
    var snapshots: usize = 0;
    var worst_wait: u64 = 0;
    var wakes: usize = 0;
    const deadline = std.time.milliTimestamp() + 60_000;
    while (!reader.exited.load(.acquire)) {
        try t.expect(std.time.milliTimestamp() < deadline);
        // Sleep like the GUI does: on the wake fd, with a frame timeout.
        var fds = [_]io.PollFd{io.pollFd(lock.wake.fd(), io.POLL.IN)};
        if (io.poll(&fds, 8) > 0) {
            lock.wake.drain();
            wakes += 1;
        }
        const t0 = std.time.nanoTimestamp();
        lock.lockGui();
        worst_wait = @max(worst_wait, @as(u64, @intCast(std.time.nanoTimestamp() - t0)));
        // Snapshot the screen and check the state is consistent.
        try t.expect(term.cursor_row < term.rows);
        try t.expect(term.cursor_col <= term.cols);
        try screenText(&term, &snap);
        snapshots += 1;
        _ = reader.takePending();
        lock.unlockGui();
    }
    // Final state: identical to parsing everything in one go.
    var want = std.ArrayList(u8).init(a);
    defer want.deinit();
    lock.lockGui();
    try screenText(&term, &snap);
    lock.unlockGui();
    try screenText(&expect, &want);
    try t.expectEqualStrings(want.items, snap.items);
    try t.expectEqual(@as(u64, data.len), reader.bytes.load(.acquire));
    try t.expect(snapshots > 3);
    try t.expect(wakes > 0);
    // A reader gives the lock up within one slice when the GUI asks.
    // Generous bound for loaded CI machines.
    try t.expect(worst_wait < 100 * std.time.ns_per_ms);
    std.debug.print("reader stress: {d} KiB, {d} snapshots, {d} wakes, worst GUI lock wait {d:.2} ms\n", .{ data.len / 1024, snapshots, wakes, @as(f64, @floatFromInt(worst_wait)) / 1e6 });
}

test "reader stops promptly while the GUI holds the lock, and on an idle fd" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = t.allocator;
    var term = try Terminal.initBuffer(a, 5, 20, 10);
    defer term.deinit();
    var lock = try Lock.init();
    defer lock.deinit();
    const p = try posix.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer posix.close(p[0]);
    defer posix.close(p[1]);
    // Idle: the thread sits in poll().
    const idle = try Reader.startFd(a, &lock, &term, p[0]);
    std.time.sleep(5 * std.time.ns_per_ms);
    idle.destroy();
    // Busy and blocked: output waiting, GUI holding the lock.
    const busy = try Reader.startFd(a, &lock, &term, p[0]);
    lock.lockGui();
    _ = try posix.write(p[1], "hello\r\n");
    std.time.sleep(5 * std.time.ns_per_ms);
    const t0 = std.time.milliTimestamp();
    busy.destroy();
    try t.expect(std.time.milliTimestamp() - t0 < 1000);
    lock.unlockGui();
}

test "reader on a real PTY: resize, input and exit during a flood" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const pty_mod = @import("../terminal/pty.zig");
    const a = t.allocator;
    var term = try Terminal.initBuffer(a, 24, 80, 5000);
    defer term.deinit();
    var pty = try pty_mod.PTY.open();
    try pty.setWindowSize(24, 80);
    try pty.spawnShell(a, .{ .program = "/bin/sh", .args = &.{ "-c", "seq 1 200000; printf 'END\\n'" } });
    term.pty = pty;
    defer if (term.pty) |*tp| if (tp.child_pid) |pid| {
        _ = posix.waitpid(pid, 0);
        tp.child_pid = null;
    };
    const fd = term.getPtyFd().?;
    const fl = try posix.fcntl(fd, posix.F.GETFL, 0);
    _ = try posix.fcntl(fd, posix.F.SETFL, fl | @as(usize, 1 << @bitOffsetOf(posix.O, "NONBLOCK")));
    var lock = try Lock.init();
    defer lock.deinit();
    const reader = try Reader.start(a, &lock, &term);
    defer reader.destroy();
    var step: u16 = 0;
    const deadline = std.time.milliTimestamp() + 60_000;
    while (!reader.exited.load(.acquire)) : (step += 1) {
        try t.expect(std.time.milliTimestamp() < deadline);
        var fds = [_]io.PollFd{io.pollFd(lock.wake.fd(), io.POLL.IN)};
        if (io.poll(&fds, 4) > 0) lock.wake.drain();
        lock.lockGui();
        // A window drag: live resizes, then the deferred full reflow.
        if (step % 3 == 0) try term.resizeLive(24, 60 + (step % 40));
        if (step % 50 == 49) try term.resize(24, 80);
        if (step % 7 == 0) term.write("") catch {};
        try t.expect(term.cursor_row < term.rows);
        _ = reader.takePending();
        lock.unlockGui();
    }
    lock.lockGui();
    defer lock.unlockGui();
    try term.resize(24, 80);
    var snap = std.ArrayList(u8).init(a);
    defer snap.deinit();
    try screenText(&term, &snap);
    try t.expect(std.mem.indexOf(u8, snap.items, "200000") != null);
    try t.expect(std.mem.indexOf(u8, snap.items, "END") != null);
}
