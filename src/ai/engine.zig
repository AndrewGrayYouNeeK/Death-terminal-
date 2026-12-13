//! Background AI worker.
//!
//! One thread runs one request at a time. The UI thread `submit`s a job
//! (which cancels whatever is running: a new keystroke makes the old
//! suggestion useless), then polls `wakeFd` and calls `take` to collect
//! streamed text. Nothing here blocks the UI thread except a short mutex.
//!
//! When the endpoint is unreachable the engine marks itself offline and
//! stops trying suggestion requests for a while (5 s, doubling to 60 s);
//! explicit requests (explain, ask, Ghost Run, summaries) always try. Errors never surface as
//! dialogs: the UI shows a small status tag instead.

const std = @import("std");
const env_mod = @import("../platform/env.zig");
const io = @import("../platform/io.zig");
const posix = std.posix;
const openai = @import("openai.zig");
const local = @import("local.zig");

pub const Kind = enum { suggest, explain, ask, ghost_explain, summarize, guide };

/// Who answers: the configured endpoint, the built-in model, or the
/// local (Ollama) fallback.
pub const Provider = enum(u8) { primary, builtin, local };

/// ai.endpoint value that means "the built-in model is the provider".
pub const builtin_endpoint = "builtin";

/// The in-process model (src/ai/builtin.zig), behind function pointers so
/// tests can stand in for it.
pub const Builtin = struct {
    ctx: *anyopaque,
    /// The model file is present and the CPU can run it.
    ready: *const fn (ctx: *anyopaque) bool,
    /// Called when a request finds it not ready (starts the download).
    prepare: *const fn (ctx: *anyopaque) void,
    generate: *const fn (ctx: *anyopaque, messages: []const openai.Message, max_tokens: u32, cancel: *openai.Cancel, sink_ctx: *anyopaque, on_delta: *const fn (*anyopaque, []const u8) bool) openai.Error!void,
};

pub const Status = enum(u8) {
    /// Nothing has failed (or the last request worked).
    ready,
    /// The last request failed; see `statusText`.
    offline,
};

pub const Options = struct {
    endpoint: []const u8,
    model: []const u8,
    /// Environment variable holding the API key ("" = none). Read at
    /// request time; the key is never copied into the config.
    api_key_env: []const u8 = "",
    timeout_ms: u32 = 5000,
    /// "" = automatic (low on xAI, omitted elsewhere).
    reasoning: []const u8 = "",
    /// Offline fallback: a local OpenAI-compatible server (Ollama) used
    /// when the endpoint above is unreachable, fails before streaming any
    /// text, or its key variable is unset. "" = no fallback. Ignored when
    /// the endpoint is itself local.
    fallback_endpoint: []const u8 = "",
    fallback_model: []const u8 = "",
    /// Timeout floor for local endpoints: a cold model load takes seconds.
    local_min_timeout_ms: u32 = 0,
    /// Run "ollama serve" once when the local server refuses connections.
    autostart_ollama: bool = false,
    /// Built-in model: tried after the endpoint and before the Ollama
    /// fallback. With endpoint = "builtin" it is the first choice.
    builtin: ?Builtin = null,
};

/// The endpoint is an HTTP API (not the built-in model).
pub fn httpPrimary(o: Options) bool {
    return !std.mem.eql(u8, o.endpoint, builtin_endpoint);
}

fn builtinReady(o: Options) bool {
    const b = o.builtin orelse return false;
    return b.ready(b.ctx);
}

/// The fallback applies (a remote endpoint with a distinct local server).
pub fn hasFallback(o: Options) bool {
    return o.fallback_endpoint.len > 0 and !local.isLocal(o.endpoint) and !std.mem.eql(u8, o.fallback_endpoint, o.endpoint);
}

/// The options name a key variable that is unset or empty.
pub fn keyMissing(o: Options) bool {
    if (o.api_key_env.len == 0) return false;
    const k = env_mod.get(o.api_key_env) orelse return true;
    return std.mem.trim(u8, k, " \t\r\n").len == 0;
}

pub const Update = struct {
    gen: u64,
    kind: Kind,
    /// All text streamed so far (owned by the caller).
    text: []u8,
    done: bool,
    failed: ?openai.Error,
};

const Job = struct {
    arena: std.heap.ArenaAllocator,
    gen: u64,
    kind: Kind,
    messages: []openai.Message,
    max_tokens: u32,
    /// Stop streaming after this many complete lines (0 = no limit).
    max_lines: usize,

    fn deinit(self: *Job) void {
        self.arena.deinit();
    }
};

pub const min_backoff_ms = 5_000;
pub const max_backoff_ms = 60_000;

