const std = @import("std");
const builtin = @import("builtin");
const terminal = @import("terminal/terminal.zig");
const renderer = @import("renderer/vulkan_renderer.zig");
const shell_inject = @import("app/shell_inject.zig");
const ssh_target = @import("ssh/target.zig");
// libssh2 is only built for Linux (see build.zig addLibssh2).
const ssh_client = if (builtin.os.tag == .linux) @import("ssh/client.zig") else @import("ssh/unsupported.zig");
const ssh_control = if (builtin.os.tag == .linux) @import("ssh/control.zig") else @import("ssh/control_unsupported.zig");
const lua_engine = @import("scripting/lua_engine.zig");
const config = @import("config/config.zig");
const event_loop = @import("app/event_loop.zig");
const plugin_registry = @import("plugins/registry.zig");
const spawn = @import("app/spawn.zig");
const share = @import("share.zig");
const changelog = @import("changelog");
const doctor = @import("ai/doctor.zig");
const local_ai = @import("ai/local.zig");
const builtin_ai = @import("ai/builtin.zig");
const env_mod = @import("platform/env.zig");
const henad = @import("ai/henad.zig");
const henad_cli = @import("ai/henad_cli.zig");
const prefs_mod = @import("app/prefs.zig");
const auth_gate = @import("auth/gate.zig");

