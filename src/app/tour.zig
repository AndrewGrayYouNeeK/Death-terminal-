//! The AI walkthrough: a popup that shows a new user how to use Death
//! Terminal, and lets them ask the AI questions about it.
//!
//! It opens by itself once, on the first GUI launch (after sign-in when the
//! sign-in gate is on), and again from the Command Palette entry
//! "AI Walkthrough — How to use Death Terminal". Closing it (Esc, Skip,
//! Done) writes a marker file next to ui.txt in the state folder, so it does
//! not come back on its own.
//!
//! This file is the state machine, the content and the drawing. The window
//! (gui.zig) forwards keys, text and clicks, and runs the one side effect:
//! sending a question to the AI engine (see Controller.askGuide). Every
//! shortcut shown is read from the live key table, so it is the chord that
//! really works (and "Cmd" on macOS).

const std = @import("std");
const builtin = @import("builtin");
const terminal = @import("../terminal/terminal.zig");
const input = @import("../terminal/input.zig");
const unicode = @import("../terminal/unicode.zig");
const events = @import("../platform/events.zig");
const prefs = @import("prefs.zig");
const palette = @import("palette.zig");

const Cell = terminal.Cell;
const Action = events.Action;

pub const palette_title = "AI Walkthrough — How to use Death Terminal";

/// Env var that keeps the walkthrough from opening by itself (CI, demos).
pub const no_tour_env = "DT_NO_TOUR";

// ---------------------------------------------------------------- content

/// One line of a step: a shortcut (or a fixed key text) and what it does.
pub const Entry = struct {
    /// When set, the shown keys are this action's live chord.
    action: ?Action = null,
    /// Fixed keys / command text when there is no action.
    keys: []const u8 = "",
    text: []const u8,
    /// Extra words the built-in guide matches a question against.
    tags: []const u8 = "",
};

pub const StepDef = struct {
    title: []const u8,
    intro: []const u8,
    /// Shown in the popup (kept short so it fits an 80x24 window).
    entries: []const Entry,
    /// Only for the AI prompt and the built-in guide answers.
    extras: []const Entry = &.{},
    /// Words that make the built-in guide pick this step for a question.
    keywords: []const []const u8,
};

pub const steps = [_]StepDef{
    .{
        .title = "Welcome & Basics",
        .intro = "A fast GPU terminal with built-in AI, tabs, splits, SSH and sharing. Follow the steps, or just ask a question below.",
        .entries = &.{
            .{ .action = .copy, .text = "Copy the selection" },
            .{ .action = .paste, .text = "Paste" },
            .{ .action = .search, .text = "Find in scrollback" },
            .{ .action = .scroll_page_up, .text = "Scroll back a page" },
            .{ .action = .zoom_in, .text = "Zoom the text in" },
            .{ .action = .zoom_reset, .text = "Reset the zoom" },
        },
        .extras = &.{
            .{ .action = .zoom_out, .text = "Zoom the text out" },
            .{ .action = .scroll_page_down, .text = "Scroll forward a page" },
            .{ .action = .select_all, .text = "Select all" },
        },
        .keywords = &.{ "copy", "paste", "search", "find", "zoom", "font", "scroll", "basic", "welcome", "start", "select", "clipboard" },
    },
    .{
        .title = "Tabs & Panes",
        .intro = "One window holds tabs; each tab splits into panes with their own shells. Click a tab to switch, drag a divider to resize.",
        .entries = &.{
            .{ .action = .new_tab, .text = "New tab", .tags = "open tabs" },
            .{ .action = .goto_tab_1, .text = "Jump to tab 1 (2 to 9: change the digit)", .tags = "switch tabs" },
            .{ .action = .split_right, .text = "Split the pane to the right", .tags = "panes side by side" },
            .{ .action = .split_down, .text = "Split the pane downward", .tags = "panes below" },
            .{ .action = .focus_left, .text = "Focus the pane left; right/up/down likewise" },
            .{ .action = .zoom_pane, .text = "Zoom the focused pane (again to restore)", .tags = "panes maximize fullscreen" },
        },
        .extras = &.{
            .{ .action = .next_tab, .text = "Next tab" },
            .{ .action = .prev_tab, .text = "Previous tab" },
            .{ .action = .close_tab, .text = "Close the tab" },
            .{ .action = .rename_tab, .text = "Rename the tab" },
            .{ .action = .close_pane, .text = "Close the pane" },
            .{ .action = .resize_left, .text = "Move the pane edge left (right/up/down likewise)" },
            .{ .action = .equalize_panes, .text = "Equalize pane sizes" },
        },
        .keywords = &.{ "tab", "pane", "split", "divider", "focus", "layout", "resize", "window", "side by side" },
    },
    .{
        .title = "Built-in AI Assistant",
        .intro = "Ask about the output on screen, or get a fix for the last failed command. Grok answers if configured, else the built-in model.",
        .entries = &.{
            .{ .action = .ai_ask, .text = "Ask the AI about the output or selection" },
            .{ .action = .ai_explain, .text = "Explain and fix the last failed command" },
            .{ .action = .ai_accept, .text = "Accept the grey AI suggestion as you type" },
            .{ .action = .ai_dismiss, .text = "Dismiss the suggestion" },
            .{ .action = .ai_next, .text = "Cycle to the next suggestion" },
            .{ .action = .ai_voice_mute, .text = "Mute or unmute spoken answers" },
        },
        .extras = &.{
            .{ .action = .ai_prev, .text = "Previous suggestion" },
        },
        .keywords = &.{ "ai", "ask", "explain", "suggest", "ghost", "voice", "grok", "assistant", "error", "fix", "autocomplete", "complete" },
    },
    .{
        .title = "Command Palette & Themes",
        .intro = "Every action lives in the palette: type to filter, Enter runs it. Themes and options are set in config.lua.",
        .entries = &.{
            .{ .action = .command_palette, .text = "Open the Command Palette" },
            .{ .keys = "Up/Down, Enter, Esc", .text = "Move, run, close" },
            .{ .action = .toggle_status_bar, .text = "Show or hide the status bar" },
            .{ .action = .reload_config, .text = "Reload config.lua (it also applies on save)" },
            .{ .keys = "config.theme = \"nord\"", .text = "in config.lua; applies live when you save" },
            .{ .keys = "Themes", .text = "death, default, dracula, nord, gruvbox-dark" },
        },
        .extras = &.{
            .{ .keys = "Themes (more)", .text = "solarized-dark, solarized-light" },
        },
        .keywords = &.{ "palette", "command", "theme", "color", "colour", "config", "status bar", "reload", "dracula", "nord", "setting", "lua" },
    },
    .{
        .title = "SSH & Session Sharing",
        .intro = "A built-in SSH client (no ssh program needed). Share a live pane, end-to-end encrypted, with one other person.",
        .entries = &.{
            .{ .action = .ssh_palette, .text = "SSH profiles, forwards and reconnect", .tags = "connect remote server" },
            .{ .keys = "deathterminal --ssh NAME", .text = "Open SSH to a profile, Host or user@host", .tags = "connect remote server login" },
            .{ .action = .share_pane, .text = "Share this pane (the invite is copied)", .tags = "friend collaborate session" },
            .{ .action = .share_join, .text = "Join someone's shared pane" },
            .{ .action = .share_grant, .text = "Grant or revoke guest control" },
            .{ .action = .share_stop, .text = "Stop sharing" },
        },
        .extras = &.{
            .{ .action = .share_kick, .text = "Kick the guest" },
            .{ .keys = "deathterminal --join CODE", .text = "Join a shared pane from the command line" },
            .{ .keys = "deathterminal --share", .text = "Share from the shell and print the invite" },
        },
        .keywords = &.{ "ssh", "remote", "server", "connect", "share", "join", "haunt", "invite", "forward", "host", "friend", "collaborate" },
    },
    .{
        .title = "Offline AI Setup",
        .intro = "No Ollama needed: a small AI model runs inside the app on your CPU. One download, then no network is used.",
        .entries = &.{
            .{ .keys = "deathterminal --ai-setup", .text = "Download the built-in model (about 470 MB)", .tags = "offline install internet network setup" },
            .{ .keys = "deathterminal --doctor", .text = "Check AI status and the next step" },
            .{ .keys = "AI: built-in", .text = "Corner badge: which AI is answering" },
            .{ .keys = "AI offline", .text = "Badge when nothing can answer yet" },
        },
        .extras = &.{
            .{ .keys = "deathterminal --ai-setup --ollama", .text = "Optional: also install and start Ollama" },
            .{ .keys = "config.ai.endpoint", .text = "Set Grok or OpenAI-style URL to prefer it first" },
        },
        .keywords = &.{ "offline", "ollama", "download", "model", "internet", "network", "doctor", "setup", "builtin", "local", "install" },
    },
    .{
        .title = "You're Ready",
        .intro = "That's the tour. Ask the AI anything below, or reopen this walkthrough from the Command Palette: AI Walkthrough.",
        .entries = &.{
            .{ .action = .command_palette, .text = "Command Palette (type: AI Walkthrough)" },
            .{ .action = .ai_ask, .text = "Ask the AI about the output" },
            .{ .action = .time_travel, .text = "Time Travel: rewind files before a command" },
            .{ .keys = "deathterminal --whats-new", .text = "See what changed in this version" },
        },
        .keywords = &.{ "time travel", "rewind", "undo", "whats new", "tour", "walkthrough", "help", "tutorial", "guide" },
    },
};

pub const starters = [_][]const u8{
    "How do I split panes?",
    "How do I connect over SSH?",
    "How do I use the AI offline?",
};

/// Rows the longest chord text may take in the keys column.
const keys_col_max: usize = 26;

/// "Ctrl+Shift+P", or "Cmd+Shift+P"-style text on macOS. Null when unbound.
pub fn chordText(b: *const events.Bindings, action: Action, buf: []u8, mac: bool) ?[]const u8 {
    for (b.items[0..b.len]) |it| if (it.action == action) {
        return if (mac) events.formatMacChord(buf, it.sym, it.mods) else events.formatChord(buf, it.sym, it.mods);
    };
    return null;
}