pub const Engine = struct {
    allocator: std.mem.Allocator,
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    thread: ?std.Thread = null,
    quit: bool = false,

    opts_arena: std.heap.ArenaAllocator,
    opts: Options,

    pending: ?Job = null,
    /// Generation of the newest submitted job (or cancel).
    gen: u64 = 0,
    cancel: openai.Cancel = .{},

    result: std.ArrayList(u8),
    result_gen: u64 = 0,
    result_kind: Kind = .suggest,
    result_done: bool = false,
    result_err: ?openai.Error = null,
    result_dirty: bool = false,

    wake_ch: io.Wake,

    status: Status = .ready,
    status_buf: [96]u8 = undefined,
    status_len: usize = 0,
    backoff_ms: u32 = 0,
    retry_at_ms: i64 = 0,
    /// Requests actually sent (tests).
    requests: u64 = 0,
    /// Requests sent to the local fallback (tests).
    local_requests: u64 = 0,
    /// Outcome of the last local fallback attempt.
    local_status: Status = .ready,
    /// Outcome of the last built-in attempt.
    builtin_status: Status = .ready,
    /// Requests run on the built-in model (tests).
    builtin_requests: u64 = 0,
    /// Who answered the last successful request.
    served_by: Provider = .primary,
    /// Worker thread only: "ollama serve" was already tried this session.
    autostart_tried: bool = false,
    /// Reused across requests on the worker thread. `chatStream` returns
    /// the socket to this pool when the server allows keep-alive.
    http: std.http.Client,

    pub fn init(allocator: std.mem.Allocator, opts: Options) !*Engine {
        const self = try allocator.create(Engine);
        errdefer allocator.destroy(self);
        const wake_ch = try io.Wake.init();
        self.* = .{
            .allocator = allocator,
            .opts_arena = std.heap.ArenaAllocator.init(allocator),
            .opts = undefined,
            .result = std.ArrayList(u8).init(allocator),
            .wake_ch = wake_ch,
            .http = .{ .allocator = allocator },
        };
        self.opts = try copyOptions(self.opts_arena.allocator(), opts);
        self.thread = try std.Thread.spawn(.{}, worker, .{self});
        return self;
    }

    pub fn deinit(self: *Engine) void {
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.quit = true;
            self.cancel.cancel();
            self.cond.signal();
        }
        if (self.thread) |th| th.join();
        self.http.deinit();
        if (self.pending) |*p| p.deinit();
        self.result.deinit();
        self.opts_arena.deinit();
        self.wake_ch.deinit();
        self.allocator.destroy(self);
    }

    fn copyOptions(a: std.mem.Allocator, o: Options) !Options {
        return .{
            .endpoint = try a.dupe(u8, o.endpoint),
            .model = try a.dupe(u8, o.model),
            .api_key_env = try a.dupe(u8, o.api_key_env),
            .timeout_ms = o.timeout_ms,
            .reasoning = try a.dupe(u8, o.reasoning),
            .fallback_endpoint = try a.dupe(u8, o.fallback_endpoint),
            .fallback_model = try a.dupe(u8, o.fallback_model),
            .local_min_timeout_ms = o.local_min_timeout_ms,
            .autostart_ollama = o.autostart_ollama,
            .builtin = o.builtin,
        };
    }

    /// New endpoint/model/... (config reload). Clears the offline state so
    /// the new settings are tried right away.
    pub fn setOptions(self: *Engine, opts: Options) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const copy = try copyOptions(arena.allocator(), opts);
        self.mutex.lock();
        defer self.mutex.unlock();
        self.opts_arena.deinit();
        self.opts_arena = arena;
        self.opts = copy;
        self.status = .ready;
        self.local_status = .ready;
        self.builtin_status = .ready;
        self.backoff_ms = 0;
        self.retry_at_ms = 0;
    }

    /// Queue a request, replacing (and cancelling) any earlier one.
    /// Returns its generation, which `Update.gen` echoes.
    pub fn submit(self: *Engine, kind: Kind, messages: []const openai.Message, max_tokens: u32, max_lines: usize) !u64 {
        var job = Job{
            .arena = std.heap.ArenaAllocator.init(self.allocator),
            .gen = 0,
            .kind = kind,
            .messages = undefined,
            .max_tokens = max_tokens,
            .max_lines = max_lines,
        };
        errdefer job.deinit();
        const a = job.arena.allocator();
        job.messages = try a.alloc(openai.Message, messages.len);
        for (messages, job.messages) |m, *dst| dst.* = .{ .role = try a.dupe(u8, m.role), .content = try a.dupe(u8, m.content) };

        self.mutex.lock();
        defer self.mutex.unlock();
        self.gen += 1;
        job.gen = self.gen;
        if (self.pending) |*p| p.deinit();
        self.pending = job;
        self.cancel.cancel();
        self.cond.signal();
        return job.gen;
    }

    /// Drop the queued job and abort the running one (e.g. on a keystroke).
    pub fn cancelAll(self: *Engine) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.gen += 1;
        if (self.pending) |*p| p.deinit();
        self.pending = null;
        self.cancel.cancel();
        self.result_dirty = false;
    }

    /// Readable when `take` may have something.
    pub fn wakeFd(self: *const Engine) io.Fd {
        return self.wake_ch.fd();
    }

    /// Collect the latest streamed state of the newest job, if it changed.
    pub fn take(self: *Engine, allocator: std.mem.Allocator) !?Update {
        self.wake_ch.drain();
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.result_dirty or self.result_gen != self.gen) return null;
        self.result_dirty = false;
        return .{
            .gen = self.result_gen,
            .kind = self.result_kind,
            .text = try allocator.dupe(u8, self.result.items),
            .done = self.result_done,
            .failed = self.result_err,
        };
    }

    /// Offline only when nothing can answer: the endpoint failed (or has
    /// no key) and so did the local fallback, if there is one.
    pub fn getStatus(self: *Engine) Status {
        self.mutex.lock();
        defer self.mutex.unlock();
        const o = self.opts;
        const http = httpPrimary(o);
        if (http and self.status == .ready and !keyMissing(o)) return .ready;
        if (builtinReady(o) and self.builtin_status == .ready) return .ready;
        if (hasFallback(o)) return self.local_status;
        if (http) return self.status;
        return .offline;
    }

    /// Who will answer the next request.
    pub fn activeProvider(self: *Engine) Provider {
        self.mutex.lock();
        defer self.mutex.unlock();
        const o = self.opts;
        const http = httpPrimary(o);
        const bi = builtinReady(o);
        const fb = hasFallback(o);
        if (http and !bi and !fb) return .primary;
        if (http and !keyMissing(o) and self.status == .ready) return .primary;
        if (bi) return .builtin;
        if (fb) return .local;
        return if (http) .primary else .builtin;
    }

    /// Endpoint of the active provider, copied into buf.
    pub fn activeEndpoint(self: *Engine, buf: []u8) []const u8 {
        const p = self.activeProvider();
        self.mutex.lock();
        defer self.mutex.unlock();
        const src = switch (p) {
            .local => self.opts.fallback_endpoint,
            .builtin => builtin_endpoint,
            .primary => self.opts.endpoint,
        };
        const n = @min(buf.len, src.len);
        @memcpy(buf[0..n], src[0..n]);
        return buf[0..n];
    }

    /// Why the engine is offline ("connection refused", "HTTP 404", ...).
    pub fn statusText(self: *Engine, buf: []u8) []const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const n = @min(buf.len, self.status_len);
        @memcpy(buf[0..n], self.status_buf[0..n]);
        return buf[0..n];
    }

    fn wake(self: *Engine) void {
        self.wake_ch.signal();
    }

    const Sink = struct {
        engine: *Engine,
        gen: u64,
        max_lines: usize,

        pub fn onDelta(s: Sink, text: []const u8) bool {
            const e = s.engine;
            e.mutex.lock();
            defer e.mutex.unlock();
            if (e.gen != s.gen or e.quit) return false;
            e.result.appendSlice(text) catch return false;
            e.result_dirty = true;
            e.wake();
            if (s.max_lines > 0 and std.mem.count(u8, e.result.items, "\n") >= s.max_lines) return false;
            return true;
        }
    };

    fn worker(self: *Engine) void {
        while (true) {
            var job: Job = undefined;
            var opts: Options = undefined;
            var opts_arena = std.heap.ArenaAllocator.init(self.allocator);
            defer opts_arena.deinit();
            var skip_offline = false;
            var skip_primary = false;
            var fallback = false;
            var bi = false;
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                while (self.pending == null and !self.quit) self.cond.wait(&self.mutex);
                if (self.quit) return;
                job = self.pending.?;
                self.pending = null;
                self.cancel.reset();
                self.result.clearRetainingCapacity();
                self.result_gen = job.gen;
                self.result_kind = job.kind;
                self.result_done = false;
                self.result_err = null;
                self.result_dirty = false;
                opts = copyOptions(opts_arena.allocator(), self.opts) catch {
                    job.deinit();
                    continue;
                };
                fallback = hasFallback(opts);
                bi = builtinReady(opts);
                const http = httpPrimary(opts);
                const backing_off = self.status == .offline and std.time.milliTimestamp() < self.retry_at_ms;
                // With something to fall back on, a down (or keyless)
                // endpoint is skipped for every kind of request, so
                // nothing waits on it.
                skip_primary = !http or ((fallback or bi) and (backing_off or keyMissing(opts)));
                skip_offline = http and !fallback and !bi and job.kind == .suggest and backing_off;
            }
            if (!bi) if (opts.builtin) |b| b.prepare(b.ctx);
            defer job.deinit();

            var err: ?openai.Error = null;
            var primary_err: ?openai.Error = null;
            var tried_primary = false;
            var used: Provider = .primary;
            if (skip_offline) {
                err = error.Offline;
            } else {
                if (!skip_primary) {
                    tried_primary = true;
                    const key: ?[]const u8 = if (opts.api_key_env.len > 0) env_mod.get(opts.api_key_env) else null;
                    primary_err = self.attempt(&job, opts, opts.endpoint, opts.model, key, opts.reasoning);
                    if (primary_err) |pe| if (pe == error.Offline and !fallback and opts.autostart_ollama and local.isLocal(opts.endpoint) and self.autostart(opts.endpoint)) {
                        primary_err = self.attempt(&job, opts, opts.endpoint, opts.model, key, opts.reasoning);
                    };
                    err = primary_err;
                }
                var need = skip_primary or (primary_err != null and fallbackWorthy(primary_err.?) and self.nothingStreamed());
                if (need and bi) {
                    used = .builtin;
                    err = self.attemptBuiltin(&job, opts.builtin.?);
                    need = err != null and fallbackWorthy(err.?) and self.nothingStreamed();
                }
                if (need and fallback) {
                    used = .local;
                    err = self.attempt(&job, opts, opts.fallback_endpoint, opts.fallback_model, null, "");
                    if (err) |e| if (e == error.Offline and opts.autostart_ollama and self.autostart(opts.fallback_endpoint)) {
                        err = self.attempt(&job, opts, opts.fallback_endpoint, opts.fallback_model, null, "");
                    };
                } else if (need and !bi and skip_primary) {
                    // Nothing could take the request (built-in model missing).
                    err = error.Offline;
                }
            }

            self.mutex.lock();
            defer self.mutex.unlock();
            if (tried_primary) {
                const cancelled = if (primary_err) |e| e == error.Cancelled else false;
                if (!cancelled) self.noteOutcome(primary_err);
            }
            if (err) |e| if (e == error.Cancelled) continue;
            if (used == .builtin) {
                self.builtin_status = if (err == null) .ready else .offline;
                if (err == null) self.served_by = .builtin;
            } else if (used == .local) {
                self.local_status = if (err == null) .ready else .offline;
                if (err == null) self.served_by = .local;
            } else if (tried_primary and err == null) {
                self.served_by = .primary;
            }
            if (self.gen != job.gen) continue;
            self.result_done = true;
            self.result_err = err;
            self.result_dirty = true;
            self.wake();
        }
    }

    /// One streamed request to endpoint. Returns the error, if any.
    fn attempt(self: *Engine, job: *const Job, opts: Options, endpoint: []const u8, model: []const u8, key: ?[]const u8, reasoning: []const u8) ?openai.Error {
        _ = @atomicRmw(u64, &self.requests, .Add, 1, .seq_cst);
        const is_local = local.isLocal(endpoint);
        if (is_local and endpoint.ptr == opts.fallback_endpoint.ptr) _ = @atomicRmw(u64, &self.local_requests, .Add, 1, .seq_cst);
        const timeout = if (is_local) @max(opts.timeout_ms, opts.local_min_timeout_ms) else opts.timeout_ms;
        openai.chatStream(self.allocator, .{
            .endpoint = endpoint,
            .model = model,
            .api_key = key,
            .messages = job.messages,
            .max_tokens = job.max_tokens,
            .timeout_ms = timeout,
            .reasoning = reasoning,
            .http = &self.http,
        }, &self.cancel, Sink{ .engine = self, .gen = job.gen, .max_lines = job.max_lines }) catch |e| return e;
        return null;
    }

    /// One request on the built-in model.
    fn attemptBuiltin(self: *Engine, job: *const Job, b: Builtin) ?openai.Error {
        _ = @atomicRmw(u64, &self.builtin_requests, .Add, 1, .seq_cst);
        const S = struct {
            fn on(ctx: *anyopaque, text: []const u8) bool {
                const sink: *const Sink = @ptrCast(@alignCast(ctx));
                return sink.onDelta(text);
            }
        };
        var sink = Sink{ .engine = self, .gen = job.gen, .max_lines = job.max_lines };
        b.generate(b.ctx, job.messages, job.max_tokens, &self.cancel, &sink, S.on) catch |e| return e;
        return null;
    }

    fn nothingStreamed(self: *Engine) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.result.items.len == 0;
    }

    /// Start "ollama serve" once per session and wait (cancellably) for it.
    fn autostart(self: *Engine, endpoint: []const u8) bool {
        if (self.autostart_tried) return false;
        self.autostart_tried = true;
        const hp = local.hostPort(endpoint) orelse return false;
        if (hp.port != 11434) return false;
        const exe = local.findOllama(self.allocator) orelse return false;
        defer self.allocator.free(exe);
        if (!local.startServe(self.allocator, exe)) return false;
        return local.waitUp(endpoint, 8000, &self.cancel, cancelRequested);
    }

    fn cancelRequested(c: *openai.Cancel) bool {
        return c.isCancelled();
    }

    /// Errors that the local fallback can rescue.
    fn fallbackWorthy(e: openai.Error) bool {
        return switch (e) {
            error.Cancelled, error.OutOfMemory => false,
            else => true,
        };
    }

    /// Update the offline state after a request (mutex held).
    fn noteOutcome(self: *Engine, err: ?openai.Error) void {
        const e = err orelse {
            self.status = .ready;
            self.backoff_ms = 0;
            self.status_len = 0;
            return;
        };
        self.status = .offline;
        self.backoff_ms = if (self.backoff_ms == 0) min_backoff_ms else @min(self.backoff_ms * 2, max_backoff_ms);
        self.retry_at_ms = std.time.milliTimestamp() + self.backoff_ms;
        const text = switch (e) {
            error.Offline => "endpoint unreachable",
            error.Timeout => "request timed out",
            error.BadEndpoint => "bad ai.endpoint",
            error.HttpStatus => blk: {
                const detail = openai.lastDetail();
                if (detail.len > 0) {
                    const n = @min(detail.len, self.status_buf.len);
                    @memcpy(self.status_buf[0..n], detail[0..n]);
                    self.status_len = n;
                    break :blk self.status_buf[0..self.status_len];
                }
                break :blk std.fmt.bufPrint(&self.status_buf, "HTTP {d}", .{openai.last_status}) catch "HTTP error";
            },
            error.ApiError => "the API returned an error",
            error.BadResponse => "unexpected response",
            error.OutOfMemory => "out of memory",
            error.Cancelled => unreachable,
        };
        if (text.ptr != &self.status_buf) std.mem.copyForwards(u8, &self.status_buf, text);
        self.status_len = text.len;
    }
};

