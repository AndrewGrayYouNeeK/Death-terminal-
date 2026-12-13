//! Glue between the terminal, the UI and the AI engine: decides when to
//! ask for a suggestion (after a typing pause, at a prompt), turns replies
//! into ghost text, runs "explain last error" and keeps the status tag.

const std = @import("std");
const env_mod = @import("../platform/env.zig");
const io = @import("../platform/io.zig");
const posix = std.posix;
const terminal = @import("../terminal/terminal.zig");
const config = @import("../config/config.zig");
const ui_mod = @import("ui.zig");
const engine_mod = @import("../ai/engine.zig");
const openai = @import("../ai/openai.zig");
const context = @import("../ai/context.zig");
const ask = @import("../ai/ask.zig");
const ghost_explain = @import("../ghost/explain.zig");
const doctor = @import("../ai/doctor.zig");
const redact = @import("../ai/redact.zig");
const local = @import("../ai/local.zig");
const builtin_ai = @import("../ai/builtin.zig");
const si = terminal.shell_integration;

const Terminal = terminal.Terminal;
const Ui = ui_mod.Ui;
const Engine = engine_mod.Engine;

pub const Settings = struct {
    enabled: bool = true,
    endpoint: []const u8 = "http://localhost:11434/v1",
    model: []const u8 = "",
    api_key_env: []const u8 = "",
    reasoning: []const u8 = "",
    timeout_ms: u32 = 5000,
    debounce_ms: u32 = 300,
    max_tokens: u16 = 64,
    explain_max_tokens: u16 = 400,
    history: u16 = 5,
    output_lines: u16 = 20,
    /// Ask the Output (Ctrl+Shift+Q). `ask_max_lines` is the tail sent.
    ask_enabled: bool = true,
    ask_max_lines: u16 = 200,
    /// Offline fallback (see engine.Options.fallback_endpoint).
    local_fallback: bool = true,
    local_endpoint: []const u8 = local.default_endpoint,
    local_model: []const u8 = doctor.default_model,
    /// Off by default so tests never spawn a server; the app turns it on.
    local_autostart: bool = false,
    /// Built-in model (llama.cpp in-process). Off by default so tests
    /// never load a model or start a download; the app turns it on.
    builtin_enabled: bool = false,
    builtin: builtin_ai.Settings = .{},
    /// Shell program for the context ("" = $SHELL).
    shell: []const u8 = "",
    /// "user@host" when the terminal runs an SSH session (see context.zig).
    remote: []const u8 = "",

    pub fn fromConfig(cfg: *const config.Config) Settings {
        return .{
            .enabled = cfg.ai_enabled,
            .endpoint = cfg.ai_endpoint,
            .model = cfg.ai_model,
            .api_key_env = cfg.ai_api_key_env,
            .reasoning = cfg.ai_reasoning,
            .timeout_ms = cfg.ai_timeout_ms,
            .debounce_ms = cfg.ai_debounce_ms,
            .max_tokens = cfg.ai_max_tokens,
            .explain_max_tokens = cfg.ai_explain_max_tokens,
            .history = cfg.ai_history,
            .output_lines = cfg.ai_output_lines,
            .ask_enabled = cfg.ai_ask_enabled,
            .ask_max_lines = cfg.ai_ask_max_lines,
            .local_fallback = cfg.ai_local_fallback,
            .local_endpoint = cfg.ai_local_endpoint,
            .local_model = cfg.ai_local_model,
            .local_autostart = cfg.ai_local_autostart,
            .builtin_enabled = cfg.ai_builtin_enabled,
            .builtin = .{
                .enabled = cfg.ai_builtin_enabled,
                .model = cfg.ai_builtin_model,
                .threads = cfg.ai_builtin_threads,
                .context = cfg.ai_builtin_context,
                .idle_unload_s = cfg.ai_builtin_idle_s,
                .auto_download = cfg.ai_builtin_auto_download,
            },
            .shell = cfg.shell_program,
        };
    }

    fn engineOptions(self: Settings) engine_mod.Options {
        return .{
            .endpoint = self.endpoint,
            .model = self.model,
            .api_key_env = self.api_key_env,
            .reasoning = self.reasoning,
            .timeout_ms = self.timeout_ms,
            .fallback_endpoint = if (self.local_fallback) self.local_endpoint else "",
            .fallback_model = self.local_model,
            .local_min_timeout_ms = local_min_timeout_ms,
            .autostart_ollama = self.local_autostart,
            .builtin = if (self.builtin_enabled) builtinHook() else null,
        };
    }

    fn usesBuiltin(self: Settings) bool {
        return self.builtin_enabled and builtin_ai.cpuSupported();
    }

    /// Endpoint and model the offline hint talks about: the local server
    /// when it backs up a remote endpoint.
    fn hintTarget(self: Settings) struct { endpoint: []const u8, model: []const u8 } {
        if (self.local_fallback and !local.isLocal(self.endpoint)) return .{ .endpoint = self.local_endpoint, .model = self.local_model };
        return .{ .endpoint = self.endpoint, .model = self.model };
    }
};

/// The process-wide built-in model, as the engine sees it.
fn builtinHook() engine_mod.Builtin {
    const H = struct {
        fn llm(ctx: *anyopaque) *builtin_ai.Llm {
            return @ptrCast(@alignCast(ctx));
        }
        fn ready(ctx: *anyopaque) bool {
            return llm(ctx).availability() == .ready;
        }
        fn prepare(ctx: *anyopaque) void {
            _ = builtin_ai.ensureDownloadStarted(llm(ctx));
        }
        fn generate(ctx: *anyopaque, messages: []const openai.Message, max_tokens: u32, cancel: *openai.Cancel, sink_ctx: *anyopaque, on_delta: *const fn (*anyopaque, []const u8) bool) openai.Error!void {
            return llm(ctx).generate(messages, max_tokens, cancel, .{ .ctx = sink_ctx, .onDelta = on_delta });
        }
    };
    return .{ .ctx = builtin_ai.shared(), .ready = H.ready, .prepare = H.prepare, .generate = H.generate };
}

/// A cold local model load (first request after start) takes seconds.
const local_min_timeout_ms: u32 = 30_000;

/// Shortest input worth asking about.
const min_input = 2;

