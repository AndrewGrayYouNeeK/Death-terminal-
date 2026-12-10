//! Offline AI: the local model server.
//!
//! The terminal's offline provider is a local Ollama
//! (http://127.0.0.1:11434/v1). This file finds the "ollama" binary, starts
//! "ollama serve" in the background when nothing is listening, and plans
//! the one-command setup behind "deathterminal --ai-setup".
//!
//! Why Ollama and not a bundled llama.cpp: Ollama ships signed builds for
//! macOS (Metal), Linux (CUDA/ROCm/CPU) and Windows, keeps one copy of each
//! model for every app on the machine, and loads/unloads models on demand.
//! Bundling llama-server would mean a GPU build per platform in the
//! nightly pipeline (which cross-compiles from Linux and cannot build
//! Metal), plus our own model downloader. Any OpenAI-compatible local
//! server still works: point config.ai.offline.endpoint at llama.cpp's
//! llama-server (http://127.0.0.1:8080/v1) or LM Studio.

const std = @import("std");
const builtin = @import("builtin");
const env_mod = @import("../platform/env.zig");
const dial = @import("../net/dial.zig");

pub const default_endpoint = "http://127.0.0.1:11434/v1";

/// True when the endpoint is on this machine (localhost, 127.0.0.1, ::1).
pub fn isLocal(endpoint: []const u8) bool {
    const hp = hostPort(endpoint) orelse return false;
    return isLoopback(hp.host());
}

pub const HostPort = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,
    port: u16 = 0,

    pub fn host(self: *const HostPort) []const u8 {
        return self.buf[0..self.len];
    }
};

pub fn hostPort(endpoint: []const u8) ?HostPort {
    const uri = std.Uri.parse(endpoint) catch return null;
    const host_c = uri.host orelse return null;
    var out = HostPort{};
    var fba_buf: [256]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    var raw = host_c.toRawMaybeAlloc(fba.allocator()) catch return null;
    if (raw.len >= 2 and raw[0] == '[' and raw[raw.len - 1] == ']') raw = raw[1 .. raw.len - 1];
    if (raw.len > out.buf.len) return null;
    @memcpy(out.buf[0..raw.len], raw);
    out.len = raw.len;
    out.port = uri.port orelse if (std.mem.eql(u8, uri.scheme, "https")) 443 else 80;
    return out;
}

fn isLoopback(host: []const u8) bool {
    return std.ascii.eqlIgnoreCase(host, "localhost") or std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "::1");
}

/// Short provider name for the status badge ("AI: local", "AI: Grok").
pub fn providerName(endpoint: []const u8) []const u8 {
    if (isLocal(endpoint)) return "local";
    if (std.ascii.indexOfIgnoreCase(endpoint, "x.ai") != null) return "Grok";
    if (std.ascii.indexOfIgnoreCase(endpoint, "openai.com") != null) return "OpenAI";
    return "online";
}

/// Does something accept a TCP connection at the endpoint's host and port?
pub fn reachable(endpoint: []const u8, timeout_ms: u32) bool {
    const hp = hostPort(endpoint) orelse return false;
    const fd = dial.connect(hp.host(), hp.port, timeout_ms, null) catch return false;
    const s = std.net.Stream{ .handle = fd };
    s.close();
    return true;
}

const exe_suffix = if (builtin.os.tag == .windows) ".exe" else "";

/// Full path of name on PATH, or null. Caller frees.
pub fn findOnPath(a: std.mem.Allocator, name: []const u8) ?[]u8 {
    const path = env_mod.get("PATH") orelse env_mod.get("Path") orelse return null;
    const sep: u8 = if (builtin.os.tag == .windows) ';' else ':';
    var it = std.mem.tokenizeScalar(u8, path, sep);
    while (it.next()) |dir| {
        const full = std.fmt.allocPrint(a, "{s}{c}{s}{s}", .{ dir, std.fs.path.sep, name, exe_suffix }) catch return null;
        if (isFile(full)) return full;
        a.free(full);
    }
    return null;
}

fn isFile(path: []const u8) bool {
    if (!std.fs.path.isAbsolute(path)) return false;
    const st = std.fs.cwd().statFile(path) catch return false;
    return st.kind == .file or st.kind == .sym_link;
}