const VERSION = @import("build_options").version;

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Parse command line arguments
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    // The sign-in gate every pane's child runs behind (see auth/gate.zig).
    // First, so the wrapped command's own flags are not parsed here.
    if (args.len > 1 and std.mem.eql(u8, args[1], auth_gate.flag)) std.process.exit(auth_gate.main(allocator, args[2..]));

    // The built-in SSH client (what a window runs in its PTY for --ssh).
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "--ssh-session")) std.process.exit(ssh_client.main(allocator, args));
        if (std.mem.eql(u8, a, "--ssh-ctl")) std.process.exit(sshCtl(args));
    }

    if (args.len > 1) {
        if (std.mem.eql(u8, args[1], "--version") or std.mem.eql(u8, args[1], "-v")) {
            try printVersion();
            return;
        }
        if (std.mem.eql(u8, args[1], "--login")) std.process.exit(auth_gate.loginCli(allocator));
        if (std.mem.eql(u8, args[1], "--whoami")) std.process.exit(auth_gate.whoamiCli(allocator));
        if (std.mem.eql(u8, args[1], "--sign-out") or std.mem.eql(u8, args[1], "--logout")) std.process.exit(auth_gate.signOutCli(allocator));
        if (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h")) {
            try printHelp();
            return;
        }
    }
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "--print-default-config")) {
            try std.io.getStdOut().writeAll(@import("default_config").text);
            return;
        }
        if (std.mem.eql(u8, a, "--whats-new")) {
            try std.io.getStdOut().writeAll(changelog.text);
            return;
        }
    }
    for (args[1..], 1..) |a, i| {
        if (std.mem.eql(u8, a, "--print-shell-integration")) {
            const name = if (i + 1 < args.len) args[i + 1] else "";
            const sh = std.meta.stringToEnum(shell_inject.Shell, name) orelse {
                std.debug.print("usage: deathterminal --print-shell-integration bash|zsh|fish\n", .{});
                std.process.exit(2);
            };
            try std.io.getStdOut().writeAll(shell_inject.script(sh));
            return;
        }
    }

    if (hasFlag(args, "--share") and joinArg(args) != null) {
        std.debug.print("deathterminal: --share and --join cannot be used together\n", .{});
        std.process.exit(2);
    }

    // `--share-relay [host:]port`: rendezvous only, no window.
    for (args[1..], 1..) |a, i| {
        if (std.mem.eql(u8, a, "--share-relay")) {
            const spec = if (i + 1 < args.len) args[i + 1] else "";
            std.process.exit(share.relay.serveUntilSignal(spec));
        }
        if (std.mem.startsWith(u8, a, "--share-relay=")) {
            std.process.exit(share.relay.serveUntilSignal(a["--share-relay=".len..]));
        }
    }

    // `--plugins list|enable|disable`: no window, no banner.
    for (args[1..], 1..) |a, i| {
        if (std.mem.eql(u8, a, "--plugins")) std.process.exit(pluginsCli(allocator, args, args[i + 1 ..]));
    }
    if (hasFlag(args, "--ai-setup") or hasFlag(args, "--doctor")) std.process.exit(aiSetup(allocator, args));
    // --nous / --nous-offline are the pre-rename spellings and keep working.
    if (hasFlag(args, "--henad") or hasFlag(args, "--henad-offline") or hasFlag(args, "--nous") or hasFlag(args, "--nous-offline")) std.process.exit(henadCli(allocator, args));

    // macOS: a bare `deathterminal` (the ~/.local/bin symlink into the .app)
    // opens that bundle and exits, so it is not drawn inside iTerm.
    try launchMacApp(allocator, args);

    // Print banner only for interactive runs
    try printBanner();

    // Config: defaults, then config.lua (or legacy config.txt), then flags.
    const config_arg = config.configArg(args);
    const load_opts = config.LoadOptions{ .lua_unsafe = hasFlag(args, "--lua-unsafe") };
    var diags = config.Diagnostics.init(allocator);
    defer diags.deinit();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const src = config.locate(&path_buf, config_arg);
    var cfg = try config.load(allocator, src, args, load_opts, &diags);
    defer cfg.deinit();
    if (prefs_mod.statePath(allocator)) |prefs_path| {
        defer allocator.free(prefs_path);
        if (prefs_mod.load(allocator, prefs_path) catch null) |saved| {
            var owned = saved;
            defer owned.deinit(allocator);
            prefs_mod.apply(&cfg, owned, hasFlag(args, "--font-size") or hasFontSizeEq(args)) catch {};
        }
    } else |_| {}
    if (src) |s| std.debug.print("Config: {s}{s}\n", .{ s.path, if (load_opts.lua_unsafe) " (unsafe Lua)" else "" });
    diags.print();
    if (diags.hasErrors()) std.debug.print("config: {d} error(s); using the defaults\n", .{diags.errorCount()});
    var watch_buf: [std.fs.max_path_bytes]u8 = undefined;
    const watch_path: ?[]const u8 = if (src) |s| s.path else config.userConfigPath(&watch_buf);

    std.debug.print("Initializing YouNeeK Death Terminal...\n", .{});

    // Initialize subsystems
    std.debug.print("[1/5] Initializing Vulkan renderer...\n", .{});
    var vulkan_renderer = try renderer.VulkanRenderer.init(allocator);
    defer vulkan_renderer.deinit();

    std.debug.print("[2/5] Initializing terminal core...\n", .{});
    var shell_arena = std.heap.ArenaAllocator.init(allocator);
    defer shell_arena.deinit();
    // `--ssh <target>`: the window runs the built-in SSH client instead of a shell.
    const ssh_name = sshArg(args);
    const spawn_ctx = spawn.Context{ .config_arg = config_arg, .lua_unsafe = load_opts.lua_unsafe };
    // config.layout (unless --ssh): the first tab's first pane is this one.
    const use_layout = ssh_name == null and !cfg.headless and cfg.startup_layout.items.len > 0;
    var first_req = spawn.Request{ .ssh = ssh_name };
    if (use_layout) {
        var leaf: *const config.LayoutNode = &cfg.startup_layout.items[0].root;
        while (leaf.split != null and leaf.children.len > 0) leaf = &leaf.children[0];
        first_req = .{ .cwd = leaf.cwd, .ssh = if (leaf.ssh.len > 0) leaf.ssh else null };
    }
    const sp = spawn.options(shell_arena.allocator(), &cfg, spawn_ctx, first_req) catch |err| {
        std.debug.print("{s}: cannot use \"{s}\": {s}\n", .{ if (ssh_name != null) "--ssh" else "layout", first_req.ssh orelse "", spawn.describe(err) });
        std.process.exit(2);
    };
    const ssh_display = sp.display;
    if (ssh_name) |name| std.debug.print("  → SSH session: {s} ({s})\n", .{ name, ssh_display });
    var term = try terminal.Terminal.initWithShell(allocator, cfg.rows, cfg.cols, cfg.scrollback_lines, sp.opts);
    defer term.deinit();
    term.setSshNonce(sp.nonce);
    event_loop.applyColumnSwitch(&term, cfg.allow_column_switch, true);

    std.debug.print("[3/5] Initializing Lua scripting engine...\n", .{});
    var lua = try lua_engine.LuaEngine.init(allocator);
    defer lua.deinit();

    if (cfg.ai_enabled) {
        if (std.mem.eql(u8, cfg.ai_endpoint, "builtin")) {
            std.debug.print("[4/5] AI suggestions: built-in model\n", .{});
        } else std.debug.print("[4/5] AI suggestions: {s} at {s}\n", .{ cfg.ai_model, cfg.ai_endpoint });
    } else {
        std.debug.print("[4/5] AI suggestions disabled\n", .{});
    }

    std.debug.print("[5/5] SSH: built-in client (libssh2 {s}){s}\n", .{ ssh_client.libssh2Version(), if (cfg.ssh_enabled) "" else " disabled" });

    std.debug.print("\n✓ YouNeeK Death Terminal initialized successfully\n", .{});

    var loop = event_loop.EventLoop{
        .allocator = allocator,
        .cfg = &cfg,
        .args = args,
        .config_arg = config_arg,
        .load_opts = load_opts,
        .watch_path = watch_path,
        .startup_diags = &diags,
        .ssh_target = ssh_name,
        .ssh_remote = ssh_display,
        .spawn_ctx = spawn_ctx,
        .startup_layout = use_layout,
        .join_code = joinArg(args),
        .share_now = hasFlag(args, "--share"),
    };
    try loop.run(&vulkan_renderer, &term, &lua);
}