pub const Controller = struct {
    allocator: std.mem.Allocator,
    settings: Settings,
    engine: ?*Engine = null,
    /// When to ask for a suggestion (ms timestamp), after a typing pause.
    due_ms: ?i64 = null,
    suggest_gen: u64 = 0,
    /// Input and cursor position the outstanding suggestion is for.
    suggest_input: std.ArrayList(u8),
    suggest_anchor: ?si.Mark = null,
    explain_gen: u64 = 0,
    explain_title: std.ArrayList(u8),
    ask_gen: u64 = 0,
    ask_title: std.ArrayList(u8),
    ask_region: ?ask.Region = null,
    /// True while the ask bar is up, so a debounced suggestion cannot replace the request.
    ask_hold: bool = false,
    ask_active: bool = false,
    /// Ghost Run explanation. `onWake` stores it here so `take` cannot
    /// drop it before the overlay reads it. Not shown as the error notice.
    ghost_gen: u64 = 0,
    ghost_text: std.ArrayList(u8),
    ghost_done: bool = false,
    ghost_failed: bool = false,
    /// The AI walkthrough's question (`Kind.guide`). Same hand-off as the
    /// Ghost Run note: the popup reads `guideState`.
    guide_gen: u64 = 0,
    guide_text: std.ArrayList(u8),
    guide_done: bool = false,
    guide_failed: bool = false,
    /// True from submit until that request finishes. The engine status stays
    /// `.ready` while a request is in flight, so the label needs these.
    explain_pending: bool = false,
    summary_pending: bool = false,
    /// Backing for the "AI: downloading N%" label.
    label_buf: [32]u8 = undefined,
    /// The first offline failure explains itself once. Later failures keep the badge only.
    offline_hinted: bool = false,
    /// Plugins' `ai_suggestion` hook (set by the event loop).
    filter: ?Filter = null,
    /// Time Travel one-line summaries (`Kind.summarize`). The callback
    /// runs while `text` is still alive.
    on_summary: ?SummaryFn = null,
    summary_ctx: ?*anyopaque = null,
    summary_for: u64 = 0,
    summary_gen: u64 = 0,
    /// `text == null` stops speech. A slice is a finished answer (not ghost text).
    on_answer: ?AnswerFn = null,
    answer_ctx: ?*anyopaque = null,

    pub const SummaryFn = *const fn (ctx: *anyopaque, id: u64, text: []const u8, done: bool, failed: bool) void;
    pub const AnswerFn = *const fn (ctx: *anyopaque, text: ?[]const u8) void;

    fn noteAnswer(self: *Controller, text: ?[]const u8) void {
        const cb = self.on_answer orelse return;
        const ctx = self.answer_ctx orelse return;
        cb(ctx, text);
    }

    pub fn suggesting(self: *const Controller) bool {
        return self.suggest_anchor != null;
    }

    pub fn submitSummary(self: *Controller, messages: []const openai.Message) !u64 {
        const e = self.engine orelse return error.NoEngine;
        self.noteAnswer(null);
        const gen = try e.submit(.summarize, messages, 48, 1);
        self.summary_gen = gen;
        self.summary_pending = true;
        return gen;
    }

    pub const FilterResult = union(enum) {
        keep,
        drop,
        /// Replacement full command line (owned by the controller's allocator).
        replace: []u8,
    };
    pub const Filter = struct {
        ctx: *anyopaque,
        /// `text` = the whole suggested command line, `input` = what was typed.
        run: *const fn (ctx: *anyopaque, text: []const u8, input: []const u8) FilterResult,
        active: *const fn (ctx: *anyopaque) bool,
    };

    pub fn init(allocator: std.mem.Allocator, settings: Settings) Controller {
        var self = Controller{
            .allocator = allocator,
            .settings = settings,
            .suggest_input = std.ArrayList(u8).init(allocator),
            .explain_title = std.ArrayList(u8).init(allocator),
            .ask_title = std.ArrayList(u8).init(allocator),
            .ghost_text = std.ArrayList(u8).init(allocator),
            .guide_text = std.ArrayList(u8).init(allocator),
        };
        self.startEngine();
        return self;
    }

    pub fn deinit(self: *Controller) void {
        if (self.engine) |e| e.deinit();
        self.suggest_input.deinit();
        self.explain_title.deinit();
        self.ask_title.deinit();
        self.freeAskRegion();
        self.ghost_text.deinit();
        self.guide_text.deinit();
    }

    fn startEngine(self: *Controller) void {
        if (self.settings.builtin_enabled) builtin_ai.shared().configure(self.settings.builtin);
        if (!self.settings.enabled) return;
        self.engine = Engine.init(self.allocator, self.settings.engineOptions()) catch |err| blk: {
            std.debug.print("ai: cannot start the worker ({s}); suggestions off\n", .{@errorName(err)});
            break :blk null;
        };
    }

    /// Config reload. `settings` slices must outlive the controller's use
    /// (they point into the live config).
    pub fn applySettings(self: *Controller, ui: *Ui, settings: Settings) void {
        const was = self.settings;
        self.settings = settings;
        if (!settings.enabled) {
            self.ask_hold = false;
            self.ask_active = false;
            self.ask_gen = 0;
            self.freeAskRegion();
            ui.closeAsk();
            if (self.engine) |e| e.deinit();
            self.engine = null;
            ui.clearGhost();
            self.explain_pending = false;
            self.summary_pending = false;
            self.ghost_gen = 0;
            self.ghost_done = true;
            self.ghost_failed = true;
            self.suggest_anchor = null;
            _ = self.publishStatus(ui);
            return;
        }
        if (!settings.ask_enabled and ui.askIsOpen()) self.cancelAsk(ui);
        if (self.engine) |e| {
            if (!std.mem.eql(u8, was.endpoint, settings.endpoint) or !std.mem.eql(u8, was.model, settings.model) or
                !std.mem.eql(u8, was.api_key_env, settings.api_key_env) or !std.mem.eql(u8, was.reasoning, settings.reasoning) or
                was.timeout_ms != settings.timeout_ms or was.local_fallback != settings.local_fallback or
                was.local_autostart != settings.local_autostart or !std.mem.eql(u8, was.local_endpoint, settings.local_endpoint) or
                !std.mem.eql(u8, was.local_model, settings.local_model))
            {
                if (settings.builtin_enabled) builtin_ai.shared().configure(settings.builtin);
                e.setOptions(settings.engineOptions()) catch {};
            }
        } else self.startEngine();
        _ = self.publishStatus(ui);
    }

    pub fn wakeFd(self: *const Controller) io.Fd {
        return if (self.engine) |e| e.wakeFd() else io.none;
    }

    /// Milliseconds until `tick` has work (for the poll timeout).
    pub fn timeout(self: *const Controller, now_ms: i64) ?i64 {
        const d = self.due_ms orelse return null;
        return @max(0, d - now_ms);
    }

    /// The user sent `bytes` (typed text) to the shell.
    pub fn onTyped(self: *Controller, ui: *Ui, term: *const Terminal, bytes: []const u8, now_ms: i64) void {
        if (ui.askIsOpen()) return;
        if (self.engine == null) return;
        // Typing along the ghost text keeps it; no new request needed.
        if (ui.ghostTyped(term, bytes)) {
            self.due_ms = null;
            return;
        }
        self.onKeystroke(ui, now_ms);
    }

    /// Any other key sent to the shell (arrows, backspace, Enter, ...):
    /// the old suggestion is stale.
    pub fn onKeystroke(self: *Controller, ui: *Ui, now_ms: i64) void {
        if (ui.askIsOpen()) return;
        const e = self.engine orelse return;
        ui.clearGhost();
        if (self.suggest_anchor != null) e.cancelAll();
        self.suggest_anchor = null;
        self.due_ms = now_ms + self.settings.debounce_ms;
    }

    /// A suggestion was accepted: nothing to ask until the next keystroke.
    pub fn onAccepted(self: *Controller) void {
        self.due_ms = null;
        self.suggest_anchor = null;
    }

    /// Fire the debounced request when due. Returns whether the UI changed.
    pub fn tick(self: *Controller, term: *const Terminal, now_ms: i64) void {
        const d = self.due_ms orelse return;
        if (now_ms < d) return;
        self.due_ms = null;
        self.requestSuggestion(term) catch |err| std.log.debug("ai: suggestion request failed: {s}", .{@errorName(err)});
    }

    fn shellName(self: *const Controller) []const u8 {
        if (self.settings.shell.len > 0) return self.settings.shell;
        return env_mod.get("SHELL") orelse "sh";
    }

    fn baseContext(self: *const Controller, arena: std.mem.Allocator, term: *const Terminal, input: []const u8) !context.Context {
        var cwd: []const u8 = "";
        if (term.cwd_uri.len > 0) {
            const buf = try arena.alloc(u8, std.fs.max_path_bytes);
            cwd = si.cwdFromUri(term.cwd_uri, buf) orelse "";
        }
        const hist = term.shell.history.items;
        const n = @min(hist.len, self.settings.history);
        const items = try arena.alloc(context.HistoryItem, n);
        for (hist[hist.len - n ..], items) |h, *dst| dst.* = .{ .command = h.text, .exit_code = h.exit_code };
        const remote = self.settings.remote;
        return .{ .input = input, .cwd = cwd, .shell = if (remote.len > 0) "" else self.shellName(), .history = items, .remote = remote };
    }

    fn tailLines(text: []const u8, n: usize) []const u8 {
        if (n == 0) return "";
        var count: usize = 0;
        var i = text.len;
        while (i > 0) : (i -= 1) {
            if (text[i - 1] == '\n') {
                count += 1;
                if (count == n) return text[i..];
            }
        }
        return text;
    }

    fn requestSuggestion(self: *Controller, term: *const Terminal) !void {
        if (self.ask_hold) return;
        const e = self.engine orelse return;
        const input = (try term.currentInput(self.allocator)) orelse return;
        defer self.allocator.free(input);
        if (std.mem.trim(u8, input, " ").len < min_input) return;

        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var ctx = try self.baseContext(arena, term, input);
        if (term.shell.lastCommand()) |last| {
            ctx.output = tailLines(last.output, self.settings.output_lines);
        } else if (self.settings.output_lines > 0) {
            // No shell integration: the screen above the prompt row.
            const text = try term.recentText(arena, self.settings.output_lines + 1);
            const nl = std.mem.lastIndexOfScalar(u8, text, '\n') orelse 0;
            ctx.output = text[0..nl];
        }
        const msgs = try context.suggestMessages(arena, ctx);
        self.suggest_gen = try e.submit(.suggest, msgs, self.settings.max_tokens, context.max_alternatives);
        self.suggest_input.clearRetainingCapacity();
        try self.suggest_input.appendSlice(input);
        self.suggest_anchor = term.cursorMark();
    }

    /// "Explain/fix last error": ask about the most recent failed command
    /// (or, without shell integration, the visible output).
    pub fn explain(self: *Controller, ui: *Ui, term: *const Terminal, now_ms: i64) !void {
        if (ui.askIsOpen()) self.cancelAsk(ui);
        self.noteAnswer(null);
        const e = self.engine orelse {
            try ui.setNotice(.info, "AI is disabled (config.ai.enabled = false or --no-ai)", &.{}, 4000, now_ms);
            return;
        };
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const ctx = try self.baseContext(arena, term, "");

        var failed: context.HistoryItem = .{ .command = "(not recorded; see the output)" };
        var output: []const u8 = "";
        const hist = term.shell.history.items;
        var found: ?*const si.Command = null;
        var i = hist.len;
        while (i > 0) : (i -= 1) {
            const c = &hist[i - 1];
            if (c.exit_code != null and c.exit_code.? != 0) {
                found = c;
                break;
            }
        }
        if (found == null and hist.len > 0) found = &hist[hist.len - 1];
        if (found) |c| {
            failed = .{ .command = c.text, .exit_code = c.exit_code };
            output = tailLines(c.output, @max(self.settings.output_lines, 40));
        } else {
            output = try term.recentText(arena, 40);
        }
        const msgs = try context.explainMessages(arena, ctx, failed, output);
        self.explain_gen = try e.submit(.explain, msgs, self.settings.explain_max_tokens, 0);
        self.explain_pending = true;
        // A suggestion request was just cancelled by this one.
        self.suggest_anchor = null;
        ui.clearGhost();

        self.explain_title.clearRetainingCapacity();
        const w = self.explain_title.writer();
        if (found) |c| {
            const short = c.text[0..@min(c.text.len, 60)];
            try w.print("AI: why did `{s}{s}` fail", .{ short, if (c.text.len > 60) "\u{2026}" else "" });
            if (c.exit_code) |code| try w.print(" (exit {d})", .{code});
            try w.writeAll("?");
        } else try w.writeAll("AI: what went wrong here?");
        try ui.setAiNotice(self.explain_title.items, "thinking\u{2026}", now_ms);
    }

    /// Plain-English Ghost Run note. Does not use the "explain last error" notice.
    /// The command has not run. `impact` is the local read-only estimate.
    pub fn requestGhostExplain(self: *Controller, command: []const u8, impact: []const u8, cwd: []const u8) !void {
        const e = self.engine orelse return;
        self.noteAnswer(null);
        self.due_ms = null;
        self.suggest_anchor = null;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const msgs = try ghost_explain.messages(arena_state.allocator(), command, impact, cwd);
        self.ghost_text.clearRetainingCapacity();
        self.ghost_done = false;
        self.ghost_failed = false;
        self.ghost_gen = try e.submit(.ghost_explain, msgs, self.settings.explain_max_tokens, 6);
    }

    pub fn cancelGhostExplain(self: *Controller) void {
        self.noteAnswer(null);
        if (self.ghost_gen == 0) return;
        self.ghost_gen = 0;
        self.ghost_done = false;
        self.ghost_failed = false;
        self.ghost_text.clearRetainingCapacity();
        if (self.engine) |e| e.cancelAll();
    }

    pub const GhostExplain = struct {
        text: []const u8,
        done: bool,
        failed: bool,
    };

    pub fn ghostExplainState(self: *const Controller) GhostExplain {
        return .{ .text = self.ghost_text.items, .done = self.ghost_done, .failed = self.ghost_failed };
    }

    /// The engine signalled: collect streamed text. Returns whether the
    /// UI changed.
    pub fn onWake(self: *Controller, ui: *Ui, term: *const Terminal, now_ms: i64) !bool {
        const e = self.engine orelse return false;
        var changed = false;
        while (try e.take(self.allocator)) |u| {
            defer self.allocator.free(u.text);
            switch (u.kind) {
                .suggest => if (u.gen == self.suggest_gen) {
                    changed = try self.showSuggestion(ui, term, u) or changed;
                },
                .explain => if (u.gen == self.explain_gen) {
                    if (u.done or u.failed != null) self.explain_pending = false;
                    // Only while our answer is still the notice on screen.
                    if (ui.askIsOpen()) continue;
                    if (ui.notice == null or ui.notice.?.kind != .ai) continue;
                    if (u.failed) |_| {
                        var buf: [96]u8 = undefined;
                        const why = e.statusText(&buf);
                        var line_buf: [220]u8 = undefined;
                        const line = self.offlineLine(&line_buf, why);
                        try ui.setAiNotice(self.explain_title.items, line, now_ms);
                        self.offline_hinted = true;
                    } else {
                        if (u.done and u.text.len > 0) self.noteAnswer(u.text);
                        const body = if (u.done) u.text else try std.fmt.allocPrint(self.allocator, "{s}\u{2026}", .{u.text});
                        defer if (!u.done) self.allocator.free(body);
                        try ui.setAiNotice(self.explain_title.items, if (body.len > 0) body else "(no answer)", now_ms);
                    }
                    changed = true;
                },
                .ask => if (u.gen == self.ask_gen) {
                    changed = try self.onAskUpdate(ui, term, u, now_ms) or changed;
                },
                .ghost_explain => if (u.gen == self.ghost_gen and self.ghost_gen != 0) {
                    self.ghost_text.clearRetainingCapacity();
                    self.ghost_text.appendSlice(u.text) catch {};
                    self.ghost_done = u.done;
                    self.ghost_failed = u.failed != null;
                    if (u.done and u.failed == null and u.text.len > 0) self.noteAnswer(u.text);
                    changed = true;
                },
                .guide => if (u.gen == self.guide_gen and self.guide_gen != 0) {
                    self.guide_text.clearRetainingCapacity();
                    self.guide_text.appendSlice(u.text) catch {};
                    self.guide_done = u.done;
                    self.guide_failed = u.failed != null;
                    changed = true;
                },
                .summarize => if (u.gen == self.summary_gen) {
                    if (u.done or u.failed != null) self.summary_pending = false;
                    if (self.on_summary) |cb| if (self.summary_ctx) |ctx| {
                        cb(ctx, self.summary_for, u.text, u.done, u.failed != null);
                    };
                    if (u.done and u.failed == null and u.text.len > 0) self.noteAnswer(u.text);
                },
            }
        }
        changed = self.publishStatus(ui) or changed;
        return changed;
    }

    fn showSuggestion(self: *Controller, ui: *Ui, term: *const Terminal, u: engine_mod.Update) !bool {
        const anchor = self.suggest_anchor orelse return false;
        if (u.failed != null) {
            if (u.done) self.suggest_anchor = null;
            return false;
        }
        // Still exactly where we asked?
        if (!std.meta.eql(anchor, term.cursorMark())) return false;
        const filtering = if (self.filter) |f| f.active(f.ctx) else false;
        // Plugins see each suggestion once, complete.
        if (filtering and !u.done) return false;
        // While streaming, only complete lines count.
        const text = if (u.done) u.text else u.text[0 .. (std.mem.lastIndexOfScalar(u8, u.text, '\n') orelse return false) + 1];
        var list = try context.parseSuggestions(self.allocator, self.suggest_input.items, text, context.max_alternatives);
        if (filtering) list = try self.applyFilter(list);
        if (u.done and list.len == 0) self.suggest_anchor = null;
        if (list.len == 0) {
            context.freeSuggestions(self.allocator, list);
            return false;
        }
        // Keep the user's current pick if the list only grew.
        const keep = if (ui.ghost) |g| g.index else 0;
        try ui.setSuggestions(term, list);
        if (ui.ghost) |*g| g.index = @min(keep, g.alternatives.items.len - 1);
        if (u.done) self.suggest_anchor = null;
        return true;
    }

    /// Run each alternative through the plugin filter: keep, drop, or
    /// replace it (a replacement must still start with the typed input).
    fn applyFilter(self: *Controller, list: [][]u8) ![][]u8 {
        const f = self.filter.?;
        const input = self.suggest_input.items;
        var kept: usize = 0;
        var i: usize = 0;
        errdefer {
            for (list[0..kept]) |x| self.allocator.free(x);
            for (list[i..]) |x| self.allocator.free(x);
            self.allocator.free(list);
        }
        while (i < list.len) : (i += 1) {
            const suffix = list[i];
            const full = try std.mem.concat(self.allocator, u8, &.{ input, suffix });
            defer self.allocator.free(full);
            switch (f.run(f.ctx, full, input)) {
                .keep => {
                    list[kept] = suffix;
                    kept += 1;
                },
                .drop => self.allocator.free(suffix),
                .replace => |r| {
                    defer self.allocator.free(r);
                    const line = std.mem.trimRight(u8, r, " \t\r\n");
                    var ok = line.len > input.len and std.mem.startsWith(u8, line, input) and std.mem.indexOfAny(u8, line, "\r\n\x1b") == null;
                    if (ok) for (list[0..kept]) |x| if (std.mem.eql(u8, x, line[input.len..])) {
                        ok = false;
                    };
                    if (ok) {
                        const d = try self.allocator.dupe(u8, line[input.len..]);
                        self.allocator.free(suffix);
                        list[kept] = d;
                        kept += 1;
                    } else self.allocator.free(suffix);
                },
            }
        }
        if (kept == list.len) return list;
        const out = try self.allocator.realloc(list, kept);
        return out;
    }

    /// The AI walkthrough asks "question" with "system" as the system
    /// prompt (Death Terminal's real features and shortcuts). The answer is
    /// read with `guideState`. False = no AI engine (disabled in config).
    pub fn askGuide(self: *Controller, system: []const u8, question: []const u8) !bool {
        const e = self.engine orelse return false;
        self.noteAnswer(null);
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const q = try redact.redact(arena, std.mem.trim(u8, question, " \t\r\n"));
        var msgs = try arena.alloc(openai.Message, 2);
        msgs[0] = .{ .role = "system", .content = system };
        msgs[1] = .{ .role = "user", .content = q };
        self.guide_text.clearRetainingCapacity();
        self.guide_done = false;
        self.guide_failed = false;
        self.guide_gen = try e.submit(.guide, msgs, @max(self.settings.explain_max_tokens, 200), 0);
        // This request replaced any suggestion that was being fetched.
        self.suggest_anchor = null;
        return true;
    }

    pub fn cancelGuide(self: *Controller) void {
        if (self.guide_gen == 0) return;
        if (!self.guide_done) if (self.engine) |e| e.cancelAll();
        self.guide_gen = 0;
        self.guide_done = true;
        self.guide_text.clearRetainingCapacity();
    }

    pub const GuideState = struct { text: []const u8, done: bool, failed: bool, active: bool };

    pub fn guideState(self: *const Controller) GuideState {
        return .{ .text = self.guide_text.items, .done = self.guide_done, .failed = self.guide_failed, .active = self.guide_gen != 0 };
    }

    /// Ctrl+Shift+Q. A second press closes the bar.
    pub fn openAsk(self: *Controller, ui: *Ui, term: *const Terminal, now_ms: i64) !void {
        if (ui.askIsOpen()) {
            self.cancelAsk(ui);
            return;
        }
        if (!self.settings.enabled or self.engine == null) {
            try ui.setNotice(.info, "AI is disabled (config.ai.enabled = false or --no-ai)", &.{}, 4000, now_ms);
            return;
        }
        if (!self.settings.ask_enabled) {
            try ui.setNotice(.info, "Ask the output is off (config.ai.ask.enabled = false)", &.{}, 4000, now_ms);
            return;
        }
        if (ui.notice != null and ui.notice.?.kind == .ai) ui.clearNotice();
        self.due_ms = null;
        try ui.openAsk(ask.classify(term, ui.sel).label());
        self.ask_hold = true;
    }

    pub fn submitAsk(self: *Controller, ui: *Ui, term: *const Terminal, now_ms: i64) !void {
        const e = self.engine orelse return;
        self.noteAnswer(null);
        const question = ui.askQuery();
        if (std.mem.trim(u8, question, " \t").len == 0) return;
        self.freeAskRegion();
        var region = try self.extractAsk(ui, term);
        errdefer region.deinit();
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const msgs = try ask.messages(arena_state.allocator(), question, &region);
        ui.askMarkWaiting();
        self.ask_region = region;
        self.ask_gen = e.submit(.ask, msgs, self.settings.explain_max_tokens, 0) catch |err| {
            self.freeAskRegion();
            ui.askMarkEdit();
            return err;
        };
        self.ask_active = true;
        self.ask_hold = true;
        self.suggest_anchor = null;
        ui.clearGhost();
        try self.setAskTitle(question);
        try ui.setAiNotice(self.ask_title.items, "thinking\u{2026}", now_ms);
    }

    pub fn cancelAsk(self: *Controller, ui: *Ui) void {
        self.noteAnswer(null);
        self.ask_hold = false;
        self.ask_active = false;
        self.freeAskRegion();
        if (self.ask_gen != 0) {
            if (self.engine) |eng| eng.cancelAll();
            self.ask_gen = 0;
        }
        ui.closeAsk();
        if (ui.notice) |n| if (n.kind == .ai) ui.clearNotice();
    }

    fn extractAsk(self: *const Controller, ui: *Ui, term: *const Terminal) !ask.Region {
        const rows: u16 = if (ui.overlayActive() and term.rows > 1) term.rows - 1 else term.rows;
        return ask.extract(self.allocator, term, .{
            .selection = ui.sel,
            .word_chars = ui.opts.word_chars,
            .view_top = ui.viewTop(term),
            .view_rows = rows,
            .max_lines = self.settings.ask_max_lines,
        });
    }

    fn setAskTitle(self: *Controller, question: []const u8) !void {
        const q = std.mem.trim(u8, question, " \t");
        self.ask_title.clearRetainingCapacity();
        try self.ask_title.appendSlice("Ask: ");
        const n = @min(q.len, 60);
        try self.ask_title.appendSlice(q[0..n]);
        if (q.len > 60) try self.ask_title.appendSlice("\u{2026}");
    }

    fn freeAskRegion(self: *Controller) void {
        if (self.ask_region) |*r| r.deinit();
        self.ask_region = null;
    }

    fn onAskUpdate(self: *Controller, ui: *Ui, term: *const Terminal, u: engine_mod.Update, now_ms: i64) !bool {
        if (!ui.askIsOpen()) return false;
        const eng = self.engine orelse return false;
        if (u.failed) |_| {
            var buf: [96]u8 = undefined;
            const why = eng.statusText(&buf);
            var line_buf: [180]u8 = undefined;
            const line = self.offlineLine(&line_buf, why);
            try ui.setAiNotice(self.ask_title.items, line, now_ms);
            self.offline_hinted = true;
            ui.askMarkOffline();
            self.ask_active = false;
            self.freeAskRegion();
            return true;
        }
        var parsed = try ask.parseReply(self.allocator, u.text);
        defer parsed.deinit();
        if (!u.done) {
            const body = if (parsed.answer.len > 0) parsed.answer else "thinking\u{2026}";
            try ui.setAiNotice(self.ask_title.items, body, now_ms);
            return true;
        }
        const region = self.ask_region;
        var note_buf: [320]u8 = undefined;
        const note: []const u8 = if (region) |*r| ask.formatNote(&note_buf, r) else "";
        var body = std.ArrayList(u8).init(self.allocator);
        defer body.deinit();
        try body.appendSlice(if (parsed.answer.len > 0) parsed.answer else "(no answer)");
        if (note.len > 0) try body.writer().print("\n({s})", .{note});
        if (region) |*r| {
            const matches = try ask.mapHighlights(self.allocator, r.lines, parsed.refs);
            defer self.allocator.free(matches);
            ui.setAskMatches(term, matches);
        } else ui.askMarkOffline();
        try ui.setAiNotice(self.ask_title.items, body.items, now_ms);
        if (parsed.answer.len > 0) self.noteAnswer(parsed.answer);
        self.ask_active = false;
        self.freeAskRegion();
        return true;
    }

    fn offlineLine(self: *Controller, buf: []u8, status: []const u8) []const u8 {
        var head: [160]u8 = undefined;
        var detail: [160]u8 = undefined;
        const tgt = self.settings.hintTarget();
        const h = self.builtinHint(&head, &detail) orelse doctor.hint(&head, &detail, tgt.endpoint, tgt.model, status);
        return std.fmt.bufPrint(buf, "{s} {s}", .{ h.headline, h.detail }) catch "AI offline.";
    }

    /// Corner badge and status-bar label. Every caller reads this.
    pub fn statusLabel(self: *Controller) []const u8 {
        if (!self.settings.enabled or self.engine == null) return "AI off";
        if (self.thinking()) return "AI thinking";
        return self.providerLabel();
    }

    /// Who answers, ignoring whether a request is running ("AI: built-in").
    pub fn providerLabel(self: *Controller) []const u8 {
        if (!self.settings.enabled or self.engine == null) return "AI off";
        const e = self.engine.?;
        const provider = e.activeProvider();
        if (provider != .primary or e.getStatus() == .offline) {
            if (self.downloadPercent()) |pct| {
                return std.fmt.bufPrint(&self.label_buf, "AI: downloading {d}%", .{pct}) catch "AI: downloading";
            }
        }
        if (e.getStatus() == .offline) return "AI offline";
        if (provider == .builtin) return "AI: built-in";
        var buf: [256]u8 = undefined;
        const name = local.providerName(e.activeEndpoint(&buf));
        if (std.mem.eql(u8, name, "local")) return "AI: local";
        if (std.mem.eql(u8, name, "Grok")) return "AI: Grok";
        if (std.mem.eql(u8, name, "OpenAI")) return "AI: OpenAI";
        return "AI: online";
    }

    /// Progress of the built-in model download, while one runs.
    fn downloadPercent(self: *const Controller) ?u8 {
        if (!self.settings.usesBuiltin()) return null;
        const d = builtin_ai.download();
        if (d.getState() != .running) return null;
        return d.percent() orelse 0;
    }

    /// Hint for a built-in model that is not there yet.
    fn builtinHint(self: *Controller, head: []u8, detail: []u8) ?doctor.Hint {
        if (!self.settings.usesBuiltin()) return null;
        const e = self.engine orelse return null;
        if (e.activeProvider() != .builtin) return null;
        const d = builtin_ai.download();
        switch (d.getState()) {
            .running => return .{
                .headline = std.fmt.bufPrint(head, "Downloading the built-in AI model ({d}%).", .{d.percent() orelse 0}) catch "Downloading the built-in AI model.",
                .detail = "One time, about 470 MB. Suggestions start when it finishes; after that no network is needed.",
            },
            .failed => return .{
                .headline = std.fmt.bufPrint(head, "Built-in AI model download failed: {s}", .{d.errorText()}) catch "Built-in AI model download failed.",
                .detail = "Run: deathterminal --ai-setup",
            },
            else => {
                if (builtin_ai.shared().availability() == .ready) return null;
                _ = detail;
                return .{ .headline = "The built-in AI model is not installed.", .detail = "Run: deathterminal --ai-setup (one download, about 470 MB)" };
            },
        }
    }

    fn thinking(self: *const Controller) bool {
        if (self.suggest_anchor != null) return true;
        if (self.ask_active) return true;
        if (self.explain_pending) return true;
        if (self.summary_pending) return true;
        if (self.ghost_gen != 0 and !self.ghost_done) return true;
        if (self.guide_gen != 0 and !self.guide_done) return true;
        return false;
    }

    /// Copy `statusLabel` onto the badge. The first time that label is
    /// "AI offline", also show the one-time doctor hint.
    pub fn publishStatus(self: *Controller, ui: *Ui) bool {
        const label = self.statusLabel();
        var changed = false;
        if (ui.ai_status) |cur| {
            if (!std.mem.eql(u8, cur, label)) {
                ui.setAiStatus(label);
                changed = true;
            }
        } else {
            ui.setAiStatus(label);
            changed = true;
        }
        if (std.mem.eql(u8, label, "AI offline") and self.hintOfflineOnce(ui)) changed = true;
        return changed;
    }

    /// One info notice per session. An explain/ask answer that already
    /// says why counts, so this does not stack a second notice on top.
    fn hintOfflineOnce(self: *Controller, ui: *Ui) bool {
        if (self.offline_hinted) return false;
        self.offline_hinted = true;
        const showing_ai = if (ui.notice) |n| n.kind == .ai else false;
        if (showing_ai) return false;
        const e = self.engine orelse return false;
        var why_buf: [96]u8 = undefined;
        const why = e.statusText(&why_buf);
        var head: [160]u8 = undefined;
        var detail: [160]u8 = undefined;
        const tgt = self.settings.hintTarget();
        const h = self.builtinHint(&head, &detail) orelse doctor.hint(&head, &detail, tgt.endpoint, tgt.model, why);
        ui.setNotice(.info, h.headline, &.{h.detail}, 15000, std.time.milliTimestamp()) catch return false;
        return true;
    }
};

