const std = @import("std");

fn addPlatform(b: *std.Build, step: *std.Build.Step.Compile, target: std.Build.ResolvedTarget) void {
    step.linkLibC();
    // Vulkan is loaded at run time (vulkan-1.dll / libvulkan.so.1 /
    // libvulkan.1.dylib, see renderer/loader.zig); only the headers are
    // needed to build, and they're vendored so cross builds work.
    step.addIncludePath(b.path("vendor/vulkan-headers/include"));
    if (target.result.os.tag == .linux) {
        step.linkSystemLibrary("X11");
        step.linkSystemLibrary("wayland-client");
        step.linkSystemLibrary("xkbcommon");
        // Fonts: FreeType rasterizer, HarfBuzz shaping, fontconfig lookup.
        step.linkSystemLibrary("freetype2");
        step.linkSystemLibrary("harfbuzz");
        step.linkSystemLibrary("fontconfig");
        step.addIncludePath(b.path("src/platform/wayland"));
        step.addCSourceFile(.{
            .file = b.path("src/platform/wayland/xdg-shell-protocol.c"),
            .flags = &.{ "-std=c99", "-DWL_EXPORT=" },
        });
        step.addCSourceFile(.{
            .file = b.path("src/platform/wayland/primary-selection-protocol.c"),
            .flags = &.{ "-std=c99", "-DWL_EXPORT=" },
        });
        step.addCSourceFile(.{
            .file = b.path("src/platform/wayland/xdg_shim.c"),
            .flags = &.{ "-std=c99", "-DWL_EXPORT=" },
        });
    } else if (target.result.os.tag == .windows) {
        step.linkSystemLibrary("user32");
        step.linkSystemLibrary("gdi32");
        step.linkSystemLibrary("shell32");
        step.linkSystemLibrary("ws2_32");
        addFontLibs(b, step, target);
    } else if (target.result.os.tag == .macos) {
        // AppKit / QuartzCore / Metal are opened at run time (dlopen), so
        // cross builds need no macOS SDK; only libSystem is linked.
        addFontLibs(b, step, target);
    }
}

/// FreeType 2.13.3 + HarfBuzz 10.1.0 built from source (Windows, macOS),
/// with zlib and libpng so sbix/CBDT colour bitmaps decode.
/// Lazy dependencies: fetched on the first build for these targets.
fn addFontLibs(b: *std.Build, step: *std.Build.Step.Compile, target: std.Build.ResolvedTarget) void {
    const ft = b.lazyDependency("freetype", .{}) orelse return;
    const hb = b.lazyDependency("harfbuzz", .{}) orelse return;
    const zlib = b.lazyDependency("zlib", .{}) orelse return;
    const png = b.lazyDependency("libpng", .{}) orelse return;
    const png_conf = b.addWriteFiles();
    _ = png_conf.addCopyFile(png.path("scripts/pnglibconf.h.prebuilt"), "pnglibconf.h");
    step.addIncludePath(png_conf.getDirectory());
    step.step.dependOn(&png_conf.step);
    const zlib_flags: []const []const u8 = if (target.result.os.tag == .windows)
        &.{ "-std=c99", "-fno-sanitize=undefined" }
    else
        &.{ "-std=c99", "-fno-sanitize=undefined", "-DHAVE_UNISTD_H" };
    const zlib_srcs = [_][]const u8{
        "adler32.c", "crc32.c", "deflate.c", "infback.c", "inffast.c", "inflate.c", "inftrees.c", "trees.c", "zutil.c", "compress.c", "uncompr.c",
    };
    step.addIncludePath(zlib.path(""));
    step.addCSourceFiles(.{ .root = zlib.path(""), .files = &zlib_srcs, .flags = zlib_flags });
    const png_flags = [_][]const u8{
        "-std=c99",
        "-fno-sanitize=undefined",
        "-DPNG_ARM_NEON_OPT=0",
        "-DPNG_INTEL_SSE_OPT=0",
        "-DPNG_MIPS_MSA_OPT=0",
        "-DPNG_POWERPC_VSX_OPT=0",
    };
    const png_srcs = [_][]const u8{
        "png.c",      "pngerror.c", "pngget.c",   "pngmem.c", "pngpread.c", "pngread.c",
        "pngrio.c",   "pngrtran.c", "pngrutil.c", "pngset.c", "pngtrans.c", "pngwio.c",
        "pngwrite.c", "pngwtran.c", "pngwutil.c",
    };
    step.addIncludePath(png.path(""));
    step.addCSourceFiles(.{ .root = png.path(""), .files = &png_srcs, .flags = &png_flags });
    const ft_srcs = [_][]const u8{
        "src/autofit/autofit.c", "src/base/ftbase.c",       "src/base/ftbbox.c",       "src/base/ftbdf.c",
        "src/base/ftbitmap.c",   "src/base/ftcid.c",        "src/base/ftfstype.c",     "src/base/ftgasp.c",
        "src/base/ftglyph.c",    "src/base/ftgxval.c",      "src/base/ftinit.c",       "src/base/ftmm.c",
        "src/base/ftotval.c",    "src/base/ftpatent.c",     "src/base/ftpfr.c",        "src/base/ftstroke.c",
        "src/base/ftsynth.c",    "src/base/fttype1.c",      "src/base/ftwinfnt.c",     "src/base/ftsystem.c",
        "src/base/ftdebug.c",    "src/bdf/bdf.c",           "src/cache/ftcache.c",     "src/cff/cff.c",
        "src/cid/type1cid.c",    "src/gzip/ftgzip.c",       "src/lzw/ftlzw.c",         "src/pcf/pcf.c",
        "src/pfr/pfr.c",         "src/psaux/psaux.c",       "src/pshinter/pshinter.c", "src/psnames/psnames.c",
        "src/raster/raster.c",   "src/sdf/sdf.c",           "src/sfnt/sfnt.c",         "src/smooth/smooth.c",
        "src/svg/svg.c",         "src/truetype/truetype.c", "src/type1/type1.c",       "src/type42/type42.c",
        "src/winfonts/winfnt.c",
    };
    step.addIncludePath(ft.path("include"));
    step.addCSourceFiles(.{
        .root = ft.path(""),
        .files = &ft_srcs,
        .flags = &.{ "-std=c99", "-DFT2_BUILD_LIBRARY", "-DFT_CONFIG_OPTION_USE_PNG", "-fno-sanitize=undefined" },
    });
    step.addIncludePath(hb.path("src"));
    step.addCSourceFile(.{
        .file = hb.path("src/harfbuzz.cc"),
        .flags = &.{ "-std=c++11", "-DHAVE_FREETYPE=1", "-fno-exceptions", "-fno-rtti", "-fno-sanitize=undefined", "-DHB_NO_MT" },
    });
    step.linkLibCpp();
}

