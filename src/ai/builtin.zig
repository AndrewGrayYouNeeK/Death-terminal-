//! Built-in offline AI: llama.cpp (vendor/llama.cpp) running a small
//! GGUF model inside the terminal process. No server, no network.
//!
//! One model per process, shared by every pane. It loads on the first
//! request (on the AI worker thread, never the UI thread) and is freed
//! after ai.builtin.idle_unload_s without use. Requests run one at a time;
//! tokens stream to the same Sink the HTTP providers use, so the UI does
//! not know the difference.
//!
//! The model file is not in the binary or in git. Release packages carry
//! it next to the app; install.sh / nightly users get it on first AI use
//! (download with progress and a pinned SHA-256) or with
//! "deathterminal --ai-setup". Search order: config.ai.builtin.model,
//! $DT_AI_MODEL, next to the executable, then the per-user data folder.

const std = @import("std");
const builtin = @import("builtin");
const env_mod = @import("../platform/env.zig");
const openai = @import("openai.zig");

pub const c = @cImport({
    @cInclude("llama.h");
});

// ------------------------------------------------------------------ model

/// Qwen2.5-Coder-0.5B-Instruct, Q4_K_M (Apache-2.0: redistribution allowed
/// with the license, which ships beside it as LICENSE-qwen2.5-coder.txt).
pub const model_file = "qwen2.5-coder-0.5b-instruct-q4_k_m.gguf";
pub const model_sha256 = "1d9614638d18024d0fbb36575a15f1302a3adf044df10345688ec4f6e1c4ff32";
pub const model_size: u64 = 491_400_064;
/// Pinned to a repository revision so the bytes cannot change under us.
pub const model_url = "https://huggingface.co/Qwen/Qwen2.5-Coder-0.5B-Instruct-GGUF/resolve/ebb2015119c907b064c512bf053e945850b5875f/" ++ model_file;
pub const model_name = "Qwen2.5-Coder 0.5B";

/// Per-user model folder:
/// macOS ~/Library/Application Support/death-terminal/models,
/// Linux $XDG_DATA_HOME (or ~/.local/share)/death-terminal/models,
/// Windows %LOCALAPPDATA%\death-terminal\models. Caller frees.
pub fn dataDir(a: std.mem.Allocator) ![]u8 {
    switch (builtin.os.tag) {
        .macos => {
            const home = env_mod.get("HOME") orelse return error.NoHome;
            return std.fmt.allocPrint(a, "{s}/Library/Application Support/death-terminal/models", .{home});
        },
        .windows => {
            const base = env_mod.get("LOCALAPPDATA") orelse env_mod.get("APPDATA") orelse return error.NoHome;
            return std.fmt.allocPrint(a, "{s}\\death-terminal\\models", .{base});
        },
        else => {
            if (env_mod.get("XDG_DATA_HOME")) |x| if (x.len > 0) return std.fmt.allocPrint(a, "{s}/death-terminal/models", .{x});
            const home = env_mod.get("HOME") orelse return error.NoHome;
            return std.fmt.allocPrint(a, "{s}/.local/share/death-terminal/models", .{home});
        },
    }
}

/// Where the per-user copy lives (and where a download goes). Caller frees.
pub fn userModelPath(a: std.mem.Allocator) ![]u8 {
    const dir = try dataDir(a);
    defer a.free(dir);
    return std.fs.path.join(a, &.{ dir, model_file });
}

/// Folders, relative to the executable's folder, that packages put the
/// model in: the macOS bundle's Resources, a "models" folder beside the
/// exe (Windows installer, tarballs), and share/ (AppImage, .deb, .rpm).
const bundled_rel = [_][]const u8{ "../Resources/share/death-terminal/models", "../Resources/models", "models", "../share/death-terminal/models" };

fn isFile(path: []const u8) bool {
    const f = std.fs.cwd().openFile(path, .{}) catch return false;
    defer f.close();
    const st = f.stat() catch return false;
    return st.kind == .file and st.size > 1024 * 1024;
}

/// First existing model file, or null. configured = config.ai.builtin.model.
pub fn findModel(a: std.mem.Allocator, configured: []const u8) ?[]u8 {
    if (configured.len > 0) {
        if (isFile(configured)) return a.dupe(u8, configured) catch null;
        return null;
    }
    if (env_mod.get("DT_AI_MODEL")) |p| if (p.len > 0 and isFile(p)) return a.dupe(u8, p) catch null;
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.fs.selfExeDirPath(&exe_buf)) |exe_dir| {
        for (bundled_rel) |rel| {
            const p = std.fs.path.join(a, &.{ exe_dir, rel, model_file }) catch continue;
            if (isFile(p)) return p;
            a.free(p);
        }
    } else |_| {}
    const user = userModelPath(a) catch return null;
    if (isFile(user)) return user;
    a.free(user);
    return null;
}