// ------------------------------------------------------------------ tests

const mock = @import("../ai/mock_server.zig");
const t = std.testing;

fn waitFor(c: *Controller, ui: *Ui, term: *Terminal, comptime pred: fn (*Ui) bool) !void {
    const deadline = std.time.milliTimestamp() + 3000;
    while (std.time.milliTimestamp() < deadline) {
        var fds = [_]io.PollFd{io.pollFd(c.wakeFd(), io.POLL.IN)};
        _ = io.poll(&fds, 50);
        _ = try c.onWake(ui, term, std.time.milliTimestamp());
        if (pred(ui)) return;
    }
    return error.TestTimeout;
}

fn hasTwoAlternatives(ui: *Ui) bool {
    const g = ui.ghost orelse return false;
    return g.alternatives.items.len == 2;
}

test "controller: typing at a prompt yields ghost text, Tab-accept writes it" {
    const replies = [_]mock.Reply{.{ .chunks = mock.sse(&.{ "git push origin main\\n", "git pull\\n" }) }};
    const srv = try mock.MockServer.start(t.allocator, &replies);
    defer srv.deinit();
    var url_buf: [64]u8 = undefined;
    var term = try Terminal.initBuffer(t.allocator, 6, 60, 16);
    defer term.deinit();
    var ui = Ui.init(t.allocator, .{});
    defer ui.deinit();
    var c = Controller.init(t.allocator, .{ .endpoint = srv.url(&url_buf), .model = "m", .debounce_ms = 0 });
    defer c.deinit();

    try term.processOutput("\x1b]133;A\x07$ \x1b]133;B\x07git pu");
    c.onTyped(&ui, &term, "u", 0);
    c.tick(&term, 0);
    try waitFor(&c, &ui, &term, hasTwoAlternatives);
    try t.expectEqualStrings("sh origin main", ui.ghostText().?);
    try t.expect(ui.ghostVisible(&term));
    // The request carried the typed input.
    try t.expect(std.mem.indexOf(u8, srv.requests.items[0], "Typed so far: git pu") != null);

    // Alt+] cycles, Tab accepts: the suffix goes to the shell.
    try t.expect(try ui.handleAction(&term, .ai_next));
    try t.expectEqualStrings("ll", ui.ghostText().?);
    try t.expect(try ui.handleAction(&term, .ai_prev));
    try t.expect(try ui.handleAction(&term, .ai_accept));
    const fx = try ui.takeEffects();
    defer ui.freeEffects(fx);
    try t.expectEqualStrings("sh origin main", fx[0].write);
    try t.expect(ui.ghost == null);
    // Nothing showing: Tab is not consumed (the shell completes).
    try t.expect(!try ui.handleAction(&term, .ai_accept));
}