/// The ollama CLI: PATH first, then the usual install places (a GUI app
/// started from Finder or the Start menu has a short PATH). Caller frees.
pub fn findOllama(a: std.mem.Allocator) ?[]u8 {
    if (findOnPath(a, "ollama")) |p| return p;
    var cands = std.ArrayList([]u8).init(a);
    defer {
        for (cands.items) |c| a.free(c);
        cands.deinit();
    }
    switch (builtin.os.tag) {
        .macos => {
            for ([_][]const u8{ "/opt/homebrew/bin/ollama", "/usr/local/bin/ollama", "/Applications/Ollama.app/Contents/Resources/ollama" }) |p|
                cands.append(a.dupe(u8, p) catch return null) catch return null;
            if (env_mod.get("HOME")) |h| cands.append(std.fmt.allocPrint(a, "{s}/Applications/Ollama.app/Contents/Resources/ollama", .{h}) catch return null) catch return null;
        },
        .windows => {
            if (env_mod.get("LOCALAPPDATA")) |l| cands.append(std.fmt.allocPrint(a, "{s}\\Programs\\Ollama\\ollama.exe", .{l}) catch return null) catch return null;
            if (env_mod.get("ProgramFiles")) |l| cands.append(std.fmt.allocPrint(a, "{s}\\Ollama\\ollama.exe", .{l}) catch return null) catch return null;
        },
        else => {
            for ([_][]const u8{ "/usr/local/bin/ollama", "/usr/bin/ollama" }) |p|
                cands.append(a.dupe(u8, p) catch return null) catch return null;
            if (env_mod.get("HOME")) |h| cands.append(std.fmt.allocPrint(a, "{s}/.local/bin/ollama", .{h}) catch return null) catch return null;
        },
    }
    for (cands.items) |c| if (isFile(c)) return a.dupe(u8, c) catch null;
    return null;
}

/// Start "ollama serve" without waiting for it. It keeps running after the
/// terminal exits, like the Ollama app does. False if it could not start.
pub fn startServe(a: std.mem.Allocator, ollama: []const u8) bool {
    var child = std.process.Child.init(&.{ ollama, "serve" }, a);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;
    child.spawn() catch return false;
    if (builtin.os.tag == .windows) {
        std.os.windows.CloseHandle(child.id);
        std.os.windows.CloseHandle(child.thread_handle);
    }
    return true;
}

/// Poll until the endpoint accepts connections, up to timeout_ms.
/// stop(ctx), when given, is checked between tries.
pub fn waitUp(endpoint: []const u8, timeout_ms: u32, ctx: anytype, comptime stop: ?fn (@TypeOf(ctx)) bool) bool {
    const deadline = std.time.milliTimestamp() + timeout_ms;
    while (true) {
        if (reachable(endpoint, 300)) return true;
        if (stop) |s| if (s(ctx)) return false;
        if (std.time.milliTimestamp() >= deadline) return false;
        std.time.sleep(150 * std.time.ns_per_ms);
    }
}

// ------------------------------------------------------------------ setup

/// One step of "deathterminal --ai-setup".
pub const Action = enum {
    install_brew,
    install_mac_app,
    install_linux,
    install_winget,
    install_manual,
    start_server,
    pull_model,

    pub fn describe(self: Action) []const u8 {
        return switch (self) {
            .install_brew => "Install Ollama with Homebrew",
            .install_mac_app => "Download Ollama.app into /Applications",
            .install_linux => "Install Ollama with the official script (may ask for sudo)",
            .install_winget => "Install Ollama with winget",
            .install_manual => "Install Ollama from https://ollama.com/download, then run this again",
            .start_server => "Start the Ollama server in the background",
            .pull_model => "Download the local model",
        };
    }
};

pub const Facts = struct {
    os: std.Target.Os.Tag = builtin.os.tag,
    /// Something answers on the local endpoint.
    server_up: bool,
    /// The model is in Ollama's list (only meaningful when server_up).
    model_present: bool,
    have_ollama: bool,
    have_brew: bool = false,
    have_winget: bool = false,
    have_curl: bool = true,
};

/// What --ai-setup will do, in order. Empty = already ready.
pub fn plan(f: Facts, buf: *[4]Action) []Action {
    var n: usize = 0;
    if (!f.server_up) {
        if (!f.have_ollama) {
            buf[n] = switch (f.os) {
                .macos => if (f.have_brew) .install_brew else if (f.have_curl) .install_mac_app else .install_manual,
                .windows => if (f.have_winget) .install_winget else .install_manual,
                else => if (f.have_curl) .install_linux else .install_manual,
            };
            n += 1;
            if (buf[n - 1] == .install_manual) return buf[0..n];
        }
        buf[n] = .start_server;
        n += 1;
        buf[n] = .pull_model;
        n += 1;
    } else if (!f.model_present) {
        buf[n] = .pull_model;
        n += 1;
    }
    return buf[0..n];
}