// ------------------------------------------------------------------ tests

const mock = @import("mock_server.zig");
const t = std.testing;

fn waitDone(e: *Engine, gen: u64, timeout_ms: i64) !Update {
    const deadline = std.time.milliTimestamp() + timeout_ms;
    while (std.time.milliTimestamp() < deadline) {
        var fds = [_]io.PollFd{io.pollFd(e.wakeFd(), io.POLL.IN)};
        _ = io.poll(&fds, 50);
        if (try e.take(t.allocator)) |u| {
            if (u.gen == gen and u.done) return u;
            t.allocator.free(u.text);
        }
    }
    return error.TestTimeout;
}

const msgs = [_]openai.Message{.{ .role = "user", .content = "hi" }};

test "engine streams a suggestion from the mock server" {
    const replies = [_]mock.Reply{.{ .chunks = mock.sse(&.{ "git push", "\\ngit pull\\n", "git status\\n", "never" }) }};
    const srv = try mock.MockServer.start(t.allocator, &replies);
    defer srv.deinit();
    var buf: [64]u8 = undefined;
    const e = try Engine.init(t.allocator, .{ .endpoint = srv.url(&buf), .model = "m" });
    defer e.deinit();
    const g = try e.submit(.suggest, &msgs, 32, 2);
    const u = try waitDone(e, g, 3000);
    defer t.allocator.free(u.text);
    try t.expect(u.failed == null);
    // Stopped after two complete lines.
    try t.expectEqualStrings("git push\ngit pull\n", u.text);
    try t.expectEqual(Status.ready, e.getStatus());
}