const TestFilter = struct {
    calls: usize = 0,
    fn run(ctx: *anyopaque, text: []const u8, input: []const u8) Controller.FilterResult {
        const self: *TestFilter = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        std.debug.assert(std.mem.eql(u8, input, "git pu"));
        if (std.mem.eql(u8, text, "git pull")) return .drop;
        if (std.mem.eql(u8, text, "git push origin main")) return .{ .replace = t.allocator.dupe(u8, "git push --force-with-lease") catch return .keep };
        if (std.mem.eql(u8, text, "git pushd")) return .{ .replace = t.allocator.dupe(u8, "rm -rf /") catch return .keep };
        return .keep;
    }
    fn active(_: *anyopaque) bool {
        return true;
    }
};

fn hasGhost(ui: *Ui) bool {
    return ui.ghost != null;
}

test "controller: plugin filter drops, replaces and rejects bad replacements" {
    const replies = [_]mock.Reply{.{ .chunks = mock.sse(&.{ "git push origin main\\n", "git pull\\n", "git pushd\\n", "git pu\\n" }) }};
    const srv = try mock.MockServer.start(t.allocator, &replies);
    defer srv.deinit();
    var url_buf: [64]u8 = undefined;
    var term = try Terminal.initBuffer(t.allocator, 6, 60, 16);
    defer term.deinit();
    var ui = Ui.init(t.allocator, .{});
    defer ui.deinit();
    var c = Controller.init(t.allocator, .{ .endpoint = srv.url(&url_buf), .model = "m", .debounce_ms = 0 });
    defer c.deinit();
    var tf = TestFilter{};
    c.filter = .{ .ctx = &tf, .run = TestFilter.run, .active = TestFilter.active };
    try term.processOutput("\x1b]133;A\x07$ \x1b]133;B\x07git pu");
    c.onTyped(&ui, &term, "u", 0);
    c.tick(&term, 0);
    try waitFor(&c, &ui, &term, hasGhost);
    const g = ui.ghost.?;
    try t.expectEqual(@as(usize, 1), g.alternatives.items.len);
    try t.expectEqualStrings("sh --force-with-lease", g.alternatives.items[0]);
    try t.expect(tf.calls >= 3);
}