fn entryKeys(e: Entry, b: *const events.Bindings, buf: []u8, mac: bool) []const u8 {
    if (e.action) |a| return chordText(b, a, buf, mac) orelse "(unbound)";
    return e.keys;
}

// ------------------------------------------------------------ guide text

/// One step as plain text: title, intro (when asked), then "keys  text" lines (extras too).
pub fn stepText(w: anytype, s: StepDef, b: *const events.Bindings, mac: bool, with_intro: bool) !void {
    if (with_intro) try w.print("{s}\n{s}\n", .{ s.title, s.intro }) else try w.print("{s}\n", .{s.title});
    var kb: [48]u8 = undefined;
    for (s.entries) |e| try w.print("{s}  {s}\n", .{ entryKeys(e, b, &kb, mac), e.text });
    for (s.extras) |e| try w.print("{s}  {s}\n", .{ entryKeys(e, b, &kb, mac), e.text });
}

/// The best step for a question, by keyword (null when nothing matches).
pub fn matchStep(question: []const u8) ?usize {
    var lower: [256]u8 = undefined;
    const n = @min(question.len, lower.len);
    for (question[0..n], 0..) |c, i| lower[i] = std.ascii.toLower(c);
    const q = lower[0..n];
    var best: ?usize = null;
    var best_score: usize = 0;
    for (steps, 0..) |s, i| {
        var score: usize = 0;
        for (s.keywords) |kw| {
            if (keywordHit(q, kw)) score += kw.len;
        }
        if (score > best_score) {
            best_score = score;
            best = i;
        }
    }
    return best;
}

fn keywordHit(q: []const u8, kw: []const u8) bool {
    if (std.mem.indexOfScalar(u8, kw, ' ') != null) return std.mem.indexOf(u8, q, kw) != null;
    var words = std.mem.tokenizeAny(u8, q, " \t\r\n,.;:!?()[]{}\"'/\\-_");
    while (words.next()) |wd| {
        if (std.mem.eql(u8, wd, kw)) return true;
        if (wd.len == kw.len + 1 and wd[wd.len - 1] == 's' and std.mem.startsWith(u8, wd, kw)) return true;
        if (kw.len >= 4 and std.mem.startsWith(u8, wd, kw)) return true;
    }
    return false;
}

const stop_words = [_][]const u8{ "how", "the", "and", "for", "can", "you", "use", "does", "what", "with", "are", "this", "that", "from", "into", "get", "make", "show", "where", "when", "why" };

/// How many words of the question this entry is about.
fn entryScore(e: Entry, words: []const []const u8) u8 {
    var hay_buf: [320]u8 = undefined;
    var n: usize = 0;
    const parts = [_][]const u8{ e.keys, " ", e.text, " ", e.tags, " ", if (e.action) |a| @tagName(a) else "" };
    for (parts) |p| for (p) |c| {
        if (n == hay_buf.len) break;
        hay_buf[n] = if (c == '_') ' ' else std.ascii.toLower(c);
        n += 1;
    };
    const hay = hay_buf[0..n];
    var score: u8 = 0;
    for (words) |wd| {
        const stem = if (wd.len > 3 and wd[wd.len - 1] == 's') wd[0 .. wd.len - 1] else wd;
        if (std.mem.indexOf(u8, hay, stem) != null) score +|= 1;
    }
    return score;
}

/// A step's shortcuts, the ones that fit the question first.
fn stepAnswer(w: anytype, s: StepDef, question: []const u8, b: *const events.Bindings, mac: bool) !void {
    var words_buf: [12][]const u8 = undefined;
    var lower: [256]u8 = undefined;
    const qn = @min(question.len, lower.len);
    for (question[0..qn], 0..) |c, i| lower[i] = std.ascii.toLower(c);
    var nw: usize = 0;
    var it = std.mem.tokenizeAny(u8, lower[0..qn], " \t\r\n,.;:!?()[]{}\"'/\\-_");
    words: while (it.next()) |wd| {
        if (wd.len < 3 or nw == words_buf.len) continue;
        for (stop_words) |sw| if (std.mem.eql(u8, wd, sw)) continue :words;
        words_buf[nw] = wd;
        nw += 1;
    }
    var all: [24]Entry = undefined;
    var score: [24]u8 = undefined;
    var n: usize = 0;
    var best: u8 = 0;
    for ([2][]const Entry{ s.entries, s.extras }) |list| for (list) |e| {
        if (n == all.len) break;
        all[n] = e;
        score[n] = entryScore(e, words_buf[0..nw]);
        best = @max(best, score[n]);
        n += 1;
    };
    try w.print("{s}\n", .{s.title});
    var kb: [48]u8 = undefined;
    var level: u8 = best;
    while (true) : (level -= 1) {
        for (all[0..n], score[0..n]) |e, sc| {
            if (sc == level) try w.print("{s}  {s}\n", .{ entryKeys(e, b, &kb, mac), e.text });
        }
        if (level == 0) break;
    }
}

/// Instant answer when the AI is not available (or while it thinks).
pub fn guideAnswer(w: anytype, question: []const u8, b: *const events.Bindings, mac: bool) !void {
    if (matchStep(question)) |i| {
        try stepAnswer(w, steps[i], question, b, mac);
        return;
    }
    var kb: [48]u8 = undefined;
    const pal = chordText(b, .command_palette, &kb, mac) orelse "the Command Palette";
    try w.print("I can show you: ", .{});
    for (steps, 0..) |s, i| try w.print("{s}{s}", .{ if (i == 0) "" else ", ", s.title });
    try w.print(".\nUse the Back and Next buttons, or press {s} for the Command Palette.\n", .{pal});
}

/// System prompt for the AI: the real features and this platform's shortcuts.
pub fn systemPrompt(w: anytype, b: *const events.Bindings, mac: bool) !void {
    try w.print(
        "You are the help assistant inside YouNeeK Death Terminal, a GPU terminal app. " ++
            "Answer in at most 4 short lines, plain text, no markdown. " ++
            "Use ONLY the shortcuts and commands listed below and never invent others. " ++
            "If the answer is not listed, say to open the Command Palette. Keys on this computer use {s}.\n\nFEATURES:\n",
        .{if (mac) "Cmd (macOS)" else "Ctrl (Linux/Windows)"},
    );
    for (steps) |s| try stepText(w, s, b, mac, true);
}

// ------------------------------------------------------- first-run marker

/// Where the "walkthrough seen" marker lives: next to ui.txt.
pub fn markerPath(a: std.mem.Allocator) ![]u8 {
    const ui = try prefs.statePath(a);
    defer a.free(ui);
    const dir = std.fs.path.dirname(ui) orelse return error.NoHome;
    return std.fs.path.join(a, &.{ dir, "tour.txt" });
}

pub fn hasSeen(path: []const u8) bool {
    std.fs.cwd().access(path, .{}) catch return false;
    return true;
}

pub fn markSeen(path: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try std.fs.cwd().makePath(d);
    var f = try std.fs.cwd().createFile(path, .{ .truncate = true });
    defer f.close();
    try f.writeAll("# AI walkthrough seen. Delete this file to see it again on the next launch.\nseen=1\n");
}

/// Whether the walkthrough should open by itself now.
pub fn shouldAutoOpen(seen: bool, disabled: bool, auth_required: bool, signed_in: bool) bool {
    if (seen or disabled) return false;
    if (auth_required and !signed_in) return false;
    return true;
}

// ------------------------------------------------------------------ state

pub const AnswerState = enum {
    none,
    /// The guide answer is up; the AI has been asked.
    waiting,
    /// The AI is answering (text streams in).
    streaming,
    /// The AI finished.
    done,
    /// No AI could answer: the guide answer stays.
    offline,
};

pub const Effect = enum { consumed, closed };

pub const max_input = 200;
const max_answer = 4000;