test "engine: a new submit cancels the running request" {
    const replies = [_]mock.Reply{
        .{ .chunks = mock.sse(&.{ "slow", "er" }), .delay_ms = 1500 },
        .{ .chunks = mock.sse(&.{"fast"}) },
    };
    const srv = try mock.MockServer.start(t.allocator, &replies);
    defer srv.deinit();
    var buf: [64]u8 = undefined;
    const e = try Engine.init(t.allocator, .{ .endpoint = srv.url(&buf), .model = "m" });
    defer e.deinit();
    _ = try e.submit(.suggest, &msgs, 32, 0);
    std.time.sleep(150 * std.time.ns_per_ms);
    const start = std.time.milliTimestamp();
    const g2 = try e.submit(.suggest, &msgs, 32, 0);
    const u = try waitDone(e, g2, 3000);
    defer t.allocator.free(u.text);
    try t.expectEqualStrings("fast", u.text);
    try t.expect(std.time.milliTimestamp() - start < 1200);
}

test "engine: offline endpoint degrades with backoff, explain still tries" {
    // Grab a free port, then close it so nothing listens there.
    const srv = try mock.MockServer.start(t.allocator, &.{});
    var buf: [64]u8 = undefined;
    const url = try t.allocator.dupe(u8, srv.url(&buf));
    defer t.allocator.free(url);
    srv.deinit();
    const e = try Engine.init(t.allocator, .{ .endpoint = url, .model = "m" });
    defer e.deinit();
    const g1 = try e.submit(.suggest, &msgs, 32, 0);
    const r1 = try waitDone(e, g1, 3000);
    t.allocator.free(r1.text);
    try t.expectEqual(@as(?openai.Error, error.Offline), r1.failed);
    try t.expectEqual(Status.offline, e.getStatus());
    var sbuf: [96]u8 = undefined;
    try t.expectEqualStrings("endpoint unreachable", e.statusText(&sbuf));
    // Within the backoff window suggestion requests are not even sent.
    const g2 = try e.submit(.suggest, &msgs, 32, 0);
    const r2 = try waitDone(e, g2, 3000);
    t.allocator.free(r2.text);
    try t.expectEqual(@as(u64, 1), e.requests);
    // An explicit request is.
    const g3 = try e.submit(.explain, &msgs, 32, 0);
    const r3 = try waitDone(e, g3, 3000);
    t.allocator.free(r3.text);
    try t.expectEqual(@as(u64, 2), e.requests);
    // New options reset the offline state.
    try e.setOptions(.{ .endpoint = url, .model = "other" });
    try t.expectEqual(Status.ready, e.getStatus());
}