test "controller: the ghost follows typed characters and hides when the cursor moves" {
    var term = try Terminal.initBuffer(t.allocator, 4, 40, 16);
    defer term.deinit();
    var ui = Ui.init(t.allocator, .{});
    defer ui.deinit();
    try term.processOutput("$ ls");
    var list = try t.allocator.alloc([]u8, 1);
    list[0] = try t.allocator.dupe(u8, " -la");
    try ui.setSuggestions(&term, list);
    try t.expect(ui.ghostVisible(&term));
    // Typing the next ghost character keeps the rest.
    try t.expect(ui.ghostTyped(&term, " "));
    try term.processOutput(" ");
    try t.expectEqualStrings("-la", ui.ghostText().?);
    try t.expect(ui.ghostVisible(&term));
    // Esc dismisses; nothing is written.
    try t.expect(try ui.handleAction(&term, .ai_dismiss));
    try t.expect(ui.ghost == null);
    try t.expectEqual(@as(usize, 0), ui.effects.items.len);
    // A different character drops the suggestion.
    list = try t.allocator.alloc([]u8, 1);
    list[0] = try t.allocator.dupe(u8, "-la");
    try ui.setSuggestions(&term, list);
    try t.expect(!ui.ghostTyped(&term, "x"));
    try t.expect(ui.ghost == null);
    // Cursor moved: hidden (and not accepted by Tab).
    list = try t.allocator.alloc([]u8, 1);
    list[0] = try t.allocator.dupe(u8, "-la");
    try ui.setSuggestions(&term, list);
    try term.processOutput("\x1b[D");
    try t.expect(!ui.ghostVisible(&term));
    try t.expect(!try ui.handleAction(&term, .ai_accept));
}