/// Vendored Lua 5.4 (vendor/lua-5.4.7), compiled into the binary so there is
/// no system Lua dependency. lua.c/luac.c (the standalone tools) are not
/// vendored.
fn addLua(b: *std.Build, step: *std.Build.Step.Compile, target: std.Build.ResolvedTarget) void {
    const srcs = [_][]const u8{
        "lapi.c",     "lcode.c",    "lctype.c",   "ldebug.c",  "ldo.c",      "ldump.c",   "lfunc.c",
        "lgc.c",      "llex.c",     "lmem.c",     "lobject.c", "lopcodes.c", "lparser.c", "lstate.c",
        "lstring.c",  "ltable.c",   "ltm.c",      "lundump.c", "lvm.c",      "lzio.c",    "lauxlib.c",
        "lbaselib.c", "lcorolib.c", "ldblib.c",   "liolib.c",  "lmathlib.c", "loadlib.c", "loslib.c",
        "lstrlib.c",  "ltablib.c",  "lutf8lib.c", "linit.c",
    };
    const posix = target.result.os.tag == .linux or target.result.os.tag == .macos;
    const flags: []const []const u8 = if (posix)
        &.{ "-std=gnu99", "-DLUA_USE_POSIX", "-fno-sanitize=undefined" }
    else
        &.{ "-std=gnu99", "-fno-sanitize=undefined" };
    step.addIncludePath(b.path("vendor/lua-5.4.7/src"));
    step.addCSourceFiles(.{ .root = b.path("vendor/lua-5.4.7/src"), .files = &srcs, .flags = flags });
}

/// Vendored llama.cpp / ggml (vendor/llama.cpp, MIT, see its LICENSE and
/// VENDOR.md): the built-in offline AI. CPU backend only. Always built
/// ReleaseFast, since a Debug ggml is far too slow even for tests. On
/// x86_64 the ggml-cpu kernels target x86-64-v3 (AVX2/FMA/F16C); the app
/// checks CPUID before the first call and reports the built-in model as
/// unavailable on older CPUs. On aarch64 NEON is part of the baseline.
const Llama = struct { core: *std.Build.Step.Compile, cpu: *std.Build.Step.Compile };