// ------------------------------------------------------------------ CPU

/// The ggml kernels are built for x86-64-v3 (AVX2, FMA, F16C) on x86_64.
/// Older CPUs would crash on the first matrix multiply, so check first.
pub fn cpuSupported() bool {
    if (comptime builtin.cpu.arch != .x86_64) return true;
    const l1 = cpuid(1, 0);
    const fma = (l1.ecx >> 12) & 1 == 1;
    const osxsave = (l1.ecx >> 27) & 1 == 1;
    const avx = (l1.ecx >> 28) & 1 == 1;
    const f16c = (l1.ecx >> 29) & 1 == 1;
    if (!(fma and osxsave and avx and f16c)) return false;
    // The OS saves the YMM registers.
    if (xgetbv0() & 0x6 != 0x6) return false;
    const l7 = cpuid(7, 0);
    const avx2 = (l7.ebx >> 5) & 1 == 1;
    const bmi2 = (l7.ebx >> 8) & 1 == 1;
    return avx2 and bmi2;
}

const CpuidResult = struct { eax: u32, ebx: u32, ecx: u32, edx: u32 };

fn cpuid(leaf: u32, sub: u32) CpuidResult {
    if (comptime builtin.cpu.arch != .x86_64) return .{ .eax = 0, .ebx = 0, .ecx = 0, .edx = 0 } else {
        var eax: u32 = undefined;
        var ebx: u32 = undefined;
        var ecx: u32 = undefined;
        var edx: u32 = undefined;
        asm volatile ("cpuid"
            : [_] "={eax}" (eax),
              [_] "={ebx}" (ebx),
              [_] "={ecx}" (ecx),
              [_] "={edx}" (edx),
            : [_] "{eax}" (leaf),
              [_] "{ecx}" (sub),
        );
        return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
    }
}

fn xgetbv0() u32 {
    if (comptime builtin.cpu.arch != .x86_64) return 0 else {
        var eax: u32 = undefined;
        var edx: u32 = undefined;
        asm volatile ("xgetbv"
            : [_] "={eax}" (eax),
              [_] "={edx}" (edx),
            : [_] "{ecx}" (@as(u32, 0)),
        );
        return eax;
    }
}

// ------------------------------------------------------------------ status

pub const Availability = enum {
    /// The model file is here and the CPU can run it.
    ready,
    /// No model file yet (it may be downloading).
    missing,
    /// x86_64 CPU without AVX2/FMA/F16C.
    unsupported,
    /// config.ai.builtin.enabled = false.
    disabled,
};

pub const Settings = struct {
    enabled: bool = true,
    /// "" = search the usual places.
    model: []const u8 = "",
    /// 0 = automatic (half the logical CPUs, 1..8).
    threads: u16 = 0,
    context: u32 = 4096,
    idle_unload_s: u32 = 300,
    /// Download the model on first AI use when it is missing.
    auto_download: bool = true,
};

/// Stats of the last finished request (bench and tests).
pub const Stats = struct {
    load_ms: u64 = 0,
    prompt_tokens: u32 = 0,
    prompt_ms: u64 = 0,
    first_token_ms: u64 = 0,
    gen_tokens: u32 = 0,
    gen_ms: u64 = 0,

    pub fn tokensPerSecond(self: Stats) f64 {
        if (self.gen_ms == 0) return 0;
        return @as(f64, @floatFromInt(self.gen_tokens)) * 1000.0 / @as(f64, @floatFromInt(self.gen_ms));
    }
};

pub const Sink = struct {
    ctx: *anyopaque,
    onDelta: *const fn (ctx: *anyopaque, text: []const u8) bool,
};

// ------------------------------------------------------------------ engine