test "controller: ghost text is drawn dim after the cursor" {
    var term = try Terminal.initBuffer(t.allocator, 3, 20, 16);
    defer term.deinit();
    var ui = Ui.init(t.allocator, .{});
    defer ui.deinit();
    try term.processOutput("$ git st");
    const list = try t.allocator.alloc([]u8, 1);
    list[0] = try t.allocator.dupe(u8, "atus --short and more");
    try ui.setSuggestions(&term, list);
    var cells = std.ArrayList(terminal.Cell).init(t.allocator);
    defer cells.deinit();
    var marks = std.ArrayList(@import("../renderer/frame.zig").Mark).init(t.allocator);
    defer marks.deinit();
    _ = try ui.compose(&term, &cells, &marks);
    try t.expectEqual(@as(u21, 'a'), cells.items[8].char);
    try t.expectEqual(@import("../terminal/color.zig").indexed(8), cells.items[8].fg_color);
    // Clipped at the row end; the terminal grid itself is untouched.
    try t.expectEqual(@as(u21, 't'), cells.items[19].char);
    try t.expectEqual(@as(u21, ' '), cells.items[20].char);
    try t.expectEqual(@as(u21, ' '), term.screenRow(0)[8].char);
}

fn hasAiNotice(ui: *Ui) bool {
    const n = ui.notice orelse return false;
    if (n.kind != .ai or n.lines.items.len < 2) return false;
    return std.mem.indexOf(u8, n.lines.items[1], "thinking") == null and
        std.mem.indexOf(u8, n.lines.items[n.lines.items.len - 1], "\u{2026}") == null;
}

test "controller: explain last error shows the answer in an overlay" {
    const replies = [_]mock.Reply{.{ .chunks = mock.sse(&.{ "Typo in the subcommand.\\n", "$ git commit -m wip" }) }};
    const srv = try mock.MockServer.start(t.allocator, &replies);
    defer srv.deinit();
    var url_buf: [64]u8 = undefined;
    var term = try Terminal.initBuffer(t.allocator, 20, 70, 16);
    defer term.deinit();
    var ui = Ui.init(t.allocator, .{});
    defer ui.deinit();
    var c = Controller.init(t.allocator, .{ .endpoint = srv.url(&url_buf), .model = "m" });
    defer c.deinit();
    try term.processOutput("\x1b]133;A\x07$ \x1b]133;B\x07git comit -m wip\r\n\x1b]133;C\x07git: 'comit' is not a git command.\r\n\x1b]133;D;1\x07\x1b]133;A\x07$ \x1b]133;B\x07");
    try c.explain(&ui, &term, 0);
    try t.expectEqualStrings("AI: why did `git comit -m wip` fail (exit 1)?", ui.notice.?.lines.items[0]);
    try waitFor(&c, &ui, &term, hasAiNotice);
    try t.expectEqualStrings("  Typo in the subcommand.", ui.notice.?.lines.items[1]);
    try t.expectEqualStrings("  $ git commit -m wip", ui.notice.?.lines.items[2]);
    try t.expect(std.mem.indexOf(u8, srv.requests.items[0], "'comit' is not a git command") != null);
    // Esc closes it.
    try t.expect(try ui.handleKey(&term, .escape, .{}));
    try t.expect(ui.notice == null);
}

fn askAnswered(ui: *Ui) bool {
    if (!ui.ask.live or ui.ask.phase != .answer or ui.ask.offline) return false;
    const n = ui.notice orelse return false;
    if (n.kind != .ai or n.lines.items.len < 2) return false;
    return std.mem.indexOf(u8, n.lines.items[1], "a.txt") != null;
}

fn askOffline(ui: *Ui) bool {
    if (!ui.ask.live or !ui.ask.offline) return false;
    const n = ui.notice orelse return false;
    return std.mem.indexOf(u8, n.lines.items[n.lines.items.len - 1], "AI offline") != null;
}