pub const Tour = struct {
    allocator: std.mem.Allocator,
    open: bool = false,
    step: usize = 0,
    mac: bool = builtin.os.tag == .macos,
    bindings: *const events.Bindings = &events.bindings,
    input: std.ArrayList(u8),
    /// The built-in guide's answer (instant, no model needed).
    quick: std.ArrayList(u8),
    /// The AI's answer.
    ai_text: std.ArrayList(u8),
    state: AnswerState = .none,
    scroll: usize = 0,
    /// The question waiting for the window to send to the AI (owned).
    asked: std.ArrayList(u8),
    ask_pending: bool = false,
    /// The window should stop an AI request that is still running.
    cancel_pending: bool = false,
    /// Pane whose AI engine got the question.
    ai_pane: u32 = 0,
    label_buf: [96]u8 = undefined,
    label_len: usize = 0,
    marker: ?[]u8 = null,
    /// First-run check: 0 = not asked yet, then time of the next try.
    auto_pending: bool = false,
    next_check_ms: i64 = 0,
    /// Size of the grid last drawn, for mouse hits.
    last_rows: u16 = 0,
    last_cols: u16 = 0,

    pub fn init(allocator: std.mem.Allocator) Tour {
        return .{
            .allocator = allocator,
            .input = std.ArrayList(u8).init(allocator),
            .quick = std.ArrayList(u8).init(allocator),
            .ai_text = std.ArrayList(u8).init(allocator),
            .asked = std.ArrayList(u8).init(allocator),
        };
    }

    pub fn deinit(self: *Tour) void {
        self.input.deinit();
        self.quick.deinit();
        self.ai_text.deinit();
        self.asked.deinit();
        if (self.marker) |m| self.allocator.free(m);
    }

    // -------------------------------------------------- first run / open

    /// Decide whether the first-run popup is still due. Loads the marker
    /// path (null = no state folder: never auto-open).
    pub fn setupAuto(self: *Tour, marker: ?[]const u8, disabled: bool, now_ms: i64) void {
        if (self.marker) |m| self.allocator.free(m);
        self.marker = if (marker) |m| self.allocator.dupe(u8, m) catch null else null;
        const path = self.marker orelse {
            self.auto_pending = false;
            return;
        };
        self.auto_pending = !disabled and !hasSeen(path);
        self.next_check_ms = now_ms + 1500;
    }

    /// Milliseconds until the first-run check wants to run (null = never).
    pub fn autoTimeout(self: *const Tour, now_ms: i64) ?i64 {
        if (!self.auto_pending) return null;
        return @max(0, self.next_check_ms - now_ms);
    }

    /// True when it is time to look at the sign-in state.
    pub fn autoDue(self: *const Tour, now_ms: i64) bool {
        return self.auto_pending and !self.open and now_ms >= self.next_check_ms;
    }

    /// Result of the sign-in check. Opens the popup when it is due.
    pub fn autoCheck(self: *Tour, auth_required: bool, signed_in: bool, now_ms: i64) bool {
        if (!self.auto_pending) return false;
        const path = self.marker orelse return false;
        if (hasSeen(path)) {
            self.auto_pending = false;
            return false;
        }
        if (!shouldAutoOpen(false, false, auth_required, signed_in)) {
            self.next_check_ms = now_ms + 2000;
            return false;
        }
        self.auto_pending = false;
        self.show();
        return true;
    }

    /// Opens at the first step with a clean question box.
    pub fn show(self: *Tour) void {
        self.open = true;
        self.step = 0;
        self.input.clearRetainingCapacity();
        self.resetAnswer();
    }

    fn resetAnswer(self: *Tour) void {
        if (self.state == .waiting or self.state == .streaming) self.cancel_pending = true;
        self.quick.clearRetainingCapacity();
        self.ai_text.clearRetainingCapacity();
        self.asked.clearRetainingCapacity();
        self.ask_pending = false;
        self.state = .none;
        self.scroll = 0;
    }

    /// Esc, Skip or Done: hides the popup and remembers it was seen.
    pub fn close(self: *Tour) void {
        if (!self.open) return;
        self.open = false;
        self.auto_pending = false;
        if (self.state == .waiting or self.state == .streaming) self.cancel_pending = true;
        self.state = .none;
        self.ask_pending = false;
        if (self.marker) |m| markSeen(m) catch {};
    }

    // ---------------------------------------------------------- steps

    pub fn next(self: *Tour) void {
        if (self.step + 1 < steps.len) self.step += 1 else self.close();
    }

    pub fn back(self: *Tour) void {
        if (self.step > 0) self.step -= 1;
    }

    pub fn goTo(self: *Tour, i: usize) void {
        if (i < steps.len) self.step = i;
    }

    pub fn isLast(self: *const Tour) bool {
        return self.step + 1 == steps.len;
    }

    // ----------------------------------------------------- questions

    /// Ask a question: the guide's answer shows at once, and the window is
    /// asked (take with takeAsk) to send the same question to the AI.
    pub fn ask(self: *Tour, question: []const u8) !void {
        const q = std.mem.trim(u8, question, " \t\r\n");
        if (q.len == 0) return;
        if (self.state == .waiting or self.state == .streaming) self.cancel_pending = true;
        self.asked.clearRetainingCapacity();
        try self.asked.appendSlice(q);
        self.quick.clearRetainingCapacity();
        try guideAnswer(self.quick.writer(), q, self.bindings, self.mac);
        self.ai_text.clearRetainingCapacity();
        self.input.clearRetainingCapacity();
        self.scroll = 0;
        self.ask_pending = true;
        self.state = .waiting;
        self.setLabel("Guide · asking the AI…");
    }

    pub fn askStarter(self: *Tour, i: usize) !void {
        if (i < starters.len) try self.ask(starters[i]);
    }

    /// The window sends this question to the AI (null when none is waiting).
    pub fn takeAsk(self: *Tour) ?[]const u8 {
        if (!self.ask_pending) return null;
        self.ask_pending = false;
        return self.asked.items;
    }

    pub fn takeCancel(self: *Tour) bool {
        const c = self.cancel_pending;
        self.cancel_pending = false;
        return c;
    }

    /// The AI could not take the question at all (off in config, no engine).
    pub fn aiUnavailable(self: *Tour) void {
        if (self.state != .waiting) return;
        self.state = .offline;
        self.setLabel("Guide · the AI is off (config.ai.enabled), showing the built-in guide");
    }

    fn setLabel(self: *Tour, text: []const u8) void {
        const n = @min(text.len, self.label_buf.len);
        @memcpy(self.label_buf[0..n], text[0..n]);
        self.label_len = n;
    }

    pub fn label(self: *const Tour) []const u8 {
        return self.label_buf[0..self.label_len];
    }

    /// The AI's latest state for our question. Returns true when the
    /// popup needs a redraw. "provider" is the badge text ("AI: built-in").
    pub fn pullAi(self: *Tour, text: []const u8, done: bool, failed: bool, provider: []const u8) bool {
        if (!self.open) return false;
        if (self.state != .waiting and self.state != .streaming) return false;
        if (failed or (done and std.mem.trim(u8, text, " \t\r\n").len == 0)) {
            self.state = .offline;
            self.ai_text.clearRetainingCapacity();
            if (std.mem.indexOf(u8, provider, "downloading") != null) {
                // The built-in model is on its way: the guide answers until it is there.
                var lb: [96]u8 = undefined;
                const l = std.fmt.bufPrint(&lb, "Guide · {s}, ask again when it is ready", .{provider}) catch "Guide · downloading the AI model";
                self.setLabel(l);
            } else self.setLabel("Guide · AI offline, run deathterminal --ai-setup");
            return true;
        }
        if (text.len == 0) return false;
        self.ai_text.clearRetainingCapacity();
        appendClean(&self.ai_text, text);
        self.state = if (done) .done else .streaming;
        var lb: [96]u8 = undefined;
        const l = std.fmt.bufPrint(&lb, "{s}{s}", .{ if (provider.len > 0) provider else "AI", if (done) "" else " · typing…" }) catch "AI";
        self.setLabel(l);
        return true;
    }

    /// The text of the answer area (the AI's once it says something).
    pub fn answerText(self: *const Tour) []const u8 {
        if (self.ai_text.items.len > 0 and self.state != .offline) return self.ai_text.items;
        return self.quick.items;
    }

    // -------------------------------------------------------- input

    pub fn handleText(self: *Tour, bytes: []const u8) !Effect {
        if (!self.open) return .consumed;
        if (bytes.len == 1) switch (bytes[0]) {
            0x1b, 0x03 => {
                self.close();
                return .closed;
            },
            '\r', '\n' => {
                try self.enter();
                return if (self.open) .consumed else .closed;
            },
            0x7f, 0x08 => {
                deleteLast(&self.input);
                return .consumed;
            },
            0x15 => {
                self.input.clearRetainingCapacity();
                return .consumed;
            },
            '1', '2', '3' => if (self.input.items.len == 0) {
                try self.askStarter(bytes[0] - '1');
                return .consumed;
            },
            else => {},
        };
        if (bytes.len >= 2 and bytes[0] == 0x1b) return .consumed; // Alt+key
        for (bytes) |b| if (b < 0x20) return .consumed;
        if (!std.unicode.utf8ValidateSlice(bytes)) return .consumed;
        if (self.input.items.len + bytes.len > max_input) return .consumed;
        try self.input.appendSlice(bytes);
        return .consumed;
    }

    /// Pasted text: one line, control characters dropped.
    pub fn paste(self: *Tour, bytes: []const u8) !void {
        if (!self.open) return;
        for (bytes) |b| {
            if (b == '\n' or b == '\r' or b == '\t') {
                if (self.input.items.len > 0 and self.input.items[self.input.items.len - 1] != ' ') try self.input.append(' ');
                continue;
            }
            if (b < 0x20 or b == 0x7f) continue;
            if (self.input.items.len >= max_input) break;
            try self.input.append(b);
        }
        // A cut in the middle of a multi-byte character would draw junk.
        while (self.input.items.len > 0 and !std.unicode.utf8ValidateSlice(self.input.items)) _ = self.input.pop();
    }

    fn enter(self: *Tour) !void {
        if (std.mem.trim(u8, self.input.items, " \t").len > 0) {
            const q = try self.allocator.dupe(u8, self.input.items);
            defer self.allocator.free(q);
            try self.ask(q);
        } else self.next();
    }

    pub fn handleKey(self: *Tour, key: input.Key, mods: input.Mods) !Effect {
        if (!self.open) return .consumed;
        switch (key) {
            .escape => self.close(),
            .enter, .kp_enter => try self.enter(),
            .right => self.next(),
            .left => self.back(),
            .tab => if (mods.shift) self.back() else self.next(),
            .home => self.step = 0,
            .end => self.step = steps.len - 1,
            .backspace => deleteLast(&self.input),
            .up => self.scrollBy(-1),
            .down => self.scrollBy(1),
            .page_up => self.scrollBy(-4),
            .page_down => self.scrollBy(4),
            else => {},
        }
        return if (self.open) .consumed else .closed;
    }

    pub fn scrollBy(self: *Tour, delta: i64) void {
        const cur: i64 = @intCast(self.scroll);
        const lines: i64 = @intCast(self.answerLineCount());
        self.scroll = @intCast(std.math.clamp(cur + delta, 0, @max(lines - 1, 0)));
    }

    fn answerWidth(self: *const Tour) usize {
        const l = layout(self.last_rows, self.last_cols) orelse return 60;
        return l.inner_w -| 2;
    }

    fn answerLineCount(self: *const Tour) usize {
        var it = Wrap{ .text = self.answerText(), .width = @max(self.answerWidth(), 8) };
        var n: usize = 0;
        while (it.next()) |_| n += 1;
        return n;
    }

    // -------------------------------------------------------- mouse

    pub fn handleClick(self: *Tour, col: u16, row: u16) !Effect {
        if (!self.open) return .consumed;
        const l = layout(self.last_rows, self.last_cols) orelse return .consumed;
        if (row == l.y0 + 1) {
            if (l.dotAt(col)) |i| self.goTo(i);
            return .consumed;
        }
        if (row == l.foot_y) {
            switch (l.buttonAt(col, self.step)) {
                .none => {},
                .back => self.back(),
                .next => self.next(),
                .skip => self.close(),
            }
            return if (self.open) .consumed else .closed;
        }
        if (l.starters_n > 0 and row >= l.starters_y and row < l.starters_y + l.starters_n) {
            if (col > l.x0 and col < l.x0 + l.w - 1) try self.askStarter(row - l.starters_y);
        }
        return .consumed;
    }

    pub fn handleWheel(self: *Tour, up: bool) void {
        self.scrollBy(if (up) -2 else 2);
    }

    // ------------------------------------------------------- drawing

    const bg: u32 = 0x101810;
    const fg: u32 = 0xE0E8E0;
    const frame_fg: u32 = 0x3FA84A;
    const accent: u32 = 0x7CFF8A;
    const dim_fg: u32 = 0x8FA08F;
    const key_fg: u32 = 0xFFD75F;
    const ai_fg: u32 = 0x9BD4FF;
    const btn_bg: u32 = 0x24382A;
    const btn_primary_bg: u32 = 0x2E7D32;

    /// Draws the popup over a rows x cols grid.
    pub fn draw(self: *Tour, cells: []Cell, marks: []@import("../renderer/frame.zig").Mark, rows: u16, cols_in: u16) void {
        if (!self.open) return;
        self.last_rows = rows;
        self.last_cols = cols_in;
        const cols: usize = cols_in;
        if (cells.len < @as(usize, rows) * cols or marks.len < @as(usize, rows) * cols) return;
        const l = layout(rows, cols_in) orelse {
            if (rows == 0 or cols < 8) return;
            const r: usize = rows - 1;
            const bar = cells[r * cols ..][0..cols];
            palette.fill(bar, ' ', fg, 0x1F5F2F);
            _ = palette.put(bar, " AI Walkthrough: too small. Esc closes. ", 0xFFFFFF, 0x1F5F2F);
            @memset(marks[r * cols ..][0..cols], .none);
            return;
        };
        var y: usize = 0;
        while (y < l.h) : (y += 1) {
            const ay = l.y0 + y;
            const rowc = cells[ay * cols ..][0..cols];
            const box = rowc[l.x0 .. l.x0 + l.w];
            palette.fill(box, ' ', fg, bg);
            box[0].char = '│';
            box[l.w - 1].char = '│';
            box[0].fg_color = frame_fg;
            box[l.w - 1].fg_color = frame_fg;
            @memset(marks[ay * cols + l.x0 ..][0..l.w], .none);
        }
        const inner_x = l.x0 + 2;
        const inner_w = l.inner_w;

        // Top and bottom borders.
        const top = self.boxRow(cells, cols, l, 0);
        hline(top, '┌', '─', '┐');
        _ = palette.put(top[2..], " AI Walkthrough · YouNeeK Death Terminal ", accent, bg);
        const bottom = self.boxRow(cells, cols, l, l.h - 1);
        hline(bottom, '└', '─', '┘');
        _ = palette.put(bottom[2..], " Esc closes · reopen: Command Palette → AI Walkthrough ", dim_fg, bg);

        // Heading: "2/7  Tabs & Panes" and the step dots.
        const s = steps[self.step];
        {
            const row = cells[(l.y0 + 1) * cols + inner_x ..][0..inner_w];
            var hb: [96]u8 = undefined;
            const text = std.fmt.bufPrint(&hb, "{d}/{d}  {s}", .{ self.step + 1, steps.len, s.title }) catch s.title;
            const used = palette.put(row, text, accent, bg);
            for (row[0..used]) |*c| c.bold = true;
            var i: usize = 0;
            while (i < steps.len) : (i += 1) {
                const dx = l.dotX(i) - inner_x;
                if (dx >= row.len) break;
                row[dx].char = if (i == self.step) '●' else '○';
                row[dx].fg_color = if (i == self.step) accent else dim_fg;
            }
        }

        // Body: intro, then the shortcuts.
        {
            var by: usize = 0;
            var it = Wrap{ .text = s.intro, .width = inner_w -| 1 };
            while (it.next()) |line| {
                if (by >= l.body_n) break;
                _ = palette.put(cells[(l.body_y + by) * cols + inner_x ..][0..inner_w], line, fg, bg);
                by += 1;
            }
            var kb: [48]u8 = undefined;
            var kw: usize = 0;
            for (s.entries) |e| kw = @max(kw, textWidth(entryKeys(e, self.bindings, &kb, self.mac)));
            kw = @min(kw, keys_col_max);
            for (s.entries) |e| {
                if (by >= l.body_n) break;
                const row = cells[(l.body_y + by) * cols + inner_x ..][0..inner_w];
                const keys = entryKeys(e, self.bindings, &kb, self.mac);
                const used = palette.put(row[1..], keys, key_fg, bg);
                _ = used;
                if (kw + 3 < row.len) _ = palette.put(row[1 + kw + 2 ..], e.text, fg, bg);
                by += 1;
            }
        }

        // Ask the AI.
        {
            const sep = self.boxRow(cells, cols, l, l.sep_y - l.y0);
            hline(sep, '├', '─', '┤');
            _ = palette.put(sep[2..], " Ask the AI ", accent, bg);
            var i: usize = 0;
            while (i < l.starters_n) : (i += 1) {
                const row = cells[(l.starters_y + i) * cols + inner_x ..][0..inner_w];
                var sb: [8]u8 = undefined;
                const n = std.fmt.bufPrint(&sb, "[{d}] ", .{i + 1}) catch "";
                const used = palette.put(row[1..], n, key_fg, bg);
                _ = palette.put(row[1 + used ..], starters[i], ai_fg, bg);
            }
            const irow = cells[l.input_y * cols + inner_x ..][0..inner_w];
            if (self.input.items.len == 0) {
                const used = palette.put(irow, "› ", accent, bg);
                irow[used].char = '█';
                irow[used].fg_color = accent;
                _ = palette.put(irow[used + 1 ..], " type a question about Death Terminal, then Enter", dim_fg, bg);
            } else {
                var ib: [max_input + 8]u8 = undefined;
                const text = std.fmt.bufPrint(&ib, "› {s}\u{2588}", .{tailFit(self.input.items, inner_w -| 3)}) catch "› ";
                _ = palette.put(irow, text, fg, bg);
            }
            self.drawAnswer(cells, cols, l);
        }

        // Footer: hint and buttons.
        {
            const row = cells[l.foot_y * cols + inner_x ..][0..inner_w];
            const btn = l.buttons(self.step);
            const hint = " ←/→ steps · Enter next/ask · Esc close";
            if (textWidth(hint) + 2 < btn.first_x - inner_x) _ = palette.put(row, hint, dim_fg, bg);
            const last = self.isLast();
            self.drawButton(cells, cols, l.foot_y, btn.back, " ← Back ", self.step > 0, false);
            self.drawButton(cells, cols, l.foot_y, btn.next, if (last) " Done ✓ " else " Next → ", true, true);
            if (btn.skip.x1 > btn.skip.x0) self.drawButton(cells, cols, l.foot_y, btn.skip, " Skip ", true, false);
        }
    }

    fn drawButton(self: *const Tour, cells: []Cell, cols: usize, y: usize, r: XRange, text: []const u8, enabled: bool, primary: bool) void {
        _ = self;
        if (r.x1 <= r.x0) return;
        const row = cells[y * cols + r.x0 ..][0 .. r.x1 - r.x0];
        const b: u32 = if (primary) btn_primary_bg else btn_bg;
        const f: u32 = if (!enabled) 0x5A6A5A else if (primary) 0xFFFFFF else fg;
        palette.fill(row, ' ', f, b);
        _ = palette.put(row, text, f, b);
        if (primary) for (row) |*c| {
            c.bold = true;
        };
    }

    fn boxRow(self: *const Tour, cells: []Cell, cols: usize, l: Layout, rel: usize) []Cell {
        _ = self;
        return cells[(l.y0 + rel) * cols + l.x0 ..][0..l.w];
    }

    fn drawAnswer(self: *const Tour, cells: []Cell, cols: usize, l: Layout) void {
        if (l.answer_n == 0) return;
        const inner_x = l.x0 + 2;
        const inner_w = l.inner_w;
        const head = cells[l.answer_y * cols + inner_x ..][0..inner_w];
        if (self.state == .none) {
            _ = palette.put(head, "Answers come from Grok if set up, else the built-in offline AI.", dim_fg, bg);
            if (l.answer_n > 1) _ = palette.put(cells[(l.answer_y + 1) * cols + inner_x ..][0..inner_w], "Press 1, 2 or 3 for the examples, or type your own.", dim_fg, bg);
            return;
        }
        _ = palette.put(head, self.label(), if (self.state == .offline or self.state == .waiting) key_fg else ai_fg, bg);
        var it = Wrap{ .text = self.answerText(), .width = @max(inner_w -| 2, 8) };
        var skip = self.scroll;
        while (skip > 0) : (skip -= 1) _ = it.next() orelse break;
        var r: usize = 1;
        var more = false;
        while (r < l.answer_n) : (r += 1) {
            const line = it.next() orelse break;
            _ = palette.put(cells[(l.answer_y + r) * cols + inner_x + 1 ..][0 .. inner_w - 1], line, fg, bg);
        }
        if (it.next() != null) more = true;
        if (more) {
            const last = cells[(l.answer_y + l.answer_n - 1) * cols + inner_x ..][0..inner_w];
            last[inner_w - 1].char = '▼';
            last[inner_w - 1].fg_color = key_fg;
        }
    }
};