/// The process-wide model. Use shared().
pub const Llm = struct {
    a: std.mem.Allocator,
    mu: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    /// Held for a whole request: one generation at a time.
    run_mu: std.Thread.Mutex = .{},
    settings: Settings = .{},
    settings_arena: std.heap.ArenaAllocator,
    model: ?*c.llama_model = null,
    ctx: ?*c.llama_context = null,
    loaded_path: ?[]u8 = null,
    last_use_ms: i64 = 0,
    busy: bool = false,
    reaper: ?std.Thread = null,
    quit: bool = false,
    stats: Stats = .{},
    /// Cached availability (checked at most every 2 s; the badge asks often).
    avail: Availability = .missing,
    avail_at_ms: i64 = 0,
    /// Abort flag for the running decode.
    abort_cancel: ?*openai.Cancel = null,

    pub fn init(a: std.mem.Allocator) Llm {
        return .{ .a = a, .settings_arena = std.heap.ArenaAllocator.init(a) };
    }

    pub fn deinit(self: *Llm) void {
        self.mu.lock();
        self.quit = true;
        self.cond.signal();
        self.mu.unlock();
        if (self.reaper) |th| th.join();
        self.run_mu.lock();
        self.unloadLocked();
        self.run_mu.unlock();
        self.settings_arena.deinit();
    }

    pub fn configure(self: *Llm, s: Settings) void {
        self.mu.lock();
        defer self.mu.unlock();
        _ = self.settings_arena.reset(.retain_capacity);
        var copy = s;
        copy.model = self.settings_arena.allocator().dupe(u8, s.model) catch "";
        self.settings = copy;
        self.avail_at_ms = 0;
    }

    pub fn availability(self: *Llm) Availability {
        self.mu.lock();
        defer self.mu.unlock();
        return self.availabilityLocked();
    }

    fn availabilityLocked(self: *Llm) Availability {
        if (!self.settings.enabled) return .disabled;
        if (!cpuSupported()) return .unsupported;
        if (self.model != null) return .ready;
        const now = std.time.milliTimestamp();
        if (now - self.avail_at_ms < 2000 and self.avail_at_ms != 0) return self.avail;
        const p = findModel(self.a, self.settings.model);
        self.avail = if (p != null) .ready else .missing;
        if (p) |x| self.a.free(x);
        self.avail_at_ms = now;
        return self.avail;
    }

    pub fn lastStats(self: *Llm) Stats {
        self.mu.lock();
        defer self.mu.unlock();
        return self.stats;
    }

    pub fn isLoaded(self: *Llm) bool {
        self.mu.lock();
        defer self.mu.unlock();
        return self.model != null;
    }

    fn threads(self: *Llm) i32 {
        if (self.settings.threads > 0) return self.settings.threads;
        const n = std.Thread.getCpuCount() catch 4;
        return @intCast(std.math.clamp(n / 2, 1, 8));
    }

    /// Load the model if needed (run_mu held).
    fn ensureLoaded(self: *Llm) openai.Error!void {
        if (self.model != null and self.ctx != null) return;
        const path = findModel(self.a, self.settings.model) orelse return error.Offline;
        defer self.a.free(path);
        const t0 = std.time.milliTimestamp();
        backendInit();
        const pathz = try self.a.dupeZ(u8, path);
        defer self.a.free(pathz);
        var mp = c.llama_model_default_params();
        mp.n_gpu_layers = 0;
        const model = c.llama_model_load_from_file(pathz.ptr, mp) orelse return error.BadResponse;
        var cp = c.llama_context_default_params();
        cp.n_ctx = self.settings.context;
        cp.n_batch = 512;
        cp.n_ubatch = 512;
        cp.n_threads = self.threads();
        cp.n_threads_batch = self.threads();
        const ctx = c.llama_init_from_model(model, cp) orelse {
            c.llama_model_free(model);
            return error.OutOfMemory;
        };
        c.llama_set_abort_callback(ctx, abortCb, self);
        self.mu.lock();
        self.model = model;
        self.ctx = ctx;
        self.stats.load_ms = @intCast(std.time.milliTimestamp() - t0);
        self.mu.unlock();
        self.startReaper();
    }

    fn unloadLocked(self: *Llm) void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.ctx) |x| c.llama_free(x);
        if (self.model) |m| c.llama_model_free(m);
        self.ctx = null;
        self.model = null;
    }

    /// Free the model now (tests, config off).
    pub fn unload(self: *Llm) void {
        self.run_mu.lock();
        defer self.run_mu.unlock();
        self.unloadLocked();
    }

    fn startReaper(self: *Llm) void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.reaper != null) return;
        self.reaper = std.Thread.spawn(.{}, reap, .{self}) catch null;
    }

    /// Frees the model after idle_unload_s without a request.
    fn reap(self: *Llm) void {
        self.mu.lock();
        defer self.mu.unlock();
        while (!self.quit) {
            const idle_ms: i64 = @as(i64, self.settings.idle_unload_s) * 1000;
            const now = std.time.milliTimestamp();
            if (self.model != null and !self.busy and idle_ms > 0 and now - self.last_use_ms >= idle_ms) {
                // Take run_mu without holding mu (lock order: run_mu, then mu).
                self.mu.unlock();
                if (self.run_mu.tryLock()) {
                    self.mu.lock();
                    const still_idle = !self.busy and std.time.milliTimestamp() - self.last_use_ms >= idle_ms;
                    self.mu.unlock();
                    if (still_idle) self.unloadLocked();
                    self.run_mu.unlock();
                }
                self.mu.lock();
                continue;
            }
            const wait_ms: i64 = if (self.model == null or idle_ms == 0) 60_000 else @max(100, idle_ms - (now - self.last_use_ms));
            self.cond.timedWait(&self.mu, @as(u64, @intCast(wait_ms)) * std.time.ns_per_ms) catch {};
        }
    }

    fn abortCb(data: ?*anyopaque) callconv(.C) bool {
        const self: *Llm = @ptrCast(@alignCast(data orelse return false));
        const cancel = @atomicLoad(?*openai.Cancel, &self.abort_cancel, .acquire) orelse return false;
        return cancel.isCancelled();
    }

    /// Run one chat request, streaming text to sink. Blocks the calling
    /// (worker) thread; never call it from the UI thread.
    pub fn generate(self: *Llm, messages: []const openai.Message, max_tokens: u32, cancel: *openai.Cancel, sink: Sink) openai.Error!void {
        self.run_mu.lock();
        defer self.run_mu.unlock();
        if (cancel.isCancelled()) return error.Cancelled;
        {
            self.mu.lock();
            defer self.mu.unlock();
            switch (self.availabilityLocked()) {
                .ready => {},
                else => return error.Offline,
            }
            self.busy = true;
        }
        defer {
            self.mu.lock();
            self.busy = false;
            self.last_use_ms = std.time.milliTimestamp();
            self.cond.signal();
            self.mu.unlock();
        }
        try self.ensureLoaded();
        @atomicStore(?*openai.Cancel, &self.abort_cancel, cancel, .release);
        defer @atomicStore(?*openai.Cancel, &self.abort_cancel, null, .release);
        var st = Stats{ .load_ms = self.stats.load_ms };
        defer {
            self.mu.lock();
            self.stats = st;
            self.mu.unlock();
        }
        try self.run(messages, max_tokens, cancel, sink, &st);
    }

    fn run(self: *Llm, messages: []const openai.Message, max_tokens: u32, cancel: *openai.Cancel, sink: Sink, st: *Stats) openai.Error!void {
        const a = self.a;
        const model = self.model.?;
        const ctx = self.ctx.?;
        const vocab = c.llama_model_get_vocab(model);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const aa = arena.allocator();

        const prompt = try formatPrompt(aa, model, messages);
        var tokens = try tokenize(aa, vocab, prompt);
        const n_ctx: usize = c.llama_n_ctx(ctx);
        const budget: usize = @min(@as(usize, max_tokens), n_ctx / 2);
        if (tokens.len + budget + 4 > n_ctx) tokens = tokens[tokens.len - (n_ctx - budget - 4) ..];
        st.prompt_tokens = @intCast(tokens.len);

        c.llama_memory_clear(c.llama_get_memory(ctx), true);
        const t0 = std.time.milliTimestamp();
        var i: usize = 0;
        while (i < tokens.len) {
            const n = @min(512, tokens.len - i);
            if (c.llama_decode(ctx, c.llama_batch_get_one(tokens[i..].ptr, @intCast(n))) != 0) {
                return if (cancel.isCancelled()) error.Cancelled else error.BadResponse;
            }
            i += n;
        }
        const t1 = std.time.milliTimestamp();
        st.prompt_ms = @intCast(t1 - t0);

        const chain = c.llama_sampler_chain_init(c.llama_sampler_chain_default_params()) orelse return error.OutOfMemory;
        defer c.llama_sampler_free(chain);
        c.llama_sampler_chain_add(chain, c.llama_sampler_init_top_k(40));
        c.llama_sampler_chain_add(chain, c.llama_sampler_init_top_p(0.9, 1));
        c.llama_sampler_chain_add(chain, c.llama_sampler_init_temp(0.2));
        c.llama_sampler_chain_add(chain, c.llama_sampler_init_dist(@truncate(@as(u64, @bitCast(std.time.milliTimestamp())))));

        var utf8 = Utf8Joiner{};
        var piece: [256]u8 = undefined;
        var produced: u32 = 0;
        while (produced < budget) {
            if (cancel.isCancelled()) return error.Cancelled;
            var tok: c.llama_token = c.llama_sampler_sample(chain, ctx, -1);
            if (c.llama_vocab_is_eog(vocab, tok)) break;
            produced += 1;
            if (produced == 1) st.first_token_ms = @intCast(std.time.milliTimestamp() - t0);
            const n = c.llama_token_to_piece(vocab, tok, &piece, piece.len, 0, false);
            if (n > 0) {
                const out = utf8.feed(piece[0..@intCast(n)]);
                if (out.len > 0 and !sink.onDelta(sink.ctx, out)) break;
            }
            if (c.llama_decode(ctx, c.llama_batch_get_one(&tok, 1)) != 0) {
                return if (cancel.isCancelled()) error.Cancelled else error.BadResponse;
            }
        }
        const rest = utf8.flush();
        if (rest.len > 0) _ = sink.onDelta(sink.ctx, rest);
        st.gen_tokens = produced;
        st.gen_ms = @intCast(std.time.milliTimestamp() - t1);
    }
};