test "controller: ask the output highlights the cited line" {
    const replies = [_]mock.Reply{.{ .chunks = mock.sse(&.{"The file is a.txt\\nREFS:\\nL1:a.txt"}) }};
    const srv = try mock.MockServer.start(t.allocator, &replies);
    defer srv.deinit();
    var url_buf: [64]u8 = undefined;
    var term = try Terminal.initBuffer(t.allocator, 16, 70, 16);
    defer term.deinit();
    var ui = Ui.init(t.allocator, .{});
    defer ui.deinit();
    var c = Controller.init(t.allocator, .{ .endpoint = srv.url(&url_buf), .model = "m" });
    defer c.deinit();
    try term.processOutput("\x1b]133;A\x07$ \x1b]133;B\x07ls\r\n\x1b]133;C\x07a.txt\r\nclient_secret=xyz\r\n\x1b]133;D;0\x07\x1b]133;A\x07$ \x1b]133;B\x07");
    try c.openAsk(&ui, &term, 0);
    try t.expect(ui.askIsOpen());
    try t.expect(try ui.handleText(&term, "where is the empty file?"));
    try t.expect(try ui.handleKey(&term, .enter, .{}));
    try t.expect(ui.takeAskSubmit());
    try c.submitAsk(&ui, &term, 0);
    try waitFor(&c, &ui, &term, askAnswered);
    const ms = ui.ask.matches orelse return error.TestUnexpectedResult;
    try t.expectEqual(@as(usize, 1), ms.items.len);
    try t.expectEqual(@as(u16, 0), ms.items[0].start);
    try t.expectEqual(@as(u16, 4), ms.items[0].end);
    var cells = std.ArrayList(terminal.Cell).init(t.allocator);
    defer cells.deinit();
    var marks = std.ArrayList(@import("../renderer/frame.zig").Mark).init(t.allocator);
    defer marks.deinit();
    _ = try ui.compose(&term, &cells, &marks);
    var highlighted: usize = 0;
    for (marks.items) |m| if (m == .current_match) {
        highlighted += 1;
    };
    try t.expectEqual(@as(usize, 5), highlighted);
    try t.expect(std.mem.indexOf(u8, srv.requests.items[0], "xyz") == null);
    try t.expect(std.mem.indexOf(u8, srv.requests.items[0], "[REDACTED]") != null);
    try t.expect(std.mem.indexOf(u8, srv.requests.items[0], "where is the empty file?") != null);
    // Down jumps; Esc closes and cancels.
    try t.expect(try ui.handleKey(&term, .escape, .{}));
    try t.expect(ui.takeAskCancel());
    c.cancelAsk(&ui);
    try t.expect(!ui.askIsOpen());
}

test "controller: ask reports AI offline when the endpoint is down" {
    const srv = try mock.MockServer.start(t.allocator, &.{});
    var url_buf: [64]u8 = undefined;
    const url = try t.allocator.dupe(u8, srv.url(&url_buf));
    defer t.allocator.free(url);
    srv.deinit();
    var term = try Terminal.initBuffer(t.allocator, 8, 40, 8);
    defer term.deinit();
    var ui = Ui.init(t.allocator, .{});
    defer ui.deinit();
    var c = Controller.init(t.allocator, .{ .endpoint = url, .model = "m" });
    defer c.deinit();
    try term.processOutput("hello\r\n");
    try c.openAsk(&ui, &term, 0);
    try t.expect(try ui.handleText(&term, "what is this?"));
    try t.expect(try ui.handleKey(&term, .enter, .{}));
    try t.expect(ui.takeAskSubmit());
    try c.submitAsk(&ui, &term, 0);
    try waitFor(&c, &ui, &term, askOffline);
    try t.expectEqualStrings("AI offline", ui.ai_status.?);
    var buf: [80]u8 = undefined;
    try t.expect(std.mem.indexOf(u8, ui.ask.barText(&buf), "AI offline") != null);
}

fn guideFinished(c: *Controller) bool {
    return c.guideState().done;
}

fn waitGuide(c: *Controller, ui: *Ui, term: *Terminal) !void {
    const deadline = std.time.milliTimestamp() + 3000;
    while (std.time.milliTimestamp() < deadline) {
        var fds = [_]io.PollFd{io.pollFd(c.wakeFd(), io.POLL.IN)};
        _ = io.poll(&fds, 50);
        _ = try c.onWake(ui, term, std.time.milliTimestamp());
        if (guideFinished(c)) return;
    }
    return error.TestTimeout;
}

test "controller: the walkthrough question reaches the AI with the system prompt and streams back" {
    const replies = [_]mock.Reply{.{ .chunks = mock.sse(&.{ "Press Ctrl+Shift+E ", "to split right." }) }};
    const srv = try mock.MockServer.start(t.allocator, &replies);
    defer srv.deinit();
    var url_buf: [64]u8 = undefined;
    var term = try Terminal.initBuffer(t.allocator, 6, 60, 16);
    defer term.deinit();
    var ui = Ui.init(t.allocator, .{});
    defer ui.deinit();
    var c = Controller.init(t.allocator, .{ .endpoint = srv.url(&url_buf), .model = "m" });
    defer c.deinit();
    try t.expect(!c.guideState().active);
    try t.expect(try c.askGuide("SYSTEM-PROMPT-MARKER", "How do I split panes? my key is sk-abcdefghijklmnopqrstuvwxyz0123456789"));
    try t.expect(c.guideState().active);
    try t.expectEqualStrings("AI thinking", c.statusLabel());
    try waitGuide(&c, &ui, &term);
    const st = c.guideState();
    try t.expect(!st.failed);
    try t.expectEqualStrings("Press Ctrl+Shift+E to split right.", st.text);
    try t.expectEqualStrings("AI: local", c.providerLabel());
    const req = srv.requests.items[0];
    try t.expect(std.mem.indexOf(u8, req, "SYSTEM-PROMPT-MARKER") != null);
    try t.expect(std.mem.indexOf(u8, req, "How do I split panes?") != null);
    // Secrets in the question are redacted like every other AI request.
    try t.expect(std.mem.indexOf(u8, req, "sk-abcdefghijklmnopqrstuvwxyz0123456789") == null);
    // The walkthrough answer is not shown as an error notice or a ghost.
    try t.expect(ui.notice == null);
    try t.expect(ui.ghost == null);
    c.cancelGuide();
    try t.expect(!c.guideState().active);
}

test "controller: the walkthrough question fails cleanly when no AI can answer" {
    const srv = try mock.MockServer.start(t.allocator, &.{});
    var url_buf: [64]u8 = undefined;
    const url = try t.allocator.dupe(u8, srv.url(&url_buf));
    defer t.allocator.free(url);
    srv.deinit();
    var term = try Terminal.initBuffer(t.allocator, 6, 60, 16);
    defer term.deinit();
    var ui = Ui.init(t.allocator, .{});
    defer ui.deinit();
    var c = Controller.init(t.allocator, .{ .endpoint = url, .model = "m" });
    defer c.deinit();
    try t.expect(try c.askGuide("sys", "How do I connect over SSH?"));
    try waitGuide(&c, &ui, &term);
    try t.expect(c.guideState().failed);
    try t.expectEqualStrings("AI offline", c.statusLabel());
}

test "controller: the walkthrough question reports no engine when the AI is disabled" {
    var c = Controller.init(t.allocator, .{ .enabled = false });
    defer c.deinit();
    try t.expect(!(try c.askGuide("sys", "anything")));
    try t.expect(!c.guideState().active);
    c.cancelGuide(); // harmless
}

test "controller: a missing model says so, once" {
    const replies = [_]mock.Reply{.{
        .status = 404,
        .content_type = "application/json",
        .chunks = &.{"{\"error\":{\"message\":\"model 'qwen2.5-coder:0.5b' not found\"}}"},
    }};
    const srv = try mock.MockServer.start(t.allocator, &replies);
    defer srv.deinit();
    var url_buf: [64]u8 = undefined;
    var term = try Terminal.initBuffer(t.allocator, 5, 40, 16);
    defer term.deinit();
    var ui = Ui.init(t.allocator, .{});
    defer ui.deinit();
    var c = Controller.init(t.allocator, .{ .endpoint = srv.url(&url_buf), .model = "qwen2.5-coder:0.5b", .debounce_ms = 0 });
    defer c.deinit();
    try term.processOutput("$ make te");
    c.onKeystroke(&ui, 0);
    c.tick(&term, 0);
    try waitFor(&c, &ui, &term, offlineTag);
    const note = ui.notice orelse return error.TestUnexpectedResult;
    const joined = try std.mem.join(t.allocator, "\n", note.lines.items);
    defer t.allocator.free(joined);
    try t.expect(std.mem.indexOf(u8, joined, "not installed") != null);
    try t.expect(std.mem.indexOf(u8, joined, "ollama pull qwen2.5-coder:0.5b") != null);
    try t.expectEqualStrings("AI offline", ui.ai_status.?);
    ui.clearNotice();
    c.onKeystroke(&ui, 0);
    c.tick(&term, 10_000);
    _ = try c.onWake(&ui, &term, std.time.milliTimestamp());
    try t.expect(ui.notice == null);
}

test "controller: ask stays closed when config.ai.ask.enabled is false" {
    var term = try Terminal.initBuffer(t.allocator, 4, 20, 4);
    defer term.deinit();
    var ui = Ui.init(t.allocator, .{});
    defer ui.deinit();
    var c = Controller.init(t.allocator, .{ .ask_enabled = false });
    defer c.deinit();
    try c.openAsk(&ui, &term, 0);
    try t.expect(!ui.askIsOpen());
    try t.expect(std.mem.indexOf(u8, ui.notice.?.lines.items[0], "Ask the output is off") != null);
}