fn llamaLibrary(b: *std.Build, target: std.Build.ResolvedTarget) Llama {
    const v = "vendor/llama.cpp/";
    const os = target.result.os.tag;
    var defs = std.ArrayList([]const u8).init(b.allocator);
    defs.appendSlice(&.{ "-DNDEBUG", "-DGGML_USE_CPU", "-DGGML_USE_LLAMAFILE", "-DGGML_USE_CPU_REPACK", "-DGGML_SCHED_MAX_COPIES=4", "-fno-sanitize=undefined", "-Wno-everything" }) catch @panic("oom");
    switch (os) {
        .linux => defs.appendSlice(&.{ "-D_XOPEN_SOURCE=600", "-D_GNU_SOURCE" }) catch @panic("oom"),
        .macos => defs.appendSlice(&.{ "-D_XOPEN_SOURCE=600", "-D_DARWIN_C_SOURCE" }) catch @panic("oom"),
        .windows => defs.appendSlice(&.{ "-D_CRT_SECURE_NO_WARNINGS", "-D_WIN32_WINNT=0x0A00" }) catch @panic("oom"),
        else => {},
    }
    const cflags = std.mem.concat(b.allocator, []const u8, &.{ defs.items, &.{"-std=gnu11"} }) catch @panic("oom");
    const cxxflags = std.mem.concat(b.allocator, []const u8, &.{ defs.items, &.{"-std=c++17"} }) catch @panic("oom");

    // Same CPU model for every build of a target (the native CPU's AVX-512
    // set trips clang's evex512 checks): baseline for the core, v3 for kernels.
    const core_target = if (target.result.cpu.arch == .x86_64) retarget(b, target, &std.Target.x86.cpu.x86_64) else target;
    const cpu_target = if (target.result.cpu.arch == .x86_64) retarget(b, target, &std.Target.x86.cpu.x86_64_v3) else target;
    const core = b.addStaticLibrary(.{ .name = "llama", .target = core_target, .optimize = .ReleaseFast });
    const cpu = b.addStaticLibrary(.{ .name = "ggml-cpu", .target = cpu_target, .optimize = .ReleaseFast });
    for ([_]*std.Build.Step.Compile{ core, cpu }) |lib| {
        lib.linkLibC();
        lib.linkLibCpp();
        for ([_][]const u8{ "include", "ggml/include", "ggml/src", "ggml/src/ggml-cpu", "src" }) |dir| lib.addIncludePath(b.path(b.fmt("{s}{s}", .{ v, dir })));
    }
    core.addCSourceFiles(.{ .root = b.path(v ++ "ggml/src"), .files = &.{ "ggml.c", "ggml-alloc.c", "ggml-quants.c" }, .flags = cflags });
    core.addCSourceFiles(.{ .root = b.path(v ++ "ggml/src"), .files = &.{ "ggml.cpp", "ggml-backend.cpp", "ggml-backend-meta.cpp", "ggml-opt.cpp", "ggml-threading.cpp", "gguf.cpp", "ggml-backend-reg.cpp", "ggml-backend-dl.cpp" }, .flags = cxxflags });
    core.addCSourceFiles(.{ .root = b.path(v ++ "src"), .files = &.{
        "llama.cpp",               "llama-adapter.cpp",            "llama-arch.cpp",              "llama-batch.cpp",
        "llama-chat.cpp",          "llama-context.cpp",            "llama-cparams.cpp",           "llama-grammar.cpp",
        "llama-graph.cpp",         "llama-hparams.cpp",            "llama-impl.cpp",              "llama-io.cpp",
        "llama-kv-cache.cpp",      "llama-kv-cache-iswa.cpp",      "llama-kv-cache-dsa.cpp",      "llama-kv-cache-dsa-iswa.cpp",
        "llama-kv-cache-msa.cpp",  "llama-kv-cache-dsv4.cpp",      "llama-memory.cpp",            "llama-moe-cache.cpp",
        "llama-memory-hybrid.cpp", "llama-memory-hybrid-iswa.cpp", "llama-memory-hybrid-idx.cpp", "llama-memory-recurrent.cpp",
        "llama-mmap.cpp",          "llama-model-loader.cpp",       "llama-model-saver.cpp",       "llama-model.cpp",
        "llama-quant.cpp",         "llama-sampler.cpp",            "llama-vocab.cpp",             "unicode-data.cpp",
        "unicode.cpp",
    }, .flags = cxxflags });
    // Every model architecture (llama-model.cpp refers to all of them).
    var models = std.ArrayList([]const u8).init(b.allocator);
    var dir = b.build_root.handle.openDir(v ++ "src/models", .{ .iterate = true }) catch @panic("vendor/llama.cpp/src/models missing");
    defer dir.close();
    var it = dir.iterate();
    while (it.next() catch null) |e| {
        if (e.kind == .file and std.mem.endsWith(u8, e.name, ".cpp")) models.append(b.dupe(e.name)) catch @panic("oom");
    }
    std.mem.sort([]const u8, models.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    core.addCSourceFiles(.{ .root = b.path(v ++ "src/models"), .files = models.items, .flags = cxxflags });

    const arch_dir: []const u8 = if (target.result.cpu.arch.isAARCH64()) "arm" else "x86";
    const cpu_root = v ++ "ggml/src/ggml-cpu/";
    cpu.addCSourceFiles(.{ .root = b.path(cpu_root), .files = &.{ "ggml-cpu.c", "quants.c" }, .flags = cflags });
    cpu.addCSourceFile(.{ .file = b.path(b.fmt("{s}arch/{s}/quants.c", .{ cpu_root, arch_dir })), .flags = cflags });
    cpu.addCSourceFiles(.{ .root = b.path(cpu_root), .files = &.{
        "ggml-cpu.cpp",        "repack.cpp",    "hbm.cpp",         "traits.cpp",
        "amx/amx.cpp",         "amx/mmq.cpp",   "tiled/tiled.cpp", "tiled/tiled-kernel.cpp",
        "binary-ops.cpp",      "unary-ops.cpp", "vec.cpp",         "ops.cpp",
        "llamafile/sgemm.cpp",
    }, .flags = cxxflags });
    cpu.addCSourceFile(.{ .file = b.path(b.fmt("{s}arch/{s}/repack.cpp", .{ cpu_root, arch_dir })), .flags = cxxflags });
    return .{ .core = core, .cpu = cpu };
}

var llama_cache: ?std.StringHashMap(Llama) = null;

/// One llama build per target, shared by the app, tests and bench.
fn llamaFor(b: *std.Build, target: std.Build.ResolvedTarget) Llama {
    if (llama_cache == null) llama_cache = std.StringHashMap(Llama).init(b.allocator);
    const key = b.fmt("{s}-{s}", .{ target.result.zigTriple(b.allocator) catch @panic("oom"), target.result.cpu.model.name });
    if (llama_cache.?.get(key)) |l| return l;
    const l = llamaLibrary(b, target);
    llama_cache.?.put(key, l) catch @panic("oom");
    return l;
}

fn retarget(b: *std.Build, target: std.Build.ResolvedTarget, model: *const std.Target.Cpu.Model) std.Build.ResolvedTarget {
    return b.resolveTargetQuery(.{
        .cpu_arch = target.result.cpu.arch,
        .os_tag = target.result.os.tag,
        .abi = target.result.abi,
        .cpu_model = .{ .explicit = model },
        .os_version_min = target.query.os_version_min,
        .glibc_version = target.query.glibc_version,
    });
}

fn addLlama(b: *std.Build, step: *std.Build.Step.Compile, llama: Llama) void {
    step.linkLibCpp();
    step.addIncludePath(b.path("vendor/llama.cpp/include"));
    step.addIncludePath(b.path("vendor/llama.cpp/ggml/include"));
    step.linkLibrary(llama.core);
    step.linkLibrary(llama.cpu);
}

/// Vendored libssh2 1.11.1 (vendor/libssh2-1.11.1) with the OpenSSL
/// backend: compiled here, linked against the system libcrypto.
fn addLibssh2(b: *std.Build, step: *std.Build.Step.Compile, target: std.Build.ResolvedTarget) void {
    if (target.result.os.tag != .linux) return;
    const srcs = [_][]const u8{
        "agent.c",  "bcrypt_pbkdf.c", "channel.c",  "comp.c",                "chacha.c",    "cipher-chachapoly.c", "crypt.c",
        "crypto.c", "global.c",       "hostkey.c",  "keepalive.c",           "kex.c",       "knownhost.c",         "mac.c",
        "misc.c",   "packet.c",       "pem.c",      "poly1305.c",            "publickey.c", "scp.c",               "session.c",
        "sftp.c",   "transport.c",    "userauth.c", "userauth_kbd_packet.c", "version.c",   "openssl.c",
    };
    step.addIncludePath(b.path("vendor/libssh2-1.11.1/include"));
    step.addCSourceFiles(.{
        .root = b.path("vendor/libssh2-1.11.1/src"),
        .files = &srcs,
        .flags = &.{ "-std=gnu99", "-DHAVE_CONFIG_H", "-DLIBSSH2_OPENSSL", "-fno-sanitize=undefined" },
    });
    // Keepalive-reply bookkeeping that needs libssh2's private headers.
    step.addIncludePath(b.path("vendor/libssh2-1.11.1/src"));
    step.addCSourceFile(.{
        .file = b.path("src/ssh/libssh2_extra.c"),
        .flags = &.{ "-std=gnu99", "-DHAVE_CONFIG_H", "-DLIBSSH2_OPENSSL", "-fno-sanitize=undefined" },
    });
    step.linkSystemLibrary("crypto");
}

/// The documented default config, printed by --print-default-config.
fn addChangelog(b: *std.Build, step: *std.Build.Step.Compile) void {
    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(b.path("CHANGELOG.md"), "CHANGELOG.md");
    const mod = wf.add("changelog.zig", "pub const text = @embedFile(\"CHANGELOG.md\");\n");
    step.root_module.addAnonymousImport("changelog", .{ .root_source_file = mod });
}

fn addDefaultConfig(b: *std.Build, step: *std.Build.Step.Compile) void {
    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(b.path("config.example.lua"), "config.example.lua");
    const mod = wf.add("default_config.zig", "pub const text = @embedFile(\"config.example.lua\");\n");
    step.root_module.addAnonymousImport("default_config", .{ .root_source_file = mod });
}

/// Shell integration snippets (shell-integration/*), printed by
/// --print-shell-integration and injected into bash/zsh/fish.
fn addShellIntegration(b: *std.Build, step: *std.Build.Step.Compile) void {
    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(b.path("shell-integration/bash.sh"), "bash.sh");
    _ = wf.addCopyFile(b.path("shell-integration/zsh.zsh"), "zsh.zsh");
    _ = wf.addCopyFile(b.path("shell-integration/fish.fish"), "fish.fish");
    const mod = wf.add("shell_scripts.zig",
        \\pub const bash = @embedFile("bash.sh");
        \\pub const zsh = @embedFile("zsh.zsh");
        \\pub const fish = @embedFile("fish.fish");
        \\
    );
    step.root_module.addAnonymousImport("shell_scripts", .{ .root_source_file = mod });
}

/// YouNeeK Time plugin sources. `@embedFile` cannot leave `src/`, so the
/// build copies `plugins/youneek-time` next to a tiny module.
fn addYouneekPlugin(b: *std.Build, step: *std.Build.Step.Compile) void {
    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(b.path("plugins/youneek-time/manifest.lua"), "manifest.lua");
    _ = wf.addCopyFile(b.path("plugins/youneek-time/init.lua"), "init.lua");
    _ = wf.addCopyFile(b.path("plugins/youneek-time/lib/clock.lua"), "lib/clock.lua");
    _ = wf.addCopyFile(b.path("plugins/youneek-time/lib/moon.lua"), "lib/moon.lua");
    const mod = wf.add("youneek_plugin.zig",
        \\pub const manifest = @embedFile("manifest.lua");
        \\pub const init = @embedFile("init.lua");
        \\pub const clock = @embedFile("lib/clock.lua");
        \\pub const moon = @embedFile("lib/moon.lua");
        \\
    );
    step.root_module.addAnonymousImport("youneek_plugin", .{ .root_source_file = mod });
}

/// Bundled default font (JetBrains Mono, SIL OFL 1.1), embedded with
/// `@embedFile("jbm_regular")` etc.
/// Green-skull Dock icon. `@embedFile("dock_icon")` in the Cocoa backend.
fn addDockIcon(b: *std.Build, step: *std.Build.Step.Compile) void {
    step.root_module.addAnonymousImport("dock_icon", .{ .root_source_file = b.path("packaging/macos/AppIcon-1024.png") });
}

fn addFonts(b: *std.Build, step: *std.Build.Step.Compile) void {
    const files = [_][2][]const u8{
        .{ "jbm_regular", "assets/fonts/JetBrainsMono/JetBrainsMono-Regular.ttf" },
        .{ "jbm_bold", "assets/fonts/JetBrainsMono/JetBrainsMono-Bold.ttf" },
        .{ "jbm_italic", "assets/fonts/JetBrainsMono/JetBrainsMono-Italic.ttf" },
        .{ "jbm_bold_italic", "assets/fonts/JetBrainsMono/JetBrainsMono-BoldItalic.ttf" },
    };
    for (files) |f| step.root_module.addAnonymousImport(f[0], .{ .root_source_file = b.path(f[1]) });
}

/// The release version (keep build.zig.zon in sync). `-Dversion=` can
/// override it, e.g. for snapshot builds.
const default_version = "0.1.0";

/// Account sign-in (Supabase Auth). Only the public project URL and the
/// public anon key are compiled in; they are safe to ship in a client.
const default_supabase_url = "https://dbtygwwaouallxdtqmmc.supabase.co";
const default_supabase_anon_key = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImRidHlnd3dhb3VhbGx4ZHRxbW1jIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTIxNDMxMDUsImV4cCI6MjEwNzcxOTEwNX0.lQ88H1sWWUyrltzYCUMAyYvsVam6QBVHltFD-uFiv9k";

const AuthOptions = struct {
    required: bool = true,
    supabase_url: []const u8 = default_supabase_url,
    supabase_anon_key: []const u8 = default_supabase_anon_key,
};
var auth_options: AuthOptions = .{};

fn addVersion(b: *std.Build, step: *std.Build.Step.Compile, version: []const u8) void {
    const opts = b.addOptions();
    opts.addOption([]const u8, "version", version);
    opts.addOption(bool, "auth_required", auth_options.required);
    opts.addOption([]const u8, "supabase_url", auth_options.supabase_url);
    opts.addOption([]const u8, "supabase_anon_key", auth_options.supabase_anon_key);
    step.root_module.addOptions("build_options", opts);
}

/// Everything the app executable needs, for a given target/optimisation.
fn addApp(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, version: []const u8) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = "deathterminal",
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    addPlatform(b, exe, target);
    addFonts(b, exe);
    addDockIcon(b, exe);
    addYouneekPlugin(b, exe);
    addLua(b, exe, target);
    addLlama(b, exe, llamaFor(b, target));
    addLibssh2(b, exe, target);
    addDefaultConfig(b, exe);
    addChangelog(b, exe);
    addShellIntegration(b, exe);
    addVersion(b, exe, version);
    if (target.result.os.tag == .windows) {
        // Icon + version info. Generated so `-Dversion` reaches the exe
        // (packaging/windows/deathterminal.rc is the checked-in 0.1.0 copy).
        exe.addWin32ResourceFile(.{ .file = winResource(b, version) });
        // GUI binary without a console window would hide headless mode;
        // keep the console subsystem (Windows Terminal friendly).
    }
    return exe;
}