test "engine: the API key comes from the named environment variable" {
    const replies = [_]mock.Reply{.{ .chunks = mock.sse(&.{"ok"}) }};
    const srv = try mock.MockServer.start(t.allocator, &replies);
    defer srv.deinit();
    var buf: [64]u8 = undefined;
    // HOME (SystemRoot on Windows) is always set, so it stands in for a key variable here.
    const key_var = if (@import("builtin").os.tag == .windows) "SystemRoot" else "HOME";
    const e = try Engine.init(t.allocator, .{ .endpoint = srv.url(&buf), .model = "m", .api_key_env = key_var });
    defer e.deinit();
    const g = try e.submit(.suggest, &msgs, 32, 0);
    const u = try waitDone(e, g, 3000);
    t.allocator.free(u.text);
    srv.mutex.lock();
    defer srv.mutex.unlock();
    const want = try std.fmt.allocPrint(t.allocator, "authorization: Bearer {s}", .{env_mod.get(key_var).?});
    defer t.allocator.free(want);
    try t.expect(std.ascii.indexOfIgnoreCase(srv.requests.items[0], want) != null);
}

test "engine: falls back to the local server when the endpoint is down" {
    const replies = [_]mock.Reply{ .{ .chunks = mock.sse(&.{"ls -la\\n"}) }, .{ .chunks = mock.sse(&.{"pwd\\n"}) } };
    const local_srv = try mock.MockServer.start(t.allocator, &replies);
    defer local_srv.deinit();
    var lbuf: [64]u8 = undefined;
    // A remote-looking endpoint that refuses connections (TEST-NET, short timeout).
    const e = try Engine.init(t.allocator, .{
        .endpoint = "http://192.0.2.1:9/v1",
        .model = "grok",
        .timeout_ms = 300,
        .fallback_endpoint = local_srv.url(&lbuf),
        .fallback_model = "qwen2.5-coder:0.5b",
    });
    defer e.deinit();
    try t.expectEqual(Provider.primary, e.activeProvider());
    const g = try e.submit(.explain, &msgs, 32, 0);
    const u = try waitDone(e, g, 5000);
    defer t.allocator.free(u.text);
    try t.expect(u.failed == null);
    try t.expectEqualStrings("ls -la\n", u.text);
    try t.expectEqual(Status.ready, e.getStatus());
    try t.expectEqual(Provider.local, e.activeProvider());
    try t.expectEqual(@as(u64, 1), e.local_requests);
    // While the endpoint backs off, requests go straight to the local server.
    const g2 = try e.submit(.suggest, &msgs, 32, 0);
    const v2 = try waitDone(e, g2, 3000);
    defer t.allocator.free(v2.text);
    try t.expectEqualStrings("pwd\n", v2.text);
    try t.expectEqual(@as(u64, 3), e.requests);
    try t.expectEqual(@as(u64, 2), e.local_requests);
    // The local model is asked for, with no key.
    local_srv.mutex.lock();
    defer local_srv.mutex.unlock();
    try t.expect(std.mem.indexOf(u8, local_srv.requests.items[0], "qwen2.5-coder:0.5b") != null);
    try t.expect(std.ascii.indexOfIgnoreCase(local_srv.requests.items[0], "authorization:") == null);
}