// ----------------------------------------------------------------- layout

pub const XRange = struct { x0: usize = 0, x1: usize = 0 };
pub const ButtonKind = enum { none, back, next, skip };

pub const Layout = struct {
    x0: usize,
    y0: usize,
    w: usize,
    h: usize,
    inner_w: usize,
    body_y: usize,
    body_n: usize,
    sep_y: usize,
    starters_y: usize,
    starters_n: usize,
    input_y: usize,
    answer_y: usize,
    answer_n: usize,
    foot_y: usize,

    /// Column of step dot i (on the heading row).
    pub fn dotX(self: Layout, i: usize) usize {
        const first = self.x0 + 2 + self.inner_w - steps.len * 2;
        return first + i * 2;
    }

    pub fn dotAt(self: Layout, col: u16) ?usize {
        const first = self.dotX(0);
        if (col < first) return null;
        const i = (col - first) / 2;
        return if (i < steps.len) i else null;
    }

    pub const Buttons = struct { back: XRange, next: XRange, skip: XRange, first_x: usize };

    /// Button columns, right-aligned in the footer row.
    pub fn buttons(self: Layout, step: usize) Buttons {
        const right = self.x0 + 2 + self.inner_w;
        const last = step + 1 == steps.len;
        const next_w = textWidth(if (last) " Done ✓ " else " Next → ");
        const back_w = textWidth(" ← Back ");
        const skip_w = textWidth(" Skip ");
        var x = right;
        const next: XRange = .{ .x0 = x - next_w, .x1 = x };
        x = next.x0 - 1;
        const back: XRange = .{ .x0 = x - back_w, .x1 = x };
        x = back.x0 - 1;
        var skip: XRange = .{};
        if (!last) {
            skip = .{ .x0 = x - skip_w, .x1 = x };
            x = skip.x0;
        } else x = back.x0;
        return .{ .back = back, .next = next, .skip = skip, .first_x = x };
    }

    pub fn buttonAt(self: Layout, col: u16, step: usize) ButtonKind {
        const b = self.buttons(step);
        if (col >= b.next.x0 and col < b.next.x1) return .next;
        if (col >= b.back.x0 and col < b.back.x1) return .back;
        if (b.skip.x1 > b.skip.x0 and col >= b.skip.x0 and col < b.skip.x1) return .skip;
        return .none;
    }
};