var backend_once = std.once(backendInitOnce);

fn backendInitOnce() void {
    c.llama_log_set(quietLog, null);
    c.llama_backend_init();
}

fn backendInit() void {
    backend_once.call();
}

fn quietLog(level: c.ggml_log_level, text: [*c]const u8, data: ?*anyopaque) callconv(.C) void {
    _ = data;
    if (level == c.GGML_LOG_LEVEL_ERROR and env_mod.get("DT_AI_DEBUG") != null) std.debug.print("llama: {s}", .{text});
}

/// The model's own chat template (Qwen uses ChatML), applied by llama.cpp.
fn formatPrompt(a: std.mem.Allocator, model: *c.llama_model, messages: []const openai.Message) ![]u8 {
    const msgs = try a.alloc(c.llama_chat_message, messages.len);
    for (messages, msgs) |m, *dst| dst.* = .{ .role = (try a.dupeZ(u8, m.role)).ptr, .content = (try a.dupeZ(u8, m.content)).ptr };
    const tmpl = c.llama_model_chat_template(model, null);
    var total: usize = 0;
    for (messages) |m| total += m.content.len + 64;
    var buf = try a.alloc(u8, total + 256);
    var n = c.llama_chat_apply_template(tmpl, msgs.ptr, msgs.len, true, buf.ptr, @intCast(buf.len));
    if (n < 0) return chatml(a, messages);
    if (@as(usize, @intCast(n)) > buf.len) {
        buf = try a.alloc(u8, @intCast(n));
        n = c.llama_chat_apply_template(tmpl, msgs.ptr, msgs.len, true, buf.ptr, @intCast(buf.len));
        if (n < 0) return chatml(a, messages);
    }
    return buf[0..@intCast(n)];
}