test "engine: an unset key variable goes straight to the local server" {
    const replies = [_]mock.Reply{.{ .chunks = mock.sse(&.{"ok"}) }};
    const local_srv = try mock.MockServer.start(t.allocator, &replies);
    defer local_srv.deinit();
    var lbuf: [64]u8 = undefined;
    const e = try Engine.init(t.allocator, .{
        .endpoint = "https://api.x.ai/v1",
        .model = "grok-4.7",
        .api_key_env = "DT_TEST_SURELY_UNSET_KEY_VAR",
        .fallback_endpoint = local_srv.url(&lbuf),
        .fallback_model = "m",
    });
    defer e.deinit();
    try t.expectEqual(Provider.local, e.activeProvider());
    var ebuf: [128]u8 = undefined;
    try t.expectEqualStrings(local_srv.url(&lbuf), e.activeEndpoint(&ebuf));
    const g = try e.submit(.ask, &msgs, 32, 0);
    const u = try waitDone(e, g, 3000);
    defer t.allocator.free(u.text);
    try t.expect(u.failed == null);
    try t.expectEqualStrings("ok", u.text);
    try t.expectEqual(@as(u64, 1), e.requests);
    try t.expectEqual(@as(u64, 1), e.local_requests);
}

test "engine: offline only when the fallback fails too" {
    const srv = try mock.MockServer.start(t.allocator, &.{});
    var buf: [64]u8 = undefined;
    const dead = try t.allocator.dupe(u8, srv.url(&buf));
    defer t.allocator.free(dead);
    srv.deinit();
    const e = try Engine.init(t.allocator, .{
        .endpoint = "http://192.0.2.1:9/v1",
        .model = "grok",
        .timeout_ms = 300,
        .fallback_endpoint = dead,
        .fallback_model = "m",
    });
    defer e.deinit();
    const g = try e.submit(.explain, &msgs, 32, 0);
    const u = try waitDone(e, g, 5000);
    t.allocator.free(u.text);
    try t.expectEqual(@as(?openai.Error, error.Offline), u.failed);
    try t.expectEqual(Status.offline, e.getStatus());
}