fn offlineLabel(ui: *Ui) bool {
    const s = ui.ai_status orelse return false;
    return std.mem.eql(u8, s, "AI offline");
}

fn offlineTag(ui: *Ui) bool {
    return offlineLabel(ui) and ui.notice != null;
}

test "controller: an unreachable endpoint shows the badge and one hint" {
    const srv = try mock.MockServer.start(t.allocator, &.{});
    var url_buf: [64]u8 = undefined;
    const url = try t.allocator.dupe(u8, srv.url(&url_buf));
    defer t.allocator.free(url);
    srv.deinit();
    var term = try Terminal.initBuffer(t.allocator, 5, 40, 16);
    defer term.deinit();
    var ui = Ui.init(t.allocator, .{});
    defer ui.deinit();
    var c = Controller.init(t.allocator, .{ .endpoint = url, .model = "m", .debounce_ms = 0 });
    defer c.deinit();
    try term.processOutput("$ make te");
    c.onKeystroke(&ui, 0);
    c.tick(&term, 0);
    try waitFor(&c, &ui, &term, offlineTag);
    try t.expectEqualStrings("AI offline", ui.ai_status.?);
    try t.expect(ui.ghost == null);
    const note = ui.notice orelse return error.TestUnexpectedResult;
    try t.expect(std.mem.indexOf(u8, note.lines.items[0], "AI offline") != null);
    try t.expect(std.mem.indexOf(u8, note.lines.items[1], "ollama pull m") != null);
    ui.clearNotice();
    // A later failure in the same session does not show the hint again.
    // The badge may say "AI thinking" while that retry is in flight.
    c.onKeystroke(&ui, 0);
    c.tick(&term, 0);
    try waitFor(&c, &ui, &term, offlineLabel);
    try t.expect(ui.notice == null);
    try t.expectEqualStrings("AI offline", ui.ai_status.?);
    // Disabling AI on reload leaves a distinct "off" label.
    c.applySettings(&ui, .{ .enabled = false });
    try t.expectEqualStrings("AI off", ui.ai_status.?);
    try t.expect(c.engine == null);
}

test "controller: the status label is thinking, ready, offline, or off" {
    var off = Controller.init(t.allocator, .{ .enabled = false });
    defer off.deinit();
    try t.expectEqualStrings("AI off", off.statusLabel());

    var c = Controller.init(t.allocator, .{});
    defer c.deinit();
    try t.expect(c.engine != null);
    try t.expectEqualStrings("AI: local", c.statusLabel());
    c.explain_pending = true;
    try t.expectEqualStrings("AI thinking", c.statusLabel());
    c.explain_pending = false;
    c.summary_pending = true;
    try t.expectEqualStrings("AI thinking", c.statusLabel());
    c.summary_pending = false;
    c.engine.?.mutex.lock();
    c.engine.?.status = .offline;
    c.engine.?.mutex.unlock();
    try t.expectEqualStrings("AI offline", c.statusLabel());

    var ui = Ui.init(t.allocator, .{});
    defer ui.deinit();
    try t.expect(c.publishStatus(&ui));
    try t.expectEqualStrings("AI offline", ui.ai_status.?);
    try t.expect(!c.publishStatus(&ui));
}

test "controller: the offline badge sits in a free corner" {
    var term = try Terminal.initBuffer(t.allocator, 4, 30, 16);
    defer term.deinit();
    var ui = Ui.init(t.allocator, .{});
    defer ui.deinit();
    try term.processOutput("$ ls");
    ui.setAiStatus("AI offline");
    var cells = std.ArrayList(terminal.Cell).init(t.allocator);
    defer cells.deinit();
    var marks = std.ArrayList(@import("../renderer/frame.zig").Mark).init(t.allocator);
    defer marks.deinit();
    _ = try ui.compose(&term, &cells, &marks);
    // Bottom row, right-aligned: " AI offline " in columns 18..29.
    try t.expectEqual(@as(u21, 'A'), cells.items[3 * 30 + 19].char);
    try t.expectEqual(@as(u32, 0x3A3A3A), cells.items[3 * 30 + 18].bg_color);
    // The bottom row in use: top-right instead.
    try term.processOutput("\r\n\r\n\r\n$ ");
    _ = try ui.compose(&term, &cells, &marks);
    try t.expectEqual(@as(u21, 'A'), cells.items[19].char);
    // Never on the alternate screen.
    try term.processOutput("\x1b[?1049h");
    _ = try ui.compose(&term, &cells, &marks);
    try t.expect(cells.items[19].char != 'A');
}

test "controller: the badge names the provider (Grok, or local when offline or keyless)" {
    const key_var = if (@import("builtin").os.tag == .windows) "SystemRoot" else "HOME";
    var g = Controller.init(t.allocator, .{ .endpoint = "https://api.x.ai/v1", .model = "grok-4.7", .api_key_env = key_var });
    defer g.deinit();
    try t.expectEqualStrings("AI: Grok", g.statusLabel());
    // The endpoint failed: the local fallback answers next.
    g.engine.?.mutex.lock();
    g.engine.?.status = .offline;
    g.engine.?.mutex.unlock();
    try t.expectEqualStrings("AI: local", g.statusLabel());
    // ...unless the local server failed too.
    g.engine.?.mutex.lock();
    g.engine.?.local_status = .offline;
    g.engine.?.mutex.unlock();
    try t.expectEqualStrings("AI offline", g.statusLabel());

    var k = Controller.init(t.allocator, .{ .endpoint = "https://api.x.ai/v1", .model = "grok-4.7", .api_key_env = "DT_TEST_SURELY_UNSET_KEY_VAR" });
    defer k.deinit();
    try t.expectEqualStrings("AI: local", k.statusLabel());

    var nf = Controller.init(t.allocator, .{ .endpoint = "https://api.x.ai/v1", .model = "grok-4.7", .api_key_env = "DT_TEST_SURELY_UNSET_KEY_VAR", .local_fallback = false });
    defer nf.deinit();
    try t.expectEqualStrings("AI: Grok", nf.statusLabel());
}

test "live: an unreachable Grok endpoint falls to the built-in model (DT_LIVE_MODEL=path)" {
    const path = env_mod.get("DT_LIVE_MODEL") orelse return error.SkipZigTest;
    if (!builtin_ai.cpuSupported()) return error.SkipZigTest;
    builtin_ai.shared().configure(.{ .model = path, .auto_download = false });
    const e = try Engine.init(t.allocator, .{
        .endpoint = "https://api.x.ai/v1",
        .model = "grok-4.7",
        .api_key_env = "XAI_API_KEY",
        .timeout_ms = 3000,
        .builtin = builtinHook(),
    });
    defer e.deinit();
    const messages = [_]openai.Message{
        .{ .role = "system", .content = "Reply with one shell command and nothing else." },
        .{ .role = "user", .content = "show disk usage of the current folder" },
    };
    const start = std.time.milliTimestamp();
    const g = try e.submit(.ask, &messages, 48, 0);
    var first_ms: i64 = -1;
    var text: []u8 = &.{};
    defer if (text.len > 0) t.allocator.free(text);
    while (std.time.milliTimestamp() - start < 60_000) {
        var fds = [_]io.PollFd{io.pollFd(e.wakeFd(), io.POLL.IN)};
        _ = io.poll(&fds, 20);
        if (try e.take(t.allocator)) |u| {
            if (u.gen != g) {
                t.allocator.free(u.text);
                continue;
            }
            if (first_ms < 0 and u.text.len > 0) first_ms = std.time.milliTimestamp() - start;
            if (text.len > 0) t.allocator.free(text);
            text = u.text;
            if (u.done) {
                try t.expect(u.failed == null);
                break;
            }
        }
    }
    std.debug.print("\nchain (Grok unreachable -> built-in): first text {d} ms, total {d} ms, provider {s}: {s}\n", .{ first_ms, std.time.milliTimestamp() - start, @tagName(e.served_by), text });
    try t.expectEqual(engine_mod.Provider.builtin, e.served_by);
    try t.expect(text.len > 0);
}