/// `0.1.0` -> `0,1,0,0`. A leading non-numeric suffix stops the parse.
fn commaVersion(b: *std.Build, version: []const u8) []const u8 {
    var nums = [4]u32{ 0, 0, 0, 0 };
    var part: usize = 0;
    var n: u32 = 0;
    var saw = false;
    for (version) |c| {
        if (c >= '0' and c <= '9') {
            saw = true;
            n = n * 10 + (c - '0');
        } else if (c == '.' and part < 3) {
            nums[part] = n;
            part += 1;
            n = 0;
            saw = false;
        } else break;
    }
    if (saw and part < 4) nums[part] = n;
    return b.fmt("{d},{d},{d},{d}", .{ nums[0], nums[1], nums[2], nums[3] });
}

fn winResource(b: *std.Build, version: []const u8) std.Build.LazyPath {
    // The icon path has to be relative. zig's rc compiler treats a leading
    // "/" as a command-line switch, so an absolute path fails with FileNotFound.
    const filever = commaVersion(b, version);
    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(b.path("packaging/windows/deathterminal.ico"), "deathterminal.ico");
    const rc = b.fmt(
        \\#include <winver.h>
        \\
        \\1 ICON "deathterminal.ico"
        \\
        \\VS_VERSION_INFO VERSIONINFO
        \\FILEVERSION {s}
        \\PRODUCTVERSION {s}
        \\FILEFLAGSMASK 0x3fL
        \\FILEFLAGS 0x0L
        \\FILEOS VOS_NT_WINDOWS32
        \\FILETYPE VFT_APP
        \\FILESUBTYPE 0x0L
        \\BEGIN
        \\    BLOCK "StringFileInfo"
        \\    BEGIN
        \\        BLOCK "040904b0"
        \\        BEGIN
        \\            VALUE "CompanyName", "YouNeeK Death Terminal"
        \\            VALUE "FileDescription", "YouNeeK Death Terminal - Brutalist Terminal Emulator"
        \\            VALUE "FileVersion", "{s}"
        \\            VALUE "InternalName", "deathterminal"
        \\            VALUE "LegalCopyright", "Public domain (The Unlicense)"
        \\            VALUE "OriginalFilename", "deathterminal.exe"
        \\            VALUE "ProductName", "YouNeeK Death Terminal"
        \\            VALUE "ProductVersion", "{s}"
        \\        END
        \\    END
        \\    BLOCK "VarFileInfo"
        \\    BEGIN
        \\        VALUE "Translation", 0x409, 1200
        \\    END
        \\END
        \\
    , .{ filever, filever, version, version });
    return wf.add("deathterminal.rc", rc);
}