/// Fallback when the GGUF has no template llama.cpp knows.
fn chatml(a: std.mem.Allocator, messages: []const openai.Message) ![]u8 {
    var out = std.ArrayList(u8).init(a);
    for (messages) |m| try out.writer().print("<|im_start|>{s}\n{s}<|im_end|>\n", .{ m.role, m.content });
    try out.appendSlice("<|im_start|>assistant\n");
    return out.toOwnedSlice();
}

fn tokenize(a: std.mem.Allocator, vocab: ?*const c.llama_vocab, text: []const u8) ![]c.llama_token {
    var toks = try a.alloc(c.llama_token, text.len + 16);
    var n = c.llama_tokenize(vocab, text.ptr, @intCast(text.len), toks.ptr, @intCast(toks.len), true, true);
    if (n < 0) {
        toks = try a.alloc(c.llama_token, @intCast(-n));
        n = c.llama_tokenize(vocab, text.ptr, @intCast(text.len), toks.ptr, @intCast(toks.len), true, true);
        if (n < 0) return error.BadResponse;
    }
    return toks[0..@intCast(n)];
}

/// Token pieces can split a UTF-8 character; hold the tail until complete.
pub const Utf8Joiner = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,
    out: [512]u8 = undefined,

    pub fn feed(self: *Utf8Joiner, bytes: []const u8) []const u8 {
        const n = @min(bytes.len, self.buf.len - self.len);
        @memcpy(self.buf[self.len..][0..n], bytes[0..n]);
        self.len += n;
        // Find the end of the last complete sequence.
        var end = self.len;
        var back: usize = 0;
        while (back < 4 and back < self.len) : (back += 1) {
            const b = self.buf[self.len - 1 - back];
            if (b & 0xC0 != 0x80) {
                const need: usize = if (b < 0x80) 1 else if (b & 0xE0 == 0xC0) 2 else if (b & 0xF0 == 0xE0) 3 else if (b & 0xF8 == 0xF0) 4 else 1;
                if (back + 1 < need) end = self.len - 1 - back;
                break;
            }
        }
        @memcpy(self.out[0..end], self.buf[0..end]);
        std.mem.copyForwards(u8, self.buf[0 .. self.len - end], self.buf[end..self.len]);
        self.len -= end;
        return self.out[0..end];
    }

    pub fn flush(self: *Utf8Joiner) []const u8 {
        @memcpy(self.out[0..self.len], self.buf[0..self.len]);
        const n = self.len;
        self.len = 0;
        return self.out[0..n];
    }
};