/// Where the popup goes in a rows x cols grid (null = too small).
pub fn layout(rows: u16, cols: u16) ?Layout {
    if (rows < 12 or cols < 44) return null;
    const w: usize = @min(@as(usize, cols) - 2, 92);
    const h: usize = @min(@as(usize, rows) - 2, 30);
    const x0: usize = (cols - w) / 2;
    const y0: usize = (rows - h) / 2;
    const free: usize = h - 6;
    const starters_n: usize = if (h >= 18) starters.len else 0;
    const left = free - starters_n;
    const answer_n: usize = @max(3, left * 2 / 5);
    const body_n: usize = left - @min(answer_n, left);
    const body_y: usize = y0 + 2;
    const sep_y = body_y + body_n;
    const starters_y = sep_y + 1;
    const input_y = starters_y + starters_n;
    return .{
        .x0 = x0,
        .y0 = y0,
        .w = w,
        .h = h,
        .inner_w = w - 4,
        .body_y = body_y,
        .body_n = body_n,
        .sep_y = sep_y,
        .starters_y = starters_y,
        .starters_n = starters_n,
        .input_y = input_y,
        .answer_y = input_y + 1,
        .answer_n = answer_n,
        .foot_y = y0 + h - 2,
    };
}

// ----------------------------------------------------------------- helpers

fn hline(cells: []Cell, l: u21, m: u21, r: u21) void {
    for (cells) |*c| {
        c.char = m;
        c.fg_color = Tour.frame_fg;
    }
    cells[0].char = l;
    cells[cells.len - 1].char = r;
}

fn textWidth(text: []const u8) usize {
    var n: usize = 0;
    var it = (std.unicode.Utf8View.init(text) catch return text.len).iterator();
    while (it.nextCodepoint()) |cp| n += unicode.width(cp);
    return n;
}

fn deleteLast(buf: *std.ArrayList(u8)) void {
    var n = buf.items.len;
    if (n == 0) return;
    n -= 1;
    while (n > 0 and buf.items[n] & 0xC0 == 0x80) n -= 1;
    buf.items.len = n;
}

/// The end of "text" that fits in "cols" columns.
fn tailFit(text: []const u8, cols: usize) []const u8 {
    var start: usize = 0;
    while (textWidth(text[start..]) > cols and start < text.len) {
        start += 1;
        while (start < text.len and text[start] & 0xC0 == 0x80) start += 1;
    }
    return text[start..];
}

/// Copies a model answer: no control characters, no markdown markers.
fn appendClean(out: *std.ArrayList(u8), text: []const u8) void {
    var i: usize = 0;
    while (i < text.len and out.items.len < max_answer) : (i += 1) {
        const c = text[i];
        if (c == '*' or c == '`') continue;
        if (c == '\r') continue;
        if (c == '\n') {
            out.append('\n') catch return;
            continue;
        }
        if (c < 0x20 or c == 0x7f) {
            out.append(' ') catch return;
            continue;
        }
        out.append(c) catch return;
    }
    // Do not end in the middle of a multi-byte character (the stream is partial).
    while (out.items.len > 0 and !std.unicode.utf8ValidateSlice(out.items)) _ = out.pop();
}

/// Word wrap by display columns. Lines are slices of "text".
pub const Wrap = struct {
    text: []const u8,
    width: usize,
    pos: usize = 0,

    pub fn next(self: *Wrap) ?[]const u8 {
        const txt = self.text;
        if (self.pos >= txt.len or self.width == 0) return null;
        const start = self.pos;
        var i = start;
        var col: usize = 0;
        var last_space: ?usize = null;
        while (i < txt.len) {
            const b = txt[i];
            if (b == '\n') {
                self.pos = i + 1;
                return txt[start..i];
            }
            const cl = std.unicode.utf8ByteSequenceLength(b) catch 1;
            const end = @min(i + cl, txt.len);
            const cp = std.unicode.utf8Decode(txt[i..end]) catch 0xFFFD;
            const w: usize = unicode.width(cp);
            if (col + w > self.width) {
                // The line ends exactly at a space: nothing to carry over.
                if (b == ' ') {
                    self.pos = i + 1;
                    return txt[start..i];
                }
                if (last_space) |sp| {
                    self.pos = sp + 1;
                    return txt[start..sp];
                }
                if (i == start) {
                    self.pos = end;
                    return txt[start..end];
                }
                self.pos = i;
                return txt[start..i];
            }
            if (b == ' ') last_space = i;
            col += w;
            i = end;
        }
        self.pos = txt.len;
        return txt[start..txt.len];
    }
};

// ------------------------------------------------------------------- tests

const t = std.testing;
const frame = @import("../renderer/frame.zig");

const TmpMarker = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn init() !TmpMarker {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = try tmp.dir.realpathAlloc(t.allocator, ".");
        defer t.allocator.free(dir);
        const path = try std.fs.path.join(t.allocator, &.{ dir, "death-terminal", "tour.txt" });
        return .{ .tmp = tmp, .path = path };
    }

    fn deinit(self: *TmpMarker) void {
        t.allocator.free(self.path);
        self.tmp.cleanup();
    }
};

const Screen = struct {
    cells: []Cell,
    marks: []frame.Mark,
    rows: u16,
    cols: u16,

    fn init(rows: u16, cols: u16) !Screen {
        const n = @as(usize, rows) * cols;
        const cells = try t.allocator.alloc(Cell, n);
        @memset(cells, Cell.init());
        const marks = try t.allocator.alloc(frame.Mark, n);
        @memset(marks, .none);
        return .{ .cells = cells, .marks = marks, .rows = rows, .cols = cols };
    }

    fn deinit(self: *Screen) void {
        t.allocator.free(self.cells);
        t.allocator.free(self.marks);
    }

    /// True when some row contains "needle".
    fn has(self: *const Screen, needle: []const u8) bool {
        var buf: [1024]u8 = undefined;
        var y: usize = 0;
        while (y < self.rows) : (y += 1) {
            var n: usize = 0;
            for (self.cells[y * self.cols ..][0..self.cols]) |c| {
                if (c.width == 0) continue;
                const ch: u21 = if (c.char == 0) ' ' else c.char;
                n += std.unicode.utf8Encode(ch, buf[n..]) catch 0;
            }
            if (std.mem.indexOf(u8, buf[0..n], needle) != null) return true;
        }
        return false;
    }
};

fn newTour(mac: bool) Tour {
    var tour = Tour.init(t.allocator);
    tour.mac = mac;
    return tour;
}

var test_bindings = events.Bindings.defaults();

test "walkthrough steps: next, back, jump, and Done closes on the last step" {
    var tm = try TmpMarker.init();
    defer tm.deinit();
    var tour = newTour(false);
    defer tour.deinit();
    tour.setupAuto(tm.path, false, 0);
    tour.show();
    try t.expect(tour.open);
    try t.expectEqual(@as(usize, 0), tour.step);
    tour.back();
    try t.expectEqual(@as(usize, 0), tour.step);
    tour.next();
    tour.next();
    try t.expectEqual(@as(usize, 2), tour.step);
    tour.back();
    try t.expectEqual(@as(usize, 1), tour.step);
    tour.goTo(steps.len - 1);
    try t.expect(tour.isLast());
    tour.goTo(99); // out of range: ignored
    try t.expect(tour.isLast());
    tour.next();
    try t.expect(!tour.open);
    try t.expect(hasSeen(tm.path));
}

test "walkthrough opens once: marker is written on close and read on the next start" {
    var tm = try TmpMarker.init();
    defer tm.deinit();
    {
        var tour = newTour(false);
        defer tour.deinit();
        tour.setupAuto(tm.path, false, 1000);
        try t.expect(tour.auto_pending);
        try t.expect(!hasSeen(tm.path));
        // Not before its first check time.
        try t.expect(!tour.autoDue(1000));
        try t.expect(tour.autoDue(2500));
        try t.expect(tour.autoCheck(false, true, 2500));
        try t.expect(tour.open);
        try t.expect(!tour.auto_pending);
        // Still not marked while it is open: a crash shows it again.
        try t.expect(!hasSeen(tm.path));
        _ = try tour.handleKey(.escape, .{});
        try t.expect(!tour.open);
        try t.expect(hasSeen(tm.path));
    }
    {
        var again = newTour(false);
        defer again.deinit();
        again.setupAuto(tm.path, false, 0);
        try t.expect(!again.auto_pending);
        try t.expect(again.autoTimeout(0) == null);
        try t.expect(!again.autoCheck(false, true, 99999));
        try t.expect(!again.open);
    }
    // Deleting the marker brings it back.
    try std.fs.cwd().deleteFile(tm.path);
    var third = newTour(false);
    defer third.deinit();
    third.setupAuto(tm.path, false, 0);
    try t.expect(third.auto_pending);
}