test "engine: a local endpoint never uses the fallback" {
    const replies = [_]mock.Reply{.{ .status = 500, .content_type = "text/plain", .chunks = &.{"boom"} }};
    const srv = try mock.MockServer.start(t.allocator, &replies);
    defer srv.deinit();
    var buf: [64]u8 = undefined;
    const e = try Engine.init(t.allocator, .{ .endpoint = srv.url(&buf), .model = "m", .fallback_endpoint = "http://127.0.0.1:1/v1", .fallback_model = "x" });
    defer e.deinit();
    try t.expect(!hasFallback(e.opts));
    const g = try e.submit(.explain, &msgs, 32, 0);
    const u = try waitDone(e, g, 3000);
    t.allocator.free(u.text);
    try t.expect(u.failed != null);
    try t.expectEqual(@as(u64, 0), e.local_requests);
}

/// Stand-in for the built-in model.
const FakeBuiltin = struct {
    present: bool = true,
    fail: bool = false,
    reply: []const u8 = "echo built-in\n",
    calls: u32 = 0,
    prepared: u32 = 0,

    fn ready(ctx: *anyopaque) bool {
        const f: *FakeBuiltin = @ptrCast(@alignCast(ctx));
        return f.present;
    }
    fn prepare(ctx: *anyopaque) void {
        const f: *FakeBuiltin = @ptrCast(@alignCast(ctx));
        f.prepared += 1;
    }
    fn generate(ctx: *anyopaque, messages: []const openai.Message, max_tokens: u32, cancel: *openai.Cancel, sink_ctx: *anyopaque, on_delta: *const fn (*anyopaque, []const u8) bool) openai.Error!void {
        _ = messages;
        _ = max_tokens;
        _ = cancel;
        const f: *FakeBuiltin = @ptrCast(@alignCast(ctx));
        f.calls += 1;
        if (f.fail) return error.BadResponse;
        _ = on_delta(sink_ctx, f.reply);
    }
    fn hook(f: *FakeBuiltin) Builtin {
        return .{ .ctx = f, .ready = ready, .prepare = prepare, .generate = generate };
    }
};

test "engine: endpoint \"builtin\" runs on the built-in model" {
    var fake = FakeBuiltin{};
    const e = try Engine.init(t.allocator, .{ .endpoint = builtin_endpoint, .model = "", .builtin = fake.hook() });
    defer e.deinit();
    try t.expectEqual(Provider.builtin, e.activeProvider());
    var ebuf: [64]u8 = undefined;
    try t.expectEqualStrings("builtin", e.activeEndpoint(&ebuf));
    const g = try e.submit(.suggest, &msgs, 32, 0);
    const u = try waitDone(e, g, 3000);
    defer t.allocator.free(u.text);
    try t.expect(u.failed == null);
    try t.expectEqualStrings("echo built-in\n", u.text);
    try t.expectEqual(@as(u64, 0), e.requests);
    try t.expectEqual(@as(u64, 1), e.builtin_requests);
    try t.expectEqual(Status.ready, e.getStatus());
    try t.expectEqual(Provider.builtin, e.served_by);
}

test "engine: a down endpoint falls to the built-in model before Ollama" {
    const replies = [_]mock.Reply{.{ .chunks = mock.sse(&.{"ollama\\n"}) }};
    const local_srv = try mock.MockServer.start(t.allocator, &replies);
    defer local_srv.deinit();
    var lbuf: [64]u8 = undefined;
    var fake = FakeBuiltin{};
    const e = try Engine.init(t.allocator, .{
        .endpoint = "http://192.0.2.1:9/v1",
        .model = "grok",
        .timeout_ms = 300,
        .fallback_endpoint = local_srv.url(&lbuf),
        .fallback_model = "m",
        .builtin = fake.hook(),
    });
    defer e.deinit();
    try t.expectEqual(Provider.primary, e.activeProvider());
    const g = try e.submit(.explain, &msgs, 32, 0);
    const u = try waitDone(e, g, 5000);
    defer t.allocator.free(u.text);
    try t.expect(u.failed == null);
    try t.expectEqualStrings("echo built-in\n", u.text);
    try t.expectEqual(Provider.builtin, e.activeProvider());
    try t.expectEqual(@as(u64, 0), e.local_requests);
    // A failing built-in model hands over to Ollama.
    fake.fail = true;
    const g2 = try e.submit(.ask, &msgs, 32, 0);
    const v = try waitDone(e, g2, 3000);
    defer t.allocator.free(v.text);
    try t.expect(v.failed == null);
    try t.expectEqualStrings("ollama\n", v.text);
    try t.expectEqual(@as(u64, 1), e.local_requests);
    try t.expectEqual(Provider.local, e.served_by);
}