/// The command for an install step (null for steps run in-process).
pub fn installArgv(action: Action) ?[]const []const u8 {
    return switch (action) {
        .install_brew => &.{ "brew", "install", "ollama" },
        .install_mac_app => &.{ "/bin/sh", "-c", "set -e; d=$(mktemp -d); curl -fL --progress-bar https://ollama.com/download/Ollama-darwin.zip -o \"$d/Ollama.zip\"; ditto -xk \"$d/Ollama.zip\" /Applications; rm -rf \"$d\"" },
        .install_linux => &.{ "/bin/sh", "-c", "curl -fsSL https://ollama.com/install.sh | sh" },
        .install_winget => &.{ "winget", "install", "-e", "--id", "Ollama.Ollama", "--accept-source-agreements", "--accept-package-agreements" },
        else => null,
    };
}

const t = std.testing;

test "local: endpoint helpers" {
    try t.expect(isLocal("http://127.0.0.1:11434/v1"));
    try t.expect(isLocal("http://localhost:11434/v1"));
    try t.expect(isLocal("http://[::1]:8080/v1"));
    try t.expect(!isLocal("https://api.x.ai/v1"));
    try t.expect(!isLocal("not a url"));
    try t.expectEqualStrings("local", providerName(default_endpoint));
    try t.expectEqualStrings("Grok", providerName("https://us.api.x.ai/v1"));
    try t.expectEqualStrings("online", providerName("https://openrouter.ai/api/v1"));
    const hp = hostPort("http://127.0.0.1:11434/v1").?;
    try t.expectEqualStrings("127.0.0.1", hp.host());
    try t.expectEqual(@as(u16, 11434), hp.port);
}

test "local: setup plan per platform" {
    var buf: [4]Action = undefined;
    try t.expectEqual(@as(usize, 0), plan(.{ .server_up = true, .model_present = true, .have_ollama = true }, &buf).len);
    try t.expectEqualSlices(Action, &.{.pull_model}, plan(.{ .server_up = true, .model_present = false, .have_ollama = true }, &buf));
    try t.expectEqualSlices(Action, &.{ .start_server, .pull_model }, plan(.{ .server_up = false, .model_present = false, .have_ollama = true }, &buf));
    try t.expectEqualSlices(Action, &.{ .install_brew, .start_server, .pull_model }, plan(.{ .os = .macos, .server_up = false, .model_present = false, .have_ollama = false, .have_brew = true }, &buf));
    try t.expectEqualSlices(Action, &.{ .install_mac_app, .start_server, .pull_model }, plan(.{ .os = .macos, .server_up = false, .model_present = false, .have_ollama = false }, &buf));
    try t.expectEqualSlices(Action, &.{ .install_linux, .start_server, .pull_model }, plan(.{ .os = .linux, .server_up = false, .model_present = false, .have_ollama = false }, &buf));
    try t.expectEqualSlices(Action, &.{ .install_winget, .start_server, .pull_model }, plan(.{ .os = .windows, .server_up = false, .model_present = false, .have_ollama = false, .have_winget = true }, &buf));
    try t.expectEqualSlices(Action, &.{.install_manual}, plan(.{ .os = .windows, .server_up = false, .model_present = false, .have_ollama = false }, &buf));
    try t.expect(installArgv(.install_linux) != null);
    try t.expect(installArgv(.pull_model) == null);
}

test "local: reachable and waitUp against a mock server" {
    const mock = @import("mock_server.zig");
    const srv = try mock.MockServer.start(t.allocator, &.{});
    var buf: [64]u8 = undefined;
    const url = try t.allocator.dupe(u8, srv.url(&buf));
    defer t.allocator.free(url);
    try t.expect(reachable(url, 1000));
    try t.expect(waitUp(url, 1000, {}, null));
    srv.deinit();
    try t.expect(!reachable(url, 300));
    try t.expect(!waitUp(url, 200, {}, null));
}

test "local: findOnPath finds sh on POSIX" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const p = findOnPath(t.allocator, "sh") orelse return error.SkipZigTest;
    defer t.allocator.free(p);
    try t.expect(std.mem.endsWith(u8, p, "/sh"));
    try t.expect(findOnPath(t.allocator, "definitely-not-a-real-binary-dt") == null);
}