var shared_llm: ?*Llm = null;
var shared_mu: std.Thread.Mutex = .{};

/// The process-wide model (created on first use, lives until exit).
pub fn shared() *Llm {
    shared_mu.lock();
    defer shared_mu.unlock();
    if (shared_llm) |l| return l;
    const l = std.heap.page_allocator.create(Llm) catch @panic("oom");
    l.* = Llm.init(std.heap.page_allocator);
    shared_llm = l;
    return l;
}

// ------------------------------------------------------------------ download

pub const Download = struct {
    pub const State = enum(u8) { idle, running, done, failed };

    mu: std.Thread.Mutex = .{},
    state: State = .idle,
    done_bytes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    total_bytes: u64 = model_size,
    err_buf: [128]u8 = undefined,
    err_len: usize = 0,
    thread: ?std.Thread = null,
    /// A failed download is retried at most once a minute.
    failed_at_ms: i64 = 0,

    /// 0..100, or null when no download is running.
    pub fn percent(self: *Download) ?u8 {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.state != .running) return null;
        const done = self.done_bytes.load(.monotonic);
        return @intCast(@min(99, done * 100 / @max(1, self.total_bytes)));
    }

    pub fn getState(self: *Download) State {
        self.mu.lock();
        defer self.mu.unlock();
        return self.state;
    }

    pub fn errorText(self: *Download) []const u8 {
        self.mu.lock();
        defer self.mu.unlock();
        return self.err_buf[0..self.err_len];
    }

    fn setError(self: *Download, msg: []const u8) void {
        self.mu.lock();
        defer self.mu.unlock();
        const n = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..n], msg[0..n]);
        self.err_len = n;
        self.state = .failed;
        self.failed_at_ms = std.time.milliTimestamp();
    }

    /// Start a background download to dest unless one is running or done.
    pub fn startBackground(self: *Download, url: []const u8, dest: []const u8, sha256_hex: []const u8) bool {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.state == .running or self.state == .done) return false;
        if (self.state == .failed and std.time.milliTimestamp() - self.failed_at_ms < 60_000) return false;
        const a = std.heap.page_allocator;
        const job = Job.create(a, url, dest, sha256_hex) catch return false;
        self.state = .running;
        self.done_bytes.store(0, .monotonic);
        self.thread = std.Thread.spawn(.{}, runJob, .{ self, job }) catch {
            job.destroy();
            self.state = .idle;
            return false;
        };
        self.thread.?.detach();
        self.thread = null;
        return true;
    }

    const Job = struct {
        a: std.mem.Allocator,
        url: []u8,
        dest: []u8,
        sha: []u8,

        fn create(a: std.mem.Allocator, url: []const u8, dest: []const u8, sha: []const u8) !*Job {
            const j = try a.create(Job);
            j.* = .{ .a = a, .url = try a.dupe(u8, url), .dest = try a.dupe(u8, dest), .sha = try a.dupe(u8, sha) };
            return j;
        }

        fn destroy(j: *Job) void {
            j.a.free(j.url);
            j.a.free(j.dest);
            j.a.free(j.sha);
            j.a.destroy(j);
        }
    };

    fn runJob(self: *Download, job: *Job) void {
        defer job.destroy();
        self.fetch(job.a, job.url, job.dest, job.sha, null) catch |e| {
            self.setError(@errorName(e));
            return;
        };
        self.mu.lock();
        self.state = .done;
        self.mu.unlock();
    }

    /// Download url to dest (via dest.part), checking size and SHA-256.
    /// progress, when set, is called with (done, total) about every 1%.
    /// Blocks; --ai-setup calls it directly, the GUI via startBackground.
    pub fn fetch(self: *Download, a: std.mem.Allocator, url: []const u8, dest: []const u8, sha256_hex: []const u8, progress: ?*const fn (done: u64, total: u64) void) !void {
        if (std.fs.path.dirname(dest)) |dir| try std.fs.cwd().makePath(dir);
        const part = try std.fmt.allocPrint(a, "{s}.part", .{dest});
        defer a.free(part);
        var client = std.http.Client{ .allocator = a };
        defer client.deinit();
        if (std.mem.startsWith(u8, url, "https://")) {
            const certs = @import("../share/certs.zig");
            certs.scan(&client.ca_bundle, a) catch return error.NoCertificates;
            client.next_https_rescan_certs = false;
        }
        var header_buf: [32 * 1024]u8 = undefined;
        const uri = try std.Uri.parse(url);
        var req = try client.open(.GET, uri, .{ .server_header_buffer = &header_buf, .redirect_behavior = @enumFromInt(5), .keep_alive = false });
        defer req.deinit();
        try req.send();
        try req.wait();
        if (req.response.status != .ok) return error.HttpStatus;
        if (req.response.content_length) |len| {
            self.mu.lock();
            self.total_bytes = len;
            self.mu.unlock();
        }
        const total = self.total_bytes;
        const file = try std.fs.cwd().createFile(part, .{ .truncate = true });
        var file_closed = false;
        defer if (!file_closed) file.close();
        errdefer std.fs.cwd().deleteFile(part) catch {};
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        var buf: [64 * 1024]u8 = undefined;
        var done: u64 = 0;
        var last_pct: u64 = 101;
        while (true) {
            const n = try req.reader().read(&buf);
            if (n == 0) break;
            hasher.update(buf[0..n]);
            try file.writeAll(buf[0..n]);
            done += n;
            self.done_bytes.store(done, .monotonic);
            const pct = done * 100 / @max(1, total);
            if (pct != last_pct) {
                last_pct = pct;
                if (progress) |p| p(done, total);
            }
        }
        file.close();
        file_closed = true;
        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        const hex = std.fmt.bytesToHex(digest, .lower);
        if (!std.ascii.eqlIgnoreCase(&hex, sha256_hex)) return error.ChecksumMismatch;
        try std.fs.cwd().rename(part, dest);
    }
};