test "walkthrough waits for sign-in and never opens when disabled" {
    var tm = try TmpMarker.init();
    defer tm.deinit();
    var tour = newTour(false);
    defer tour.deinit();
    tour.setupAuto(tm.path, false, 0);
    // Gate on, not signed in yet: stays closed and asks again later.
    try t.expect(!tour.autoCheck(true, false, 2000));
    try t.expect(!tour.open);
    try t.expect(tour.auto_pending);
    try t.expectEqual(@as(i64, 4000), tour.next_check_ms);
    try t.expect(!tour.autoDue(3000));
    // Signed in: opens.
    try t.expect(tour.autoCheck(true, true, 4000));
    try t.expect(tour.open);

    var off = newTour(false);
    defer off.deinit();
    off.setupAuto(tm.path, true, 0); // DT_NO_TOUR
    try t.expect(!off.auto_pending);
    var none = newTour(false);
    defer none.deinit();
    none.setupAuto(null, false, 0); // no state folder
    try t.expect(!none.auto_pending);
    try t.expect(!none.autoCheck(false, true, 0));

    try t.expect(shouldAutoOpen(false, false, false, false));
    try t.expect(shouldAutoOpen(false, false, true, true));
    try t.expect(!shouldAutoOpen(false, false, true, false));
    try t.expect(!shouldAutoOpen(true, false, false, true));
    try t.expect(!shouldAutoOpen(false, true, false, true));
}

test "walkthrough does not touch the disk unless it is closed" {
    var tm = try TmpMarker.init();
    defer tm.deinit();
    var tour = newTour(false);
    defer tour.deinit();
    tour.setupAuto(tm.path, false, 0);
    tour.show();
    tour.close();
    try t.expect(hasSeen(tm.path));
    const text = try std.fs.cwd().readFileAlloc(t.allocator, tm.path, 1024);
    defer t.allocator.free(text);
    try t.expect(std.mem.indexOf(u8, text, "seen=1") != null);
    // Closing twice is harmless.
    tour.close();
    // A tour with no marker (tests, no state folder) closes without writing.
    var bare = newTour(false);
    defer bare.deinit();
    bare.show();
    bare.close();
    try t.expect(!bare.open);
}

test "walkthrough reopens from the palette entry any time" {
    // The palette entry is an action with a title, listed like the others.
    try t.expectEqualStrings("AI Walkthrough — How to use Death Terminal", Action.ai_tour.title().?);
    try t.expectEqualStrings(palette_title, Action.ai_tour.title().?);
    try t.expectEqual(Action.ai_tour, Action.parse("ai_tour").?);
    var pal = try palette.Palette.init(t.allocator, .commands, "");
    defer pal.deinit();
    var cb: [48]u8 = undefined;
    inline for (@typeInfo(Action).Enum.fields) |f| {
        const act: Action = @enumFromInt(f.value);
        if (act.title()) |ttl| try pal.addItem(.action, ttl, events.chordLabel(&events.bindings, act, &cb) orelse "", f.value, false);
    }
    _ = try pal.handleText("walkthrough");
    try t.expectEqual(@as(usize, 1), pal.visibleCount());
    const picked = (try pal.handleText("\r")).pick.action;
    try t.expectEqual(@as(usize, @intFromEnum(Action.ai_tour)), picked);

    var tm = try TmpMarker.init();
    defer tm.deinit();
    var tour = newTour(false);
    defer tour.deinit();
    tour.setupAuto(tm.path, false, 0);
    tour.show();
    tour.goTo(3);
    try tour.input.appendSlice("half typed");
    _ = try tour.handleKey(.escape, .{});
    try t.expect(!tour.open);
    // Picking the entry later starts again from step 1 with a clean box.
    tour.show();
    try t.expect(tour.open);
    try t.expectEqual(@as(usize, 0), tour.step);
    try t.expectEqual(@as(usize, 0), tour.input.items.len);
    try t.expect(tour.state == .none);
    // Nothing nags: it was seen, and reopening does not change that.
    try t.expect(hasSeen(tm.path));
}

test "shortcuts shown are the real chords, Cmd on macOS and Ctrl elsewhere" {
    var b: [48]u8 = undefined;
    const d = &test_bindings;
    try t.expectEqualStrings("Ctrl+Shift+E", chordText(d, .split_right, &b, false).?);
    try t.expectEqualStrings("Cmd+E", chordText(d, .split_right, &b, true).?);
    try t.expectEqualStrings("Ctrl+Shift+O", chordText(d, .split_down, &b, false).?);
    try t.expectEqualStrings("Ctrl+Shift+P", chordText(d, .command_palette, &b, false).?);
    try t.expectEqualStrings("Cmd+P", chordText(d, .command_palette, &b, true).?);
    try t.expectEqualStrings("Ctrl+Shift+Q", chordText(d, .ai_ask, &b, false).?);
    try t.expectEqualStrings("Cmd+Shift+Q", chordText(d, .ai_ask, &b, true).?);
    try t.expectEqualStrings("Ctrl+Shift+T", chordText(d, .new_tab, &b, false).?);
    try t.expectEqualStrings("Cmd+T", chordText(d, .new_tab, &b, true).?);
    try t.expectEqualStrings("Alt+1", chordText(d, .goto_tab_1, &b, false).?);
    try t.expectEqualStrings("Option+1", chordText(d, .goto_tab_1, &b, true).?);
    try t.expectEqualStrings("Alt+Left", chordText(d, .focus_left, &b, false).?);
    try t.expectEqualStrings("Option+Left", chordText(d, .focus_left, &b, true).?);
    try t.expectEqualStrings("Ctrl+Shift+H", chordText(d, .share_pane, &b, false).?);
    try t.expectEqualStrings("Cmd+Shift+H", chordText(d, .share_pane, &b, true).?);
    try t.expectEqualStrings("Tab", chordText(d, .ai_accept, &b, false).?);
    try t.expectEqualStrings("Esc", chordText(d, .ai_dismiss, &b, true).?);
    try t.expectEqualStrings("Ctrl+Alt+T", chordText(d, .time_travel, &b, false).?);
    try t.expectEqualStrings("Cmd+Option+T", chordText(d, .time_travel, &b, true).?);
    // The reopen entry has no default chord: it is in the palette.
    try t.expect(chordText(d, .ai_tour, &b, false) == null);
    // On this OS, chordLabel (the palette's own text) agrees with ours.
    for ([_]Action{ .split_right, .ai_ask, .new_tab, .command_palette, .share_join }) |act| {
        var b2: [48]u8 = undefined;
        try t.expectEqualStrings(events.chordLabel(d, act, &b2).?, chordText(d, act, &b, builtin.os.tag == .macos).?);
    }
}

test "every shortcut in the walkthrough is bound by default" {
    const d = &test_bindings;
    var b: [48]u8 = undefined;
    for (steps) |s| {
        for ([2][]const Entry{ s.entries, s.extras }) |list| for (list) |e| {
            if (e.action) |a| {
                if (chordText(d, a, &b, false) == null) {
                    std.debug.print("unbound action in the walkthrough: {s}\n", .{@tagName(a)});
                    return error.UnboundShortcut;
                }
            } else try t.expect(e.keys.len > 0);
            try t.expect(e.text.len > 0);
        };
    }
}

test "every step fits an 80x24 window on both platforms" {
    const l = layout(24, 80).?;
    for ([_]bool{ false, true }) |mac| for (steps) |s| {
        var it = Wrap{ .text = s.intro, .width = l.inner_w - 1 };
        var lines: usize = 0;
        while (it.next()) |_| lines += 1;
        try t.expect(lines <= 2);
        try t.expect(lines + s.entries.len <= l.body_n);
        var b: [48]u8 = undefined;
        var kw: usize = 0;
        for (s.entries) |e| kw = @max(kw, textWidth(entryKeys(e, &test_bindings, &b, mac)));
        try t.expect(kw <= keys_col_max);
        for (s.entries) |e| {
            // " " + keys column + 2 gap + text must fit the inner width.
            if (1 + kw + 2 + textWidth(e.text) > l.inner_w) {
                std.debug.print("too wide for 80 columns: {s}\n", .{e.text});
                return error.TooWide;
            }
        }
    };
}

test "typing, Enter, digits, editing and Esc" {
    var tm = try TmpMarker.init();
    defer tm.deinit();
    var tour = newTour(false);
    defer tour.deinit();
    tour.setupAuto(tm.path, false, 0);
    tour.show();
    // Empty Enter moves on.
    _ = try tour.handleText("\r");
    try t.expectEqual(@as(usize, 1), tour.step);
    // Digits pick a starter question only while the box is empty.
    _ = try tour.handleText("1");
    try t.expectEqualStrings(starters[0], tour.asked.items);
    try t.expect(tour.takeAsk() != null);
    _ = try tour.handleText("h");
    _ = try tour.handleText("i");
    _ = try tour.handleText("2");
    try t.expectEqualStrings("hi2", tour.input.items);
    _ = try tour.handleKey(.backspace, .{});
    try t.expectEqualStrings("hi", tour.input.items);
    _ = try tour.handleText("é");
    _ = try tour.handleKey(.backspace, .{});
    try t.expectEqualStrings("hi", tour.input.items); // a whole character goes
    _ = try tour.handleText("\x15");
    try t.expectEqual(@as(usize, 0), tour.input.items.len);
    // Control bytes and Alt+key never reach the box.
    _ = try tour.handleText("\x01");
    _ = try tour.handleText("\x1bx");
    try t.expectEqual(@as(usize, 0), tour.input.items.len);
    // Arrows and Tab move between steps; Home/End jump.
    tour.goTo(2);
    _ = try tour.handleKey(.right, .{});
    try t.expectEqual(@as(usize, 3), tour.step);
    _ = try tour.handleKey(.left, .{});
    _ = try tour.handleKey(.tab, .{ .shift = true });
    try t.expectEqual(@as(usize, 1), tour.step);
    _ = try tour.handleKey(.tab, .{});
    try t.expectEqual(@as(usize, 2), tour.step);
    _ = try tour.handleKey(.end, .{});
    try t.expect(tour.isLast());
    _ = try tour.handleKey(.home, .{});
    try t.expectEqual(@as(usize, 0), tour.step);
    // Typed question, then Enter asks (and does not change the step).
    try tour.input.appendSlice("  how do I zoom?  ");
    const eff = try tour.handleKey(.enter, .{});
    try t.expect(eff == .consumed);
    try t.expectEqualStrings("how do I zoom?", tour.asked.items);
    try t.expectEqual(@as(usize, 0), tour.step);
    try t.expectEqual(@as(usize, 0), tour.input.items.len);
    // Limits: the box stops at max_input.
    for (0..max_input + 20) |_| _ = try tour.handleText("a");
    try t.expectEqual(@as(usize, max_input), tour.input.items.len);
    // Esc closes and says so.
    try t.expect((try tour.handleText("\x1b")) == .closed);
    try t.expect(!tour.open);
    // A closed tour ignores input.
    try t.expect((try tour.handleText("x")) == .consumed);
    try t.expectEqual(@as(usize, max_input), tour.input.items.len);
}