/// `zig build release`: ReleaseFast build staged as
/// zig-out/release/deathterminal-<version>-<arch>-<os>/ plus a .tar.gz
/// (.zip for Windows) and SHA256SUMS. `-Dpackages` also builds the Linux
/// AppImage/.deb/.rpm, the macOS .app/.dmg, or the Windows NSIS installer.
fn addRelease(b: *std.Build, target: std.Build.ResolvedTarget, version: []const u8) void {
    const t = target.result;
    const os_name = switch (t.os.tag) {
        .macos => "macos",
        .windows => "windows",
        else => @tagName(t.os.tag),
    };
    const name = b.fmt("deathterminal-{s}-{s}-{s}", .{ version, @tagName(t.cpu.arch), os_name });
    const stage = b.fmt("release/{s}", .{name});
    const step = b.step("release", "Versioned release archive in zig-out/release (ReleaseFast)");

    const exe = addApp(b, target, .ReleaseFast, version);
    exe.root_module.strip = true;
    const bin_dir = if (t.os.tag == .windows) stage else b.fmt("{s}/bin", .{stage});
    const inst = b.addInstallArtifact(exe, .{
        .dest_dir = .{ .override = .{ .custom = bin_dir } },
        .pdb_dir = .disabled,
    });

    var files = std.ArrayList(*std.Build.Step).init(b.allocator);
    files.append(&inst.step) catch @panic("OOM");
    const doc_dir = if (t.os.tag == .windows) stage else b.fmt("{s}/share/doc/deathterminal", .{stage});
    for ([_][]const u8{ "README.md", "LICENSE", "CHANGELOG.md", "config.example.lua" }) |f| {
        files.append(&b.addInstallFileWithDir(b.path(f), .{ .custom = doc_dir }, f).step) catch @panic("OOM");
    }
    files.append(&b.addInstallDirectory(.{
        .source_dir = b.path("docs"),
        .install_dir = .{ .custom = doc_dir },
        .install_subdir = "docs",
    }).step) catch @panic("OOM");
    files.append(&b.addInstallDirectory(.{
        .source_dir = b.path("plugins"),
        .install_dir = .{ .custom = doc_dir },
        .install_subdir = "examples/plugins",
    }).step) catch @panic("OOM");
    if (t.os.tag != .windows) {
        files.append(&b.addInstallFileWithDir(b.path("packaging/linux/deathterminal.1"), .{ .custom = b.fmt("{s}/share/man/man1", .{stage}) }, "deathterminal.1").step) catch @panic("OOM");
    }
    if (t.os.tag == .linux) {
        files.append(&b.addInstallFileWithDir(b.path("packaging/linux/deathterminal.desktop"), .{ .custom = b.fmt("{s}/share/applications", .{stage}) }, "deathterminal.desktop").step) catch @panic("OOM");
        files.append(&b.addInstallFileWithDir(b.path("packaging/icons/deathterminal.svg"), .{ .custom = b.fmt("{s}/share/icons/hicolor/scalable/apps", .{stage}) }, "deathterminal.svg").step) catch @panic("OOM");
        for ([_][]const u8{ "16", "32", "48", "64", "128", "256", "512" }) |px| {
            files.append(&b.addInstallFileWithDir(
                b.path(b.fmt("packaging/icons/png/deathterminal-{s}.png", .{px})),
                .{ .custom = b.fmt("{s}/share/icons/hicolor/{s}x{s}/apps", .{ stage, px, px }) },
                "deathterminal.png",
            ).step) catch @panic("OOM");
        }
    }

    // The built-in AI model (packaging/fetch-ai-model.sh). The app looks
    // for it next to the binary: share/death-terminal/models (Linux, macOS
    // .app Resources/share, AppImage, .deb/.rpm) or models\ (Windows).
    if (b.option([]const u8, "ai-model-dir", "With release: folder holding the built-in AI model (.gguf) and its license, bundled into the packages")) |dir| {
        const models = if (t.os.tag == .windows) b.fmt("{s}/models", .{stage}) else b.fmt("{s}/share/death-terminal/models", .{stage});
        for ([_][]const u8{ "qwen2.5-coder-0.5b-instruct-q4_k_m.gguf", "LICENSE-qwen2.5-coder.txt" }) |f| {
            files.append(&b.addInstallFileWithDir(.{ .cwd_relative = b.pathJoin(&.{ dir, f }) }, .{ .custom = models }, f).step) catch @panic("OOM");
        }
    }

    const archive = b.addSystemCommand(&.{ "python3", "packaging/archive.py" });
    archive.addArg(b.getInstallPath(.prefix, "release"));
    archive.addArg(name);
    archive.addArg(if (t.os.tag == .windows) "zip" else "gztar");
    archive.has_side_effects = true;
    for (files.items) |s| archive.step.dependOn(s);
    step.dependOn(&archive.step);

    const packages = b.option(bool, "packages", "With `release`: Linux AppImage/.deb/.rpm, macOS .app/.dmg, or the Windows NSIS installer") orelse false;
    if (packages and t.os.tag == .linux) {
        const pkg = b.addSystemCommand(&.{ "bash", "packaging/linux/build-packages.sh" });
        pkg.addArg(version);
        pkg.addArg(b.getInstallPath(.prefix, stage));
        pkg.addArg(b.getInstallPath(.prefix, "release"));
        pkg.has_side_effects = true;
        pkg.step.dependOn(&archive.step);
        step.dependOn(&pkg.step);
    }
    if (packages and t.os.tag == .macos) {
        const app = b.addSystemCommand(&.{ "bash", "packaging/macos/make-app.sh" });
        app.addArg(b.getInstallPath(.prefix, stage));
        app.addArg(b.getInstallPath(.prefix, "release"));
        app.has_side_effects = true;
        app.step.dependOn(&archive.step);
        step.dependOn(&app.step);
    }
    if (packages and t.os.tag == .windows) {
        const setup = b.addSystemCommand(&.{ "bash", "packaging/windows/build-installer.sh" });
        setup.addArg(b.getInstallPath(.prefix, stage));
        setup.addArg(b.getInstallPath(.prefix, "release"));
        setup.has_side_effects = true;
        setup.step.dependOn(&archive.step);
        step.dependOn(&setup.step);
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "Version string (default " ++ default_version ++ ")") orelse default_version;
    auth_options = .{
        .required = b.option(bool, "auth", "Require an account sign-in before any shell starts (default true)") orelse true,
        .supabase_url = b.option([]const u8, "supabase-url", "Supabase project URL for sign-in") orelse default_supabase_url,
        .supabase_anon_key = b.option([]const u8, "supabase-anon-key", "Supabase public anon key for sign-in") orelse default_supabase_anon_key,
    };

    const exe = addApp(b, target, optimize, version);
    b.installArtifact(exe);
    addRelease(b, target, version);

    const run_cmd = b.addRunArtifact(exe);
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    const test_filters = blk: {
        const raw = b.option([]const []const u8, "test-filter", "Only run unit tests whose name contains this (repeatable)") orelse break :blk &[_][]const u8{};
        const list = b.allocator.alloc([]const u8, raw.len) catch @panic("OOM");
        for (raw, list) |r, *l| l.* = r;
        break :blk list;
    };
    // `zig build test -Dtsan=true -Dtest-filter=reader`: ThreadSanitizer
    // (Linux/macOS) for the PTY reader threads.
    const tsan = b.option(bool, "tsan", "Build the unit tests with ThreadSanitizer") orelse false;
    const unit_tests = b.addTest(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .filters = test_filters,
        .sanitize_thread = if (tsan) true else null,
    });
    addPlatform(b, unit_tests, target);
    addFonts(b, unit_tests);
    addDockIcon(b, unit_tests);
    addYouneekPlugin(b, unit_tests);
    addLua(b, unit_tests, target);
    addLlama(b, unit_tests, llamaFor(b, target));
    addLibssh2(b, unit_tests, target);
    addDefaultConfig(b, unit_tests);
    addChangelog(b, unit_tests);
    addShellIntegration(b, unit_tests);
    addVersion(b, unit_tests, version);

    // `zig build bench`: throughput benchmark, always optimised.
    const bench_exe = b.addExecutable(.{
        .name = "deathterminal-bench",
        .root_source_file = b.path("src/bench.zig"),
        .target = target,
        .optimize = if (optimize == .Debug) .ReleaseFast else optimize,
    });
    addPlatform(b, bench_exe, target);
    addFonts(b, bench_exe);
    addLua(b, bench_exe, target);
    addLlama(b, bench_exe, llamaFor(b, target));
    addDefaultConfig(b, bench_exe);
    addVersion(b, bench_exe, version);
    const run_bench = b.addRunArtifact(bench_exe);
    if (b.args) |args| run_bench.addArgs(args);
    const bench_step = b.step("bench", "Run the throughput benchmark (ReleaseFast)");
    bench_step.dependOn(&run_bench.step);

    const test_step = b.step("test", "Run unit tests");
    const run_unit_tests = b.addRunArtifact(unit_tests);
    test_step.dependOn(&run_unit_tests.step);

    // Valgrind on the GPA leak-check test when the tool exists. The script
    // exits 0 if valgrind is not installed.
    const leak = b.addSystemCommand(&.{ "sh", "tests/leak/check.sh" });
    leak.addFileArg(unit_tests.getEmittedBin());
    leak.step.dependOn(&unit_tests.step);
    test_step.dependOn(&leak.step);

    // Local sshd suite (agent, encrypted key, keyboard-interactive, ProxyJump).
    // Exit 77 is a skip so machines without sshd stay green.
    const ssh_in_test = b.addSystemCommand(&.{ "sh", "tests/ssh/in-test.sh" });
    ssh_in_test.addArtifactArg(exe);
    ssh_in_test.has_side_effects = true;
    test_step.dependOn(&ssh_in_test.step);

    // `zig build test-ssh`: integration tests against a throwaway local
    // sshd (needs openssh-server and passwordless sudo; see tests/ssh).
    const ssh_tests = b.addSystemCommand(&.{ "python3", "tests/ssh/run.py" });
    ssh_tests.addArtifactArg(exe);
    ssh_tests.has_side_effects = true;
    const ssh_step = b.step("test-ssh", "SSH integration tests (local sshd, needs sudo)");
    ssh_step.dependOn(&ssh_tests.step);
}