var shared_dl: Download = .{};

/// The process-wide model download.
pub fn download() *Download {
    return &shared_dl;
}

/// Start downloading the model in the background if it is missing, the
/// user allows it, and nothing is running. Returns true if it started.
pub fn ensureDownloadStarted(llm: *Llm) bool {
    llm.mu.lock();
    const s = llm.settings;
    llm.mu.unlock();
    if (!s.enabled or !s.auto_download or s.model.len > 0 or !cpuSupported()) return false;
    if (llm.availability() != .missing) return false;
    const dest = userModelPath(std.heap.page_allocator) catch return false;
    defer std.heap.page_allocator.free(dest);
    return download().startBackground(model_url, dest, model_sha256);
}

// ------------------------------------------------------------------ tests

const t = std.testing;

test "builtin: utf-8 joiner holds split characters" {
    var j = Utf8Joiner{};
    try t.expectEqualStrings("ab", j.feed("ab"));
    // "é" is C3 A9, split across two pieces.
    try t.expectEqualStrings("x", j.feed("x\xC3"));
    try t.expectEqualStrings("\xC3\xA9", j.feed("\xA9"));
    // A 4-byte emoji in three pieces.
    try t.expectEqualStrings("", j.feed("\xF0\x9F"));
    try t.expectEqualStrings("", j.feed("\x92"));
    try t.expectEqualStrings("\xF0\x9F\x92\x80!", j.feed("\x80!"));
    try t.expectEqualStrings("", j.flush());
}

test "builtin: data folder per platform and model search" {
    const d = try dataDir(t.allocator);
    defer t.allocator.free(d);
    try t.expect(std.mem.indexOf(u8, d, "death-terminal") != null);
    try t.expect(std.mem.endsWith(u8, d, "models"));
    // A configured path that does not exist is not replaced by a search.
    try t.expect(findModel(t.allocator, "/nonexistent/dt-model.gguf") == null);
    try t.expect(model_url.len > 0 and std.mem.endsWith(u8, model_url, model_file));
    try t.expectEqual(@as(usize, 64), model_sha256.len);
}

test "builtin: cpu check runs" {
    // The box and CI runners have AVX2; the point is that it does not crash.
    _ = cpuSupported();
    if (builtin.cpu.arch == .aarch64) try t.expect(cpuSupported());
}