test "paste keeps one line and drops control characters" {
    var tour = newTour(false);
    defer tour.deinit();
    try tour.paste("ignored: closed");
    try t.expectEqual(@as(usize, 0), tour.input.items.len);
    tour.show();
    try tour.paste("how do\r\nI split\x1b[31m panes\t?\n");
    try t.expectEqualStrings("how do I split[31m panes ? ", tour.input.items);
    tour.input.clearRetainingCapacity();
    var big: [400]u8 = undefined;
    @memset(&big, 'x');
    try tour.paste(&big);
    try t.expectEqual(@as(usize, max_input), tour.input.items.len);
}

test "asking shows the guide at once and hands the question to the window" {
    var tour = newTour(false);
    defer tour.deinit();
    tour.show();
    try tour.ask("How do I split panes?");
    try t.expect(tour.state == .waiting);
    try t.expect(std.mem.indexOf(u8, tour.answerText(), "Ctrl+Shift+E") != null);
    try t.expect(std.mem.indexOf(u8, tour.answerText(), "Split the pane to the right") != null);
    try t.expectEqualStrings("How do I split panes?", tour.takeAsk().?);
    try t.expect(tour.takeAsk() == null);
    // The same text with Mac chords.
    tour.mac = true;
    try tour.ask("How do I split panes?");
    try t.expect(std.mem.indexOf(u8, tour.answerText(), "Cmd+E") != null);
    try t.expect(std.mem.indexOf(u8, tour.answerText(), "Ctrl+") == null);
    // A question while another is running cancels the old one.
    _ = tour.takeCancel();
    try tour.ask("and SSH?");
    try t.expect(tour.takeCancel());
    try t.expect(!tour.takeCancel());
    // Blank questions do nothing.
    const before = tour.asked.items.len;
    try tour.ask("   ");
    try t.expectEqual(before, tour.asked.items.len);
}

test "the AI answer replaces the guide as it streams, and failure keeps the guide" {
    var tour = newTour(false);
    defer tour.deinit();
    tour.show();
    try tour.ask("How do I split panes?");
    _ = tour.takeAsk();
    try t.expect(!tour.pullAi("", false, false, "AI: built-in")); // nothing yet
    try t.expect(tour.pullAi("Press Ctrl+", false, false, "AI: built-in"));
    try t.expect(tour.state == .streaming);
    try t.expectEqualStrings("Press Ctrl+", tour.answerText());
    try t.expect(std.mem.indexOf(u8, tour.label(), "AI: built-in") != null);
    try t.expect(tour.pullAi("Press **Ctrl+Shift+E** to `split` right.\x1b[2J", true, false, "AI: built-in"));
    try t.expect(tour.state == .done);
    try t.expectEqualStrings("Press Ctrl+Shift+E to split right. [2J", tour.answerText());
    try t.expect(std.mem.indexOf(u8, tour.label(), "typing") == null);

    // Offline: the engine failed, the guide stays.
    try tour.ask("How do I connect over SSH?");
    _ = tour.takeAsk();
    try t.expect(tour.pullAi("", true, true, "AI offline"));
    try t.expect(tour.state == .offline);
    try t.expect(std.mem.indexOf(u8, tour.answerText(), "--ssh NAME") != null);
    try t.expect(std.mem.indexOf(u8, tour.label(), "--ai-setup") != null);
    // While the built-in model downloads, the label says so.
    try tour.ask("How do I split panes?");
    _ = tour.takeAsk();
    try t.expect(tour.pullAi("", true, true, "AI: downloading 12%"));
    try t.expect(tour.state == .offline);
    try t.expect(std.mem.indexOf(u8, tour.label(), "downloading 12%") != null);
    try t.expect(std.mem.indexOf(u8, tour.label(), "ask again") != null);
    // A late update for an old question is ignored.
    try t.expect(!tour.pullAi("stale", true, false, "AI"));

    // Done with no text counts as offline too.
    try tour.ask("What is a pane?");
    _ = tour.takeAsk();
    try t.expect(tour.pullAi("  \n", true, false, "AI"));
    try t.expect(tour.state == .offline);

    // No AI engine at all (config.ai.enabled = false).
    try tour.ask("How do I use the AI offline?");
    _ = tour.takeAsk();
    tour.aiUnavailable();
    try t.expect(tour.state == .offline);
    try t.expect(std.mem.indexOf(u8, tour.answerText(), "--ai-setup") != null);
    // Updates for a closed popup are dropped.
    tour.close();
    try t.expect(!tour.pullAi("late", true, false, "AI"));
}

test "closing while the AI is answering asks the window to cancel it" {
    var tour = newTour(false);
    defer tour.deinit();
    tour.show();
    try tour.ask("How do I split panes?");
    _ = tour.takeAsk();
    try t.expect(!tour.takeCancel());
    tour.close();
    try t.expect(tour.takeCancel());
    // Reopening while one is running also cancels it.
    tour.show();
    try tour.ask("tabs?");
    _ = tour.takeAsk();
    tour.show();
    try t.expect(tour.takeCancel());
}

test "guide picks the right step for a question" {
    try t.expectEqual(@as(?usize, 1), matchStep("How do I split panes?"));
    try t.expectEqual(@as(?usize, 1), matchStep("how to open a new TAB"));
    try t.expectEqual(@as(?usize, 4), matchStep("How do I connect over SSH?"));
    try t.expectEqual(@as(?usize, 4), matchStep("share my terminal with a friend"));
    try t.expectEqual(@as(?usize, 5), matchStep("How do I use the AI offline?"));
    try t.expectEqual(@as(?usize, 5), matchStep("does it work without internet? where is the model"));
    try t.expectEqual(@as(?usize, 2), matchStep("explain my last error"));
    try t.expectEqual(@as(?usize, 3), matchStep("how do I change the theme"));
    try t.expectEqual(@as(?usize, 6), matchStep("can I rewind with time travel"));
    try t.expectEqual(@as(?usize, 0), matchStep("how do I zoom in"));
    try t.expect(matchStep("what is the weather") == null);
    try t.expect(matchStep("") == null);
    // "ai" is a whole word, not part of "explain" or "again".
    try t.expect(!keywordHit("again", "ai"));
    try t.expect(keywordHit("use ai now", "ai"));
    try t.expect(keywordHit("two tabs", "tab"));
    try t.expect(keywordHit("splitting it", "split"));

    var buf = std.ArrayList(u8).init(t.allocator);
    defer buf.deinit();
    try guideAnswer(buf.writer(), "what is the weather", &test_bindings, false);
    try t.expect(std.mem.indexOf(u8, buf.items, "Ctrl+Shift+P") != null);
    try t.expect(std.mem.indexOf(u8, buf.items, "Tabs & Panes") != null);
}

test "AI system prompt carries the real shortcuts for this platform" {
    var lin = std.ArrayList(u8).init(t.allocator);
    defer lin.deinit();
    try systemPrompt(lin.writer(), &test_bindings, false);
    var mac = std.ArrayList(u8).init(t.allocator);
    defer mac.deinit();
    try systemPrompt(mac.writer(), &test_bindings, true);
    for ([_][]const u8{ "Ctrl+Shift+E  Split the pane to the right", "Ctrl+Shift+Q  Ask the AI", "deathterminal --ai-setup", "Ctrl+Shift+P  Open the Command Palette", "Ctrl (Linux/Windows)", "ONLY" }) |needle| {
        if (std.mem.indexOf(u8, lin.items, needle) == null) {
            std.debug.print("missing from the Linux prompt: {s}\n", .{needle});
            return error.PromptMissing;
        }
    }
    for ([_][]const u8{ "Cmd+E  Split the pane to the right", "Cmd+Shift+Q  Ask the AI", "Cmd+P  Open the Command Palette", "Cmd (macOS)" }) |needle| {
        if (std.mem.indexOf(u8, mac.items, needle) == null) {
            std.debug.print("missing from the Mac prompt: {s}\n", .{needle});
            return error.PromptMissing;
        }
    }
    try t.expect(std.mem.indexOf(u8, mac.items, "Ctrl+Shift") == null);
    // Small enough for the built-in model's 4096-token context.
    try t.expect(lin.items.len < 5000);
    try t.expect(std.mem.indexOf(u8, lin.items, "(unbound)") == null);
}

