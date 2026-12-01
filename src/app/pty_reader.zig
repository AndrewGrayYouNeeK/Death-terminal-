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
        Futex.wake(&self.gui_wants, std.math.maxInt(u32));
        self.bumpReleased();
    }

    pub fn heldByGui(self: *const Lock) bool {
        return self.gui_held;
    }

    fn bumpReleased(self: *Lock) void {
        _ = self.released.fetchAdd(1, .seq_cst);
        Futex.wake(&self.released, 1);
    }

    /// Reader: take the lock unless `stop` is set (then false).
    fn lockReader(self: *Lock, stop: *const Atomic(bool)) bool {
        while (true) {
            if (stop.load(.acquire)) return false;
            if (self.gui_wants.load(.seq_cst) != 0) {
                Futex.timedWait(&self.gui_wants, 1, wait_ns) catch {};
                continue;
            }
            const seen = self.released.load(.seq_cst);
            if (self.mutex.tryLock()) {
                if (self.gui_wants.load(.seq_cst) == 0) return true;
                // The GUI arrived meanwhile: it goes first.
                self.unlockReader();
                continue;
            }
            Futex.timedWait(&self.released, seen, wait_ns) catch {};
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
        const fd = term.getPtyFd() orelse return error.NoPty;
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
        if (self.thread) |t| t.join();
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
                    if (off < n and self.mustYield(t0)) break :hold;
                }
                if (self.mustYield(t0)) break :hold;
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

    fn mustYield(self: *Reader, t0: i128) bool {
        if (self.lock.gui_wants.load(.monotonic) != 0) return true;
        if (self.stop.load(.monotonic)) return true;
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