test "builtin: availability without a model, and disabled" {
    var l = Llm.init(t.allocator);
    defer l.deinit();
    l.configure(.{ .model = "/nonexistent/dt-model.gguf" });
    try t.expectEqual(Availability.missing, l.availability());
    var cancel = openai.Cancel{};
    const S = struct {
        fn on(_: *anyopaque, _: []const u8) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    try t.expectError(error.Offline, l.generate(&.{.{ .role = "user", .content = "hi" }}, 8, &cancel, .{ .ctx = &dummy, .onDelta = S.on }));
    l.configure(.{ .enabled = false });
    try t.expectEqual(Availability.disabled, l.availability());
}

test "builtin: download checks the SHA-256 and reports progress" {
    const mock = @import("mock_server.zig");
    const body = "pretend this is a model file";
    const replies = [_]mock.Reply{
        .{ .content_type = "application/octet-stream", .chunks = &.{body} },
        .{ .content_type = "application/octet-stream", .chunks = &.{body} },
    };
    const srv = try mock.MockServer.start(t.allocator, &replies);
    defer srv.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(dir);
    const dest = try std.fs.path.join(t.allocator, &.{ dir, "m.gguf" });
    defer t.allocator.free(dest);
    const url = try std.fmt.allocPrint(t.allocator, "http://127.0.0.1:{d}/m.gguf", .{srv.port});
    defer t.allocator.free(url);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &digest, .{});
    const good = std.fmt.bytesToHex(digest, .lower);
    var dl = Download{};
    // Wrong checksum: no file is left behind.
    try t.expectError(error.ChecksumMismatch, dl.fetch(t.allocator, url, dest, "00" ** 32, null));
    try t.expectError(error.FileNotFound, std.fs.cwd().access(dest, .{}));
    const P = struct {
        var calls: usize = 0;
        fn on(done: u64, total: u64) void {
            _ = .{ done, total };
            calls += 1;
        }
    };
    try dl.fetch(t.allocator, url, dest, &good, P.on);
    try t.expect(P.calls > 0);
    const got = try std.fs.cwd().readFileAlloc(t.allocator, dest, 1024);
    defer t.allocator.free(got);
    try t.expectEqualStrings(body, got);
}

test "builtin: live generation on the real model (DT_LIVE_MODEL=path)" {
    const path = env_mod.get("DT_LIVE_MODEL") orelse return error.SkipZigTest;
    var l = Llm.init(t.allocator);
    defer l.deinit();
    l.configure(.{ .model = path, .idle_unload_s = 1 });
    try t.expectEqual(Availability.ready, l.availability());
    const Out = struct {
        buf: std.ArrayList(u8),
        deltas: usize = 0,
        fn on(ctx: *anyopaque, text: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.buf.appendSlice(text) catch return false;
            self.deltas += 1;
            return true;
        }
    };
    const msgs = [_]openai.Message{
        .{ .role = "system", .content = "You complete shell commands. Reply with one command only, no prose." },
        .{ .role = "user", .content = "List every file in this folder, hidden ones too, with sizes." },
    };
    var cancel = openai.Cancel{};
    for (0..2) |round| {
        var out = Out{ .buf = std.ArrayList(u8).init(t.allocator) };
        defer out.buf.deinit();
        try l.generate(&msgs, 64, &cancel, .{ .ctx = &out, .onDelta = Out.on });
        const s = l.lastStats();
        std.debug.print("\nbuilt-in round {d}: load {d} ms, prompt {d} tok in {d} ms, first token {d} ms, {d} tok in {d} ms = {d:.1} tok/s\n  -> {s}\n", .{ round, s.load_ms, s.prompt_tokens, s.prompt_ms, s.first_token_ms, s.gen_tokens, s.gen_ms, s.tokensPerSecond(), out.buf.items });
        try t.expect(out.buf.items.len > 0);
        try t.expect(out.deltas > 1);
    }
    // Cancel stops a long answer quickly.
    const long = [_]openai.Message{.{ .role = "user", .content = "Write a long essay about the history of Unix." }};
    var out = Out{ .buf = std.ArrayList(u8).init(t.allocator) };
    defer out.buf.deinit();
    const Stopper = struct {
        fn run(cn: *openai.Cancel) void {
            std.time.sleep(300 * std.time.ns_per_ms);
            cn.cancel();
        }
    };
    var c2 = openai.Cancel{};
    const th = try std.Thread.spawn(.{}, Stopper.run, .{&c2});
    const t0 = std.time.milliTimestamp();
    const r = l.generate(&long, 2000, &c2, .{ .ctx = &out, .onDelta = Out.on });
    th.join();
    try t.expectError(error.Cancelled, r);
    try t.expect(std.time.milliTimestamp() - t0 < 2000);
    // Idle unload.
    try t.expect(l.isLoaded());
    std.time.sleep(1600 * std.time.ns_per_ms);
    try t.expect(!l.isLoaded());
}