test "the popup draws, and clicks hit the buttons, dots and starters" {
    var tm = try TmpMarker.init();
    defer tm.deinit();
    var tour = newTour(false);
    defer tour.deinit();
    tour.setupAuto(tm.path, false, 0);
    tour.show();
    var scr = try Screen.init(24, 80);
    defer scr.deinit();
    tour.draw(scr.cells, scr.marks, 24, 80);
    try t.expect(scr.has("AI Walkthrough"));
    try t.expect(scr.has("1/7  Welcome & Basics"));
    try t.expect(scr.has("Ctrl+Shift+C"));
    try t.expect(scr.has("Ask the AI"));
    try t.expect(scr.has("[1] How do I split panes?"));
    try t.expect(scr.has("Next →"));
    try t.expect(scr.has("Skip"));
    try t.expect(scr.has("Back"));
    const l = layout(24, 80).?;

    // Next button.
    const nb = l.buttons(0);
    _ = try tour.handleClick(@intCast(nb.next.x0 + 1), @intCast(l.foot_y));
    try t.expectEqual(@as(usize, 1), tour.step);
    // Back button.
    _ = try tour.handleClick(@intCast(nb.back.x0 + 1), @intCast(l.foot_y));
    try t.expectEqual(@as(usize, 0), tour.step);
    // Back on step 1 stays; a click in the gap between buttons does nothing.
    _ = try tour.handleClick(@intCast(nb.back.x0 + 1), @intCast(l.foot_y));
    try t.expectEqual(@as(usize, 0), tour.step);
    _ = try tour.handleClick(@intCast(nb.next.x0 - 1), @intCast(l.foot_y));
    try t.expectEqual(@as(usize, 0), tour.step);
    // A step dot.
    _ = try tour.handleClick(@intCast(l.dotX(3)), @intCast(l.y0 + 1));
    try t.expectEqual(@as(usize, 3), tour.step);
    tour.draw(scr.cells, scr.marks, 24, 80);
    try t.expect(scr.has("4/7  Command Palette & Themes"));
    // A starter question.
    _ = try tour.handleClick(@intCast(l.x0 + 6), @intCast(l.starters_y + 1));
    try t.expectEqualStrings(starters[1], tour.asked.items);
    try t.expect(tour.state == .waiting);
    tour.draw(scr.cells, scr.marks, 24, 80);
    try t.expect(scr.has("--ssh NAME"));
    try t.expect(scr.has("asking the AI"));
    // Clicks outside the buttons and starters are consumed and harmless.
    _ = try tour.handleClick(0, 0);
    try t.expect(tour.open);
    // Skip closes and records it.
    const sb = l.buttons(tour.step);
    try t.expect((try tour.handleClick(@intCast(sb.skip.x0 + 1), @intCast(l.foot_y))) == .closed);
    try t.expect(!tour.open);
    try t.expect(hasSeen(tm.path));
}

test "the last step shows Done and Done closes" {
    var tour = newTour(false);
    defer tour.deinit();
    tour.show();
    tour.goTo(steps.len - 1);
    var scr = try Screen.init(30, 100);
    defer scr.deinit();
    tour.draw(scr.cells, scr.marks, 30, 100);
    try t.expect(scr.has("Done ✓"));
    try t.expect(!scr.has("Skip"));
    const l = layout(30, 100).?;
    const b = l.buttons(tour.step);
    try t.expectEqual(ButtonKind.next, l.buttonAt(@intCast(b.next.x0), tour.step));
    try t.expect((try tour.handleClick(@intCast(b.next.x0 + 2), @intCast(l.foot_y))) == .closed);
}

test "drawing works on every window size, including tiny ones" {
    var tour = newTour(true);
    defer tour.deinit();
    tour.show();
    try tour.ask("How do I split panes?");
    _ = tour.pullAi("A long answer that needs wrapping across several lines of the popup. " ** 5, false, false, "AI: built-in");
    try tour.input.appendSlice("a question that is long enough to need the tail of it shown in a narrow box");
    for ([_][2]u16{ .{ 1, 1 }, .{ 5, 20 }, .{ 11, 80 }, .{ 12, 44 }, .{ 17, 60 }, .{ 18, 60 }, .{ 24, 80 }, .{ 40, 200 }, .{ 70, 300 }, .{ 24, 43 } }) |d| {
        var scr = try Screen.init(d[0], d[1]);
        defer scr.deinit();
        for (0..steps.len) |s| {
            tour.step = s;
            tour.draw(scr.cells, scr.marks, d[0], d[1]);
        }
        if (layout(d[0], d[1]) == null and d[0] >= 1 and d[1] >= 40) try t.expect(scr.has("too small"));
    }
    // Too small a grid still lets Esc close it.
    try t.expect((try tour.handleKey(.escape, .{})) == .closed);
}

test "the popup stays inside the grid and leaves the corners alone" {
    var tour = newTour(false);
    defer tour.deinit();
    tour.show();
    var scr = try Screen.init(24, 80);
    defer scr.deinit();
    tour.draw(scr.cells, scr.marks, 24, 80);
    // Row 0 and the last row are outside the box (rows 1..22).
    for (scr.cells[0..80]) |c| try t.expect(c.char == 0 or c.char == ' ');
    for (scr.cells[23 * 80 ..][0..80]) |c| try t.expect(c.char == 0 or c.char == ' ');
    // Selection marks under the box are cleared.
    @memset(scr.marks, .match);
    tour.draw(scr.cells, scr.marks, 24, 80);
    const l = layout(24, 80).?;
    try t.expectEqual(frame.Mark.none, scr.marks[(l.y0 + 3) * 80 + l.x0 + 5]);
}

test "scrolling a long answer" {
    var tour = newTour(false);
    defer tour.deinit();
    tour.show();
    var scr = try Screen.init(24, 80);
    defer scr.deinit();
    try tour.ask("What is it?");
    _ = tour.pullAi("one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten", true, false, "AI: built-in");
    tour.draw(scr.cells, scr.marks, 24, 80);
    try t.expect(scr.has("one"));
    try t.expect(scr.has("▼"));
    try t.expect(!scr.has("ten"));
    _ = try tour.handleKey(.page_down, .{});
    _ = try tour.handleKey(.page_down, .{});
    tour.draw(scr.cells, scr.marks, 24, 80);
    try t.expect(scr.has("ten"));
    try t.expect(!scr.has("one"));
    tour.handleWheel(true);
    try t.expectEqual(@as(usize, 6), tour.scroll);
    for (0..20) |_| _ = try tour.handleKey(.down, .{});
    try t.expectEqual(@as(usize, 9), tour.scroll); // stops at the last line
    for (0..20) |_| _ = try tour.handleKey(.up, .{});
    try t.expectEqual(@as(usize, 0), tour.scroll);
}

test "word wrap by columns" {
    var w = Wrap{ .text = "the quick brown fox", .width = 9 };
    try t.expectEqualStrings("the quick", w.next().?);
    try t.expectEqualStrings("brown fox", w.next().?);
    try t.expect(w.next() == null);
    var hard = Wrap{ .text = "abcdefghij", .width = 4 };
    try t.expectEqualStrings("abcd", hard.next().?);
    try t.expectEqualStrings("efgh", hard.next().?);
    try t.expectEqualStrings("ij", hard.next().?);
    var nl = Wrap{ .text = "a\n\nb\n", .width = 10 };
    try t.expectEqualStrings("a", nl.next().?);
    try t.expectEqualStrings("", nl.next().?);
    try t.expectEqualStrings("b", nl.next().?);
    try t.expect(nl.next() == null);
    var wide = Wrap{ .text = "日本語日本語", .width = 5 };
    try t.expectEqualStrings("日本", wide.next().?);
    var tiny = Wrap{ .text = "xyz", .width = 1 };
    try t.expectEqualStrings("x", tiny.next().?);
    try t.expectEqualStrings("y", tiny.next().?);
    try t.expectEqualStrings("z", tiny.next().?);
    var zero = Wrap{ .text = "xyz", .width = 0 };
    try t.expect(zero.next() == null);
}

test "marker path sits next to ui.txt in the state folder" {
    const p = markerPath(t.allocator) catch |err| switch (err) {
        error.NoHome => return,
        else => return err,
    };
    defer t.allocator.free(p);
    try t.expect(std.mem.endsWith(u8, p, "death-terminal" ++ std.fs.path.sep_str ++ "tour.txt"));
    const ui = try prefs.statePath(t.allocator);
    defer t.allocator.free(ui);
    try t.expectEqualStrings(std.fs.path.dirname(ui).?, std.fs.path.dirname(p).?);
}

test "guide answers list the shortcuts that fit the question first" {
    var buf = std.ArrayList(u8).init(t.allocator);
    defer buf.deinit();
    try guideAnswer(buf.writer(), "How do I split panes?", &test_bindings, false);
    var lines = std.mem.splitScalar(u8, buf.items, '\n');
    try t.expectEqualStrings("Tabs & Panes", lines.next().?);
    const first = lines.next().?;
    try t.expect(std.mem.indexOf(u8, first, "Split the pane") != null);
    // Everything in the step is still there.
    try t.expect(std.mem.indexOf(u8, buf.items, "New tab") != null);
    try t.expect(std.mem.indexOf(u8, buf.items, "Close the pane") != null);

    buf.clearRetainingCapacity();
    try guideAnswer(buf.writer(), "How do I connect over SSH?", &test_bindings, true);
    lines = std.mem.splitScalar(u8, buf.items, '\n');
    try t.expectEqualStrings("SSH & Session Sharing", lines.next().?);
    const l1 = lines.next().?;
    try t.expect(std.mem.indexOf(u8, l1, "SSH") != null or std.mem.indexOf(u8, l1, "--ssh") != null);
    try t.expect(std.mem.indexOf(u8, buf.items, "Cmd+S") != null);

    buf.clearRetainingCapacity();
    try guideAnswer(buf.writer(), "How do I use the AI offline?", &test_bindings, false);
    lines = std.mem.splitScalar(u8, buf.items, '\n');
    _ = lines.next();
    try t.expect(std.mem.indexOf(u8, lines.next().?, "--ai-setup") != null);

    // No matching words: natural order.
    buf.clearRetainingCapacity();
    try guideAnswer(buf.writer(), "zoom", &test_bindings, false);
    lines = std.mem.splitScalar(u8, buf.items, '\n');
    _ = lines.next();
    try t.expect(std.mem.indexOf(u8, lines.next().?, "Zoom") != null);
}