test "engine: a reachable keyed endpoint still comes first" {
    const replies = [_]mock.Reply{.{ .chunks = mock.sse(&.{"grok"}) }};
    const srv = try mock.MockServer.start(t.allocator, &replies);
    defer srv.deinit();
    var buf: [64]u8 = undefined;
    var fake = FakeBuiltin{};
    // A non-local URL is needed for the fallback rules; the mock is local, so
    // only the built-in hook is set here.
    const e = try Engine.init(t.allocator, .{ .endpoint = srv.url(&buf), .model = "grok", .builtin = fake.hook() });
    defer e.deinit();
    try t.expectEqual(Provider.primary, e.activeProvider());
    const g = try e.submit(.ask, &msgs, 32, 0);
    const u = try waitDone(e, g, 3000);
    defer t.allocator.free(u.text);
    try t.expectEqualStrings("grok", u.text);
    try t.expectEqual(@as(u32, 0), fake.calls);
}

test "engine: a missing built-in model is offline and asks for the download" {
    var fake = FakeBuiltin{ .present = false };
    const e = try Engine.init(t.allocator, .{ .endpoint = builtin_endpoint, .model = "", .builtin = fake.hook() });
    defer e.deinit();
    try t.expectEqual(Status.offline, e.getStatus());
    const g = try e.submit(.ask, &msgs, 32, 0);
    const u = try waitDone(e, g, 3000);
    defer t.allocator.free(u.text);
    try t.expectEqual(@as(?openai.Error, error.Offline), u.failed);
    try t.expectEqual(@as(u32, 1), fake.prepared);
    try t.expectEqual(@as(u32, 0), fake.calls);
    // Once the file arrives it answers.
    fake.present = true;
    try t.expectEqual(Status.ready, e.getStatus());
    const g2 = try e.submit(.ask, &msgs, 32, 0);
    const v = try waitDone(e, g2, 3000);
    defer t.allocator.free(v.text);
    try t.expect(v.failed == null);
}

test "engine: live offline run on a real local model (DT_LIVE_OLLAMA=1)" {
    // Manual check, skipped in CI: run inside a network namespace with no
    // route out (sudo unshare -n) so the online endpoint cannot be reached.
    const flag = env_mod.get("DT_LIVE_OLLAMA") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, flag, "1")) return error.SkipZigTest;
    const key_var = if (@import("builtin").os.tag == .windows) "SystemRoot" else "HOME";
    const e = try Engine.init(t.allocator, .{
        .endpoint = "https://api.x.ai/v1",
        .model = "grok-4.7",
        .api_key_env = key_var,
        .timeout_ms = 3000,
        .fallback_endpoint = local.default_endpoint,
        .fallback_model = env_mod.get("DT_LIVE_MODEL") orelse "qwen2.5-coder:0.5b",
        .local_min_timeout_ms = 60_000,
        .autostart_ollama = true,
    });
    defer e.deinit();
    const ask_msgs = [_]openai.Message{
        .{ .role = "system", .content = "You complete shell commands. Reply with one command only, no prose." },
        .{ .role = "user", .content = "List every file in this folder, hidden ones too, with sizes." },
    };
    const start = std.time.milliTimestamp();
    const g = try e.submit(.explain, &ask_msgs, 48, 0);
    const u = try waitDone(e, g, 180_000);
    defer t.allocator.free(u.text);
    std.debug.print("\nlive: {d} ms, provider={s}, failed={?}, text: {s}\n", .{ std.time.milliTimestamp() - start, @tagName(e.activeProvider()), u.failed, u.text });
    try t.expect(u.failed == null);
    try t.expect(u.text.len > 0);
    try t.expectEqual(Provider.local, e.activeProvider());
    try t.expectEqual(Status.ready, e.getStatus());
    // Second request: warm model, endpoint skipped while it backs off.
    const s2 = std.time.milliTimestamp();
    const g2 = try e.submit(.suggest, &ask_msgs, 48, 1);
    const v2 = try waitDone(e, g2, 60_000);
    defer t.allocator.free(v2.text);
    std.debug.print("live warm: {d} ms, text: {s}\n", .{ std.time.milliTimestamp() - s2, v2.text });
    try t.expect(v2.failed == null);
}