/// `deathterminal --ai-setup` / `--doctor`. Prints status and the next
/// command. Does not write a config file and does not print
/// ELEVENLABS_API_KEY. With --ai-setup (not --doctor) it then makes offline
/// AI work: downloads the built-in model (checksum-verified). With
/// --ollama, or when the built-in model cannot run on this CPU, it also
/// installs and starts Ollama and pulls its model.
fn aiSetup(allocator: std.mem.Allocator, args: []const []const u8) u8 {
    var diags = config.Diagnostics.init(allocator);
    defer diags.deinit();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const src = config.locate(&path_buf, config.configArg(args));
    var cfg = config.load(allocator, src, args, .{ .lua_unsafe = hasFlag(args, "--lua-unsafe") }, &diags) catch |err| {
        std.debug.print("config: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer cfg.deinit();
    const out = std.io.getStdOut().writer();
    const key = env_mod.get("ELEVENLABS_API_KEY");
    const is_builtin = std.mem.eql(u8, cfg.ai_endpoint, "builtin");
    if (is_builtin) {
        out.print("Config: {s}{s}\nAI endpoint: built-in model (no server).\nVoice: ELEVENLABS_API_KEY is {s}.\n", .{
            if (src) |s| s.path else "(defaults)",
            if (diags.hasErrors()) " (has errors)" else "",
            if (key != null and key.?.len > 0) "set" else "not set",
        }) catch {};
    } else {
        const tags = doctor.tagsUrl(allocator, cfg.ai_endpoint) catch {
            std.debug.print("config.ai.endpoint is not a URL: {s}\n", .{cfg.ai_endpoint});
            return 1;
        };
        defer allocator.free(tags);
        const got = doctor.httpGet(allocator, tags) catch doctor.GetResult{};
        defer got.deinit(allocator);
        doctor.writeReport(out, .{
            .config_path = if (src) |s| s.path else null,
            .config_errors = diags.hasErrors(),
            .endpoint = cfg.ai_endpoint,
            .model = cfg.ai_model,
            .got = got,
            .voice_key_set = key != null and key.?.len > 0,
        }) catch return 1;
    }
    // Built-in model.
    const llm = builtin_ai.shared();
    llm.configure(.{ .enabled = cfg.ai_builtin_enabled, .model = cfg.ai_builtin_model, .auto_download = cfg.ai_builtin_auto_download });
    const avail = llm.availability();
    var builtin_missing = false;
    switch (avail) {
        .ready => {
            const path = builtin_ai.findModel(allocator, cfg.ai_builtin_model);
            defer if (path) |pth| allocator.free(pth);
            out.print("Built-in AI: {s}, ready ({s}). Works with no network.\n", .{ builtin_ai.model_name, path orelse "?" }) catch {};
        },
        .missing => {
            builtin_missing = true;
            if (cfg.ai_builtin_model.len > 0) {
                out.print("Built-in AI: model file not found: {s} (config.ai.builtin.model).\n", .{cfg.ai_builtin_model}) catch {};
            } else {
                out.print("Built-in AI: {s} is not downloaded yet (about 470 MB, once).\n", .{builtin_ai.model_name}) catch {};
            }
        },
        .unsupported => out.writeAll("Built-in AI: this CPU lacks AVX2/FMA; use Grok or Ollama instead.\n") catch {},
        .disabled => out.writeAll("Built-in AI: off (config.ai.builtin.enabled = false).\n") catch {},
    }
    // The Ollama server: the endpoint itself when it is local, else the optional fallback.
    const primary_local = local_ai.isLocal(cfg.ai_endpoint);
    const local_ep = if (primary_local) cfg.ai_endpoint else cfg.ai_local_endpoint;
    const local_model = if (primary_local) cfg.ai_model else cfg.ai_local_model;
    if (!primary_local) {
        if (cfg.ai_local_fallback) {
            out.print("Ollama fallback (optional): {s} on {s}.\n", .{ local_model, local_ep }) catch {};
        } else {
            out.writeAll("Ollama fallback: off (config.ai.offline.fallback = false).\n") catch {};
        }
    }
    out.writeAll("Voice offline: ") catch {};
    out.writeAll(if (cfg.ai_voice_offline) "the system voice speaks when ElevenLabs is unreachable.\n" else "off.\n") catch {};
    if (hasFlag(args, "--doctor") and !hasFlag(args, "--ai-setup")) return 0;
    const dry = hasFlag(args, "--dry-run");
    var rc: u8 = 0;
    if (builtin_missing and cfg.ai_builtin_model.len == 0) rc = downloadBuiltinModel(allocator, out, dry);
    const want_ollama = hasFlag(args, "--ollama") or primary_local or avail == .unsupported or avail == .disabled;
    if (!want_ollama) {
        if (rc == 0 and !dry) out.writeAll("Offline AI is ready. (Ollama is optional: deathterminal --ai-setup --ollama)\n") catch {};
        return rc;
    }
    if (!primary_local and !cfg.ai_local_fallback) return rc;
    const r2 = setupLocalAi(allocator, out, local_ep, local_model, dry);
    return if (rc != 0) rc else r2;
}

/// Fetches the built-in model into the user data folder, printing progress.
fn downloadBuiltinModel(a: std.mem.Allocator, out: anytype, dry: bool) u8 {
    const dest = builtin_ai.userModelPath(a) catch {
        out.writeAll("Built-in AI: no data folder (HOME / LOCALAPPDATA unset).\n") catch {};
        return 1;
    };
    defer a.free(dest);
    if (dry) {
        out.print("would download {s}\n  to {s}\n  and check SHA-256 {s}\n", .{ builtin_ai.model_url, dest, builtin_ai.model_sha256 }) catch {};
        return 0;
    }
    out.print("Downloading {s} to {s}\n", .{ builtin_ai.model_name, dest }) catch {};
    const P = struct {
        var last_ms: i64 = 0;
        fn progress(done: u64, total: u64) void {
            const now = std.time.milliTimestamp();
            if (done < total and now - last_ms < 250) return;
            last_ms = now;
            const mb = 1024 * 1024;
            const pct = if (total > 0) done * 100 / total else 0;
            std.debug.print("\r  {d} / {d} MB ({d}%)   ", .{ done / mb, total / mb, pct });
        }
    };
    var d = builtin_ai.Download{};
    d.fetch(a, builtin_ai.model_url, dest, builtin_ai.model_sha256, P.progress) catch |err| {
        std.debug.print("\n", .{});
        out.print("Download failed: {s}. Run deathterminal --ai-setup again to retry.\n", .{@errorName(err)}) catch {};
        return 1;
    };
    std.debug.print("\n", .{});
    out.writeAll("Checksum OK. The built-in model is installed; AI now works offline.\n") catch {};
    return 0;
}

/// The install / start / pull part of --ai-setup. Child commands share the
/// terminal so their progress (and any sudo prompt) shows.
fn setupLocalAi(a: std.mem.Allocator, out: anytype, endpoint: []const u8, model: []const u8, dry: bool) u8 {
    const tags = doctor.tagsUrl(a, endpoint) catch return 1;
    defer a.free(tags);
    const got = doctor.httpGet(a, tags) catch doctor.GetResult{};
    defer got.deinit(a);
    var ollama = local_ai.findOllama(a);
    defer if (ollama) |p| a.free(p);
    if (got.status != 0 and got.status != 200) {
        out.print("\nA local server answers at {s}, and it is not Ollama. Using it as is.\n", .{endpoint}) catch {};
        return 0;
    }
    const brew = local_ai.findOnPath(a, "brew");
    defer if (brew) |p| a.free(p);
    const winget = local_ai.findOnPath(a, "winget");
    defer if (winget) |p| a.free(p);
    const curl = local_ai.findOnPath(a, "curl");
    defer if (curl) |p| a.free(p);
    var buf: [4]local_ai.Action = undefined;
    const steps = local_ai.plan(.{
        .server_up = got.status == 200,
        .model_present = doctor.classify(endpoint, model, got) == .ready,
        .have_ollama = ollama != null,
        .have_brew = brew != null,
        .have_winget = winget != null,
        .have_curl = curl != null,
    }, &buf);
    if (steps.len == 0) {
        out.print("\nOffline AI is ready: {s} on {s}.\n", .{ model, endpoint }) catch {};
        return 0;
    }
    out.print("\nSetting up offline AI ({s}):\n", .{model}) catch {};
    for (steps, 1..) |s, i| out.print("  {d}. {s}\n", .{ i, s.describe() }) catch {};
    if (dry) {
        out.writeAll("Dry run: nothing changed.\n") catch {};
        return 0;
    }
    for (steps) |s| {
        out.print("\n> {s}\n", .{s.describe()}) catch {};
        switch (s) {
            .install_manual => return 1,
            .install_brew, .install_mac_app, .install_linux, .install_winget => {
                if (!runInherit(a, local_ai.installArgv(s).?)) {
                    out.writeAll("That step failed. Install Ollama from https://ollama.com/download, then run deathterminal --ai-setup again.\n") catch {};
                    return 1;
                }
                if (ollama) |p| a.free(p);
                ollama = local_ai.findOllama(a);
                if (ollama == null) {
                    out.writeAll("Ollama installed, but its command was not found. Open a new terminal and run deathterminal --ai-setup again.\n") catch {};
                    return 1;
                }
            },
            .start_server => {
                if (local_ai.reachable(endpoint, 500)) continue;
                const exe = ollama orelse return 1;
                if (!local_ai.startServe(a, exe) or !local_ai.waitUp(endpoint, 20_000, {}, null)) {
                    out.writeAll("Ollama did not start. Open the Ollama app (or run: ollama serve), then run deathterminal --ai-setup again.\n") catch {};
                    return 1;
                }
                out.writeAll("Ollama is running.\n") catch {};
            },
            .pull_model => {
                const exe = ollama orelse {
                    out.print("Pull the model with: ollama pull {s}\n", .{model}) catch {};
                    return 1;
                };
                if (!runInherit(a, &.{ exe, "pull", model })) {
                    out.print("The download failed. Check the connection and run: ollama pull {s}\n", .{model}) catch {};
                    return 1;
                }
            },
        }
    }
    out.print("\nOffline AI is ready: {s} on {s}. It needs no internet from now on.\nNext: deathterminal --gui\n", .{ model, endpoint }) catch {};
    return 0;
}

fn runInherit(a: std.mem.Allocator, argv: []const []const u8) bool {
    var child = std.process.Child.init(argv, a);
    const term = child.spawnAndWait() catch return false;
    return switch (term) {
        .Exited => |c| c == 0,
        else => false,
    };
}

/// `deathterminal --henad [question]`: the Henad setup assistant. Offline
/// (local Ollama) until the machine is online and the user signs in with
/// their own Henad account. See src/ai/henad.zig and docs/HENAD.md.
fn henadCli(allocator: std.mem.Allocator, args: []const []const u8) u8 {
    var diags = config.Diagnostics.init(allocator);
    defer diags.deinit();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const src = config.locate(&path_buf, config.configArg(args));
    var cfg = config.load(allocator, src, &.{}, .{ .lua_unsafe = hasFlag(args, "--lua-unsafe") }, &diags) catch |err| {
        std.debug.print("config: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer cfg.deinit();
    const endpoint = henad.offlineEndpoint(cfg.ai_endpoint);
    var report = std.ArrayList(u8).init(allocator);
    defer report.deinit();
    {
        const tags = doctor.tagsUrl(allocator, endpoint) catch null;
        defer if (tags) |x| allocator.free(x);
        const got = if (tags) |x| doctor.httpGet(allocator, x) catch doctor.GetResult{} else doctor.GetResult{};
        defer got.deinit(allocator);
        const key = env_mod.get("ELEVENLABS_API_KEY");
        doctor.writeReport(report.writer(), .{
            .config_path = if (src) |s| s.path else null,
            .config_errors = diags.hasErrors(),
            .endpoint = endpoint,
            .model = cfg.ai_model,
            .got = got,
            .voice_key_set = key != null and key.?.len > 0,
        }) catch return 1;
    }
    const session_path = henad.sessionPath(allocator, null) catch {
        std.debug.print("henad: no home folder for the session file\n", .{});
        return 1;
    };
    defer allocator.free(session_path);

    // The question is every word after --henad that is not a flag.
    var question = std.ArrayList(u8).init(allocator);
    defer question.deinit();
    var model_override: ?[]const u8 = null;
    var online_url: []const u8 = env_mod.get("HENAD_URL") orelse env_mod.get("NOUS_URL") orelse henad.default_online_url;
    var i: usize = 1;
    var after_henad = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if ((std.mem.eql(u8, a, "--henad-model") or std.mem.eql(u8, a, "--nous-model")) and i + 1 < args.len) {
            i += 1;
            model_override = args[i];
        } else if ((std.mem.eql(u8, a, "--henad-url") or std.mem.eql(u8, a, "--nous-url")) and i + 1 < args.len) {
            i += 1;
            online_url = args[i];
        } else if (std.mem.eql(u8, a, "--config") and i + 1 < args.len) {
            i += 1;
        } else if (std.mem.eql(u8, a, "--henad") or std.mem.eql(u8, a, "--henad-offline") or
            std.mem.eql(u8, a, "--nous") or std.mem.eql(u8, a, "--nous-offline"))
        {
            after_henad = true;
        } else if (std.mem.startsWith(u8, a, "--")) {
            continue;
        } else if (after_henad) {
            if (question.items.len > 0) question.append(' ') catch {};
            question.appendSlice(a) catch {};
        }
    }
    const stdout = std.io.getStdOut();
    var s = henad_cli.Session.init(allocator, .{
        .report = report.items,
        .endpoint = endpoint,
        .model = cfg.ai_model,
        .model_override = model_override,
        .force_offline = hasFlag(args, "--henad-offline") or hasFlag(args, "--nous-offline"),
        .online_url = online_url,
        .session_path = session_path,
        .question = if (question.items.len > 0) question.items else null,
    }, .{ .in = std.io.getStdIn().reader().any(), .out = stdout.writer().any() });
    defer s.deinit();
    return s.run() catch |err| {
        std.debug.print("henad: {s}\n", .{@errorName(err)});
        return 1;
    };
}

/// `deathterminal --plugins list|enable <name>|disable <name>`.
fn pluginsCli(allocator: std.mem.Allocator, all_args: []const []const u8, sub: []const []const u8) u8 {
    var diags = config.Diagnostics.init(allocator);
    defer diags.deinit();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const src = config.locate(&path_buf, config.configArg(all_args));
    var cfg = config.load(allocator, src, &.{}, .{ .lua_unsafe = hasFlag(all_args, "--lua-unsafe") }, &diags) catch |err| {
        std.debug.print("config: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer cfg.deinit();
    if (diags.hasErrors()) {
        diags.print();
        std.debug.print("config: {d} error(s); showing plugins without config.plugins grants\n\n", .{diags.errorCount()});
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    // Only the subcommand and its name (stop at the next flag).
    var n: usize = 0;
    while (n < sub.len and n < 2 and !std.mem.startsWith(u8, sub[n], "--")) n += 1;
    const out = std.io.getStdOut().writer();
    return plugin_registry.cli(arena.allocator(), sub[0..n], cfg.plugins_dir, cfg.plugins.items, cfg.plugins_enabled, out) catch |err| {
        std.debug.print("plugins: {s}\n", .{@errorName(err)});
        return 1;
    };
}

/// `--ssh-ctl <pid> <command…>`: talk to a running SSH session client.
fn sshCtl(args: []const []const u8) u8 {
    var i: usize = 0;
    while (i < args.len and !std.mem.eql(u8, args[i], "--ssh-ctl")) i += 1;
    if (i + 2 >= args.len) {
        std.debug.print("usage: deathterminal --ssh-ctl <pid> status|list|toggle <n>|on <n>|off <n>|add <spec>|reconnect\n", .{});
        return 2;
    }
    const pid = std.fmt.parseInt(if (builtin.os.tag == .windows) i32 else std.posix.pid_t, args[i + 1], 10) catch {
        std.debug.print("ssh-ctl: bad pid {s}\n", .{args[i + 1]});
        return 2;
    };
    var cmd_buf: [512]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&cmd_buf);
    for (args[i + 2 ..], 0..) |a, k| {
        if (k > 0) fbs.writer().writeByte(' ') catch {};
        fbs.writer().writeAll(a) catch {};
    }
    var out: [8192]u8 = undefined;
    const r = ssh_control.request(pid, fbs.getWritten(), &out) catch |err| {
        std.debug.print("ssh-ctl: no SSH session with pid {d} ({s})\n", .{ pid, @errorName(err) });
        return 1;
    };
    std.io.getStdOut().writeAll(r) catch {};
    return if (std.mem.startsWith(u8, r, "error")) 1 else 0;
}

test "--share is not --share-relay, and --join takes the invite" {
    const share_only = [_][]const u8{ "deathterminal", "--share" };
    try std.testing.expect(hasFlag(&share_only, "--share"));
    const relay = [_][]const u8{ "deathterminal", "--share-relay", "9754" };
    try std.testing.expect(!hasFlag(&relay, "--share"));
    const joined = [_][]const u8{ "deathterminal", "--join", "dt1.abc" };
    try std.testing.expectEqualStrings("dt1.abc", joinArg(&joined).?);
    const eq = [_][]const u8{ "deathterminal", "--join=dt1.xyz" };
    try std.testing.expectEqualStrings("dt1.xyz", joinArg(&eq).?);
}

/// Bundle path when `exe` is `…/Something.app/Contents/MacOS/<name>`.
fn enclosingAppBundle(exe: []const u8) ?[]const u8 {
    const marker = ".app/Contents/MacOS/";
    const at = std.mem.lastIndexOf(u8, exe, marker) orelse return null;
    if (at == 0) return null;
    return exe[0 .. at + ".app".len];
}

/// On macOS, no arguments means "open the enclosing app". Any flag, including
/// `--gui` and `--tui`, keeps this process. Other operating systems never match.
fn macAppToOpen(os: std.Target.Os.Tag, args: []const []const u8, exe: []const u8) ?[]const u8 {
    if (os != .macos or args.len != 1) return null;
    return enclosingAppBundle(exe);
}

fn launchMacApp(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (builtin.os.tag != .macos or args.len != 1) return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = std.fs.selfExePath(&buf) catch return;
    const app = macAppToOpen(.macos, args, exe) orelse return;
    var child = std.process.Child.init(&.{ "open", "-n", app }, allocator);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Inherit;
    const term = child.spawnAndWait() catch |err| {
        std.debug.print("deathterminal: open {s}: {s}\n", .{ app, @errorName(err) });
        std.process.exit(1);
    };
    switch (term) {
        .Exited => |code| std.process.exit(code),
        .Signal, .Stopped, .Unknown => std.process.exit(1),
    }
}

test "macOS bare argv opens the enclosing app; flags and other OS do not" {
    const app = "/Users/a/Applications/YouNeeK Death Terminal.app/Contents/MacOS/deathterminal";
    const bare = [_][]const u8{"deathterminal"};
    try std.testing.expectEqualStrings("/Users/a/Applications/YouNeeK Death Terminal.app", macAppToOpen(.macos, &bare, app).?);
    const gui = [_][]const u8{ "deathterminal", "--gui" };
    try std.testing.expect(macAppToOpen(.macos, &gui, app) == null);
    const tui = [_][]const u8{ "deathterminal", "--tui" };
    try std.testing.expect(macAppToOpen(.macos, &tui, app) == null);
    const ssh = [_][]const u8{ "deathterminal", "--ssh", "box" };
    try std.testing.expect(macAppToOpen(.macos, &ssh, app) == null);
    try std.testing.expect(macAppToOpen(.linux, &bare, app) == null);
    try std.testing.expect(macAppToOpen(.windows, &bare, app) == null);
    try std.testing.expect(macAppToOpen(.macos, &bare, "/usr/local/bin/deathterminal") == null);
    const nested = "/tmp/Outer.app/Contents/MacOS/Inner.app/Contents/MacOS/deathterminal";
    try std.testing.expectEqualStrings("/tmp/Outer.app/Contents/MacOS/Inner.app", enclosingAppBundle(nested).?);
}

fn joinArg(args: []const []const u8) ?[]const u8 {
    for (args[1..], 1..) |a, i| {
        if (std.mem.eql(u8, a, "--join") and i + 1 < args.len) return args[i + 1];
        if (std.mem.startsWith(u8, a, "--join=")) return a["--join=".len..];
    }
    return null;
}

fn sshArg(args: []const []const u8) ?[]const u8 {
    for (args[1..], 1..) |a, i| {
        if (std.mem.eql(u8, a, "--ssh") and i + 1 < args.len) return args[i + 1];
        if (std.mem.startsWith(u8, a, "--ssh=")) return a["--ssh=".len..];
    }
    return null;
}

fn hasFontSizeEq(args: []const []const u8) bool {
    for (args[1..]) |a| if (std.mem.startsWith(u8, a, "--font-size=")) return true;
    return false;
}

fn hasFlag(args: []const []const u8, flag: []const u8) bool {
    for (args[1..]) |a| if (std.mem.eql(u8, a, flag)) return true;
    return false;
}

fn printBanner() !void {
    // Interactive launches only: skip when stderr is piped or redirected.
    if (!std.io.getStdErr().isTty()) return;
    const banner =
        "  \x1b[1;92m         ▄▄██████████▄▄\x1b[0m\n" ++
        "  \x1b[1;92m       ▄████████████████▄\x1b[0m\n" ++
        "  \x1b[1;92m      ████████████████████\x1b[0m\n" ++
        "  \x1b[1;92m      ███▀    ████    ▀███\x1b[0m\n" ++
        "  \x1b[1;92m      ███▄   ▄█▀▀█▄   ▄███\x1b[0m\n" ++
        "  \x1b[1;92m       ▀█████▀ ▄▄ ▀█████▀\x1b[0m\n" ++
        "  \x1b[1;92m         ▀███▄▄▄▄▄▄███▀\x1b[0m\n" ++
        "  \x1b[1;32m          █▌█▌█▌█▌█▌█▌\x1b[0m\n" ++
        "  \x1b[1;32m          ▀▀▀▀▀▀▀▀▀▀▀▀\x1b[0m\n" ++
        "  \x1b[1;92m\x1b[0m\n" ++
        "  \x1b[1;92m      >-\x1b[0m\n" ++
        "\x1b[1;92m  YouNeeK Death Terminal\x1b[0m\n" ++
        "\n" ++
        "  Brutalist Terminal Emulator with AI-Powered Autocomplete\n" ++
        "\n";
    std.debug.print("{s}\n", .{banner});
}

fn printVersion() !void {
    std.debug.print("YouNeeK Death Terminal v{s}\n", .{VERSION});
    std.debug.print("Built with Zig {s}\n", .{builtin.zig_version_string});
    std.debug.print("Target: {s}-{s}\n", .{ @tagName(builtin.cpu.arch), @tagName(builtin.os.tag) });
}

fn printHelp() !void {
    const help_text =
        \\YouNeeK Death Terminal - Brutalist Terminal Emulator
        \\
        \\USAGE:
        \\    deathterminal [OPTIONS]
        \\
        \\OPTIONS:
        \\    -h, --help       Print this help message
        \\    -v, --version    Print version information
        \\    --config <file>  Config file (.lua, or legacy key = value .txt). Default:
        \\                     $XDG_CONFIG_HOME/death-terminal/config.lua (~/.config/...);
        \\                     Windows: %APPDATA%\\death-terminal\\config.lua
        \\    --print-default-config  Print a documented config.lua with every default
        \\    --login          Sign in or create your account (required before any shell starts)
        \\    --whoami         Show which account is signed in
        \\    --sign-out       Sign out (alias --logout); new tabs ask you to log in again
        \\    --whats-new      Print CHANGELOG.md (also the command palette entry "What's new")
        \\    --lua-unsafe     Give config.lua the full Lua library (io, os.execute, require)
        \\    --print-shell-integration <bash|zsh|fish>  Print the OSC 133 shell snippet
        \\    --ssh <target>   Open a window connected over SSH (built-in client). <target> is a
        \\                     config.ssh.profiles name, a ~/.ssh/config Host, or user@host[:port]
        \\    --ssh-session <target> [-L|-R|-D spec]...  Run the SSH client in this terminal
        \\    --ssh-ctl <pid> <cmd>   Control a running session: status, list, toggle <n>,
        \\                     on <n>, off <n>, add <spec>, reconnect
        \\    --share          Host this terminal and print the invite (LAN IP, port, and code)
        \\    --join <invite>  Watch that shared pane (invite code, or a deathterminal://join/ link)
        \\    --share-relay <host:port|port>  Run a self-hosted TCP rendezvous (see docs/SHARING.md).
        \\                     The default share path is the hosted wss relay; this is the TCP splice.
        \\    --plugins list | enable <name> | disable <name>
        \\                     Show installed plugins (and their permissions), or switch
        \\                     one on/off; see docs/PLUGINS.md
        \\    --no-plugins     Start without loading any plugin
        \\    --no-ai          Disable AI command suggestions
        \\    --no-voice       Do not speak AI answers. The key stays in ELEVENLABS_API_KEY, never in config
        \\    --ai-setup       Set up offline AI: report, then download the built-in model (about
        \\                     470 MB, checksum-verified) if it is not bundled. --ollama also installs
        \\                     and starts Ollama (optional). --dry-run lists the steps only.
        \\    --doctor         Only print whether config, the built-in model, Ollama, and the voice
        \\                     key are ready. No config file is required for either.
        \\    --henad [question] Henad, the setup assistant. Offline on local Ollama (nothing leaves
        \\                     the machine) until you are online and /signin to your own Henad
        \\                     account; then the online Henad (henad.youneek.dev) guides the rest.
        \\                     --henad-offline stays offline. --henad-model <name> picks an Ollama
        \\                     model. Henad was called Nous: --nous and the other --nous-*
        \\                     flags still work. See docs/HENAD.md
        \\    --headless       Run in this terminal, without a GUI window (default)
        \\    --tui            Same as --headless. On macOS this keeps the session in the current terminal
        \\    --gui            Open a native window in this process (Wayland/X11/Win32/Cocoa; falls back to headless)
        \\                     On macOS, `deathterminal` with no arguments opens the enclosing .app
        \\                     (its own window and Dock icon) when this binary lives inside one.
        \\    --scale <n>      UI scale 1–4 (default: auto from DPI / compositor / env)
        \\    --backend <name>  Window backend: auto | x11 | wayland | win32 | cocoa
        \\    --font <retro|default>  Font renderer (retro = built-in 8x8 bitmap)
        \\    --font-family <name>    Font family (fontconfig on Linux, font folders on Windows/macOS;
        \\                            default: bundled JetBrains Mono)
        \\    --font-size <pt>        Font size in points (default: 11; Ctrl+= / Ctrl+- / Ctrl+0 zoom)
        \\    --line-height <n>       Cell height multiplier (default: 1.0)
        \\
        \\    Command-line flags override config.lua. Saving config.lua (or Ctrl+Shift+R)
        \\    reloads it live; see docs/CONFIG.md.
        \\
        \\FEATURES:
        \\    • AI command suggestions (OpenAI-compatible, local Ollama by default)
        \\    • Ask the Output (Ctrl+Shift+Q; macOS Cmd+Shift+Q, Cmd+Q still quits): question about the last command, selection, or screen
        \\    • Built-in SSH (libssh2): profiles, ProxyJump, -L/-R/-D forwards (Ctrl+Shift+S)
        \\    • Vulkan-accelerated rendering
        \\    • Lua plugins: hooks, command palette (Ctrl+Shift+P; macOS Cmd+Shift+P), status bar, themes
        \\    • Time Travel: snapshot the working tree before each command (Ctrl+Alt+T; macOS Cmd+Option+T)
        \\    • Shared Haunting: share the focused pane (Ctrl+Shift+H; macOS Cmd+Shift+H, Cmd+H is Hide).
        \\      --share prints the invite. The window also shows it and copies it.
        \\    • Brutalist, high-performance design
        \\
        \\For more information, visit: https://github.com/AndrewGrayYouNeeK/Death-terminal-
        \\
    ;
    std.debug.print("{s}\n", .{help_text});
}

test {
    _ = @import("testutil.zig");
    _ = @import("net/relay.zig");
    _ = @import("terminal/terminal.zig");
    _ = @import("terminal/ansi_parser.zig");
    _ = @import("terminal/scrollback.zig");
    _ = @import("terminal/grid_test.zig");
    _ = @import("terminal/unicode.zig");
    _ = @import("terminal/color.zig");
    _ = @import("terminal/pty.zig");
    _ = @import("terminal/pty_itest.zig");
    _ = @import("app/pty_reader.zig");
    _ = @import("terminal/input.zig");
    _ = @import("renderer/vulkan_renderer.zig");
    _ = @import("renderer/loader.zig");
    _ = @import("renderer/vulkan_c.zig");
    _ = @import("renderer/pipeline.zig");
    _ = @import("renderer/text_renderer.zig");
    _ = @import("renderer/gpu_present.zig");
    _ = @import("renderer/text_pipeline.zig");
    _ = @import("renderer/software.zig");
    _ = @import("platform/window.zig");
    _ = @import("platform/dpi.zig");
    _ = @import("platform/events.zig");
    _ = @import("font/atlas.zig");
    _ = @import("font/box.zig");
    _ = @import("font/discovery.zig");
    _ = @import("font/face_set.zig");
    _ = @import("font/retro.zig");
    _ = @import("font/fonts.zig");
    _ = @import("renderer/frame.zig");
    _ = @import("renderer/ansi_render_test.zig");
    _ = @import("terminal/selection.zig");
    _ = @import("terminal/search.zig");
    _ = @import("terminal/urls.zig");
    _ = @import("app/prefs.zig");
    _ = @import("app/ui.zig");
    _ = @import("app/palette.zig");
    _ = @import("app/tour.zig");
    _ = @import("app/layout.zig");
    _ = @import("app/tabs.zig");
    _ = @import("app/spawn.zig");
    _ = @import("app/session.zig");
    _ = @import("app/layout_state.zig");
    _ = @import("muscle/session.zig");
    _ = @import("plugins/permissions.zig");
    _ = @import("plugins/value.zig");
    _ = @import("plugins/manifest.zig");
    _ = @import("plugins/jobs.zig");
    _ = @import("plugins/host_test.zig");
    _ = @import("plugins/registry.zig");
    _ = @import("platform/wayland_backend.zig");
    _ = @import("platform/win32_backend.zig");
    _ = @import("platform/io.zig");
    _ = @import("platform/env.zig");
    _ = @import("platform/objc.zig");
    _ = @import("platform/cocoa_backend.zig");
    _ = @import("platform/procinfo.zig");
    _ = @import("terminal/pty_windows.zig");
    _ = @import("app/event_loop.zig");
    _ = @import("app/config_watch.zig");
    _ = @import("config/config.zig");
    _ = @import("timetravel/mod.zig");
    _ = @import("app/time_travel.zig");
    _ = @import("config/themes.zig");
    _ = @import("config/lua_config.zig");
    _ = @import("config/lua_config_test.zig");
    _ = @import("scripting/lua.zig");
    _ = @import("net/dial.zig");
    _ = @import("ai/redact.zig");
    _ = @import("ai/openai.zig");
    _ = @import("ai/context.zig");
    _ = @import("ai/engine.zig");
    _ = @import("ai/voice.zig");
    _ = @import("ai/doctor.zig");
    _ = @import("ai/local.zig");
    _ = @import("ai/builtin.zig");
    _ = @import("ai/henad.zig");
    _ = @import("ai/henad_cli.zig");
    _ = @import("app/ai_controller.zig");
    _ = @import("app/shell_inject.zig");
    _ = @import("ghost/match.zig");
    _ = @import("ghost/expand.zig");
    _ = @import("ghost/impact.zig");
    _ = @import("ghost/hold.zig");
    _ = @import("ghost/explain.zig");
    _ = @import("ghost/time_travel.zig");
    // The built-in SSH client is Linux-only.
    if (builtin.os.tag == .linux) {
        _ = @import("ssh/forward.zig");
        _ = @import("ssh/ssh_config.zig");
        _ = @import("ssh/target.zig");
        _ = @import("ssh/tty.zig");
        _ = @import("ssh/keyfile.zig");
        _ = @import("ssh/known_hosts.zig");
        _ = @import("ssh/cert.zig");
        _ = @import("ssh/bridge.zig");
        _ = @import("ssh/session.zig");
        _ = @import("ssh/sftp.zig");
        _ = @import("ssh/control.zig");
        _ = @import("ssh/client.zig");
    }
    _ = @import("scripting/lua_engine.zig");
    _ = @import("auth/supabase.zig");
    _ = @import("auth/store.zig");
    _ = @import("auth/gate.zig");
    _ = @import("share.zig");
    _ = @import("app/share_ctrl.zig");
    _ = @import("leak_check.zig");
    _ = @import("bench_sample.zig");
}

test "basic functionality" {
    const testing = std.testing;
    try testing.expect(true);
}
