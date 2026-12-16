//! Pure-Mojo `effect_html` local Zig build: package precompilation, positive compile checks,
//! cached compile-fail negative verification, and runnable unit/live-ASGI test binaries.
const std = @import("std");
const native_build = @import("native_build");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const mojo = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const use_dist_package = b.option(
        bool,
        "use-dist-package",
        "Reuse precompiled ../../dist/mojo/effect_html.mojoc instead of double-precompiling locally",
    ) orelse false;
    const asgi_archive = b.option(
        []const u8,
        "asgi-archive",
        "Optional explicit path to libasgi_server.a for linking ASGI-integrated runtime tests",
    );
    const os = b.graph.host.result.os.tag;
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";
    const mojo_threads = native_build.mojo.resolveMojoThreads(b, "1");
    const dist_mojo_dir = absolutePath(b, "../../dist/mojo");
    const effect_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc"));
    const asgi_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/asgi.mojoc"));

    // -----------------------------------------------------------------------
    // 1. Precompile portable `effect_html.mojoc` against dist/mojo/{effect,asgi}.mojoc
    // -----------------------------------------------------------------------
    const pkg_step = b.step("package", "Precompile portable zig-out/mojo/effect_html.mojoc");
    const precompile = b.addSystemCommand(&.{
        mojo,
        "precompile",
        "-I",
        dist_mojo_dir,
    });
    precompile.setCwd(b.path("."));
    precompile.addDirectoryArg(b.path("effect_html"));
    native_build.mojo.trackMojoDir(b, precompile, "effect_html", .{});
    precompile.addFileInput(effect_mojoc);
    precompile.addFileInput(asgi_mojoc);
    precompile.addArg("-o");
    const local_pkg_file = precompile.addOutputFileArg("effect_html.mojoc");
    const install_pkg = b.addInstallFile(local_pkg_file, "mojo/effect_html.mojoc");
    pkg_step.dependOn(&install_pkg.step);

    const pkg_file: std.Build.LazyPath = if (use_dist_package)
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_html.mojoc"))
    else
        local_pkg_file;

    const pkg_inc_dir: ?std.Build.LazyPath = if (use_dist_package) null else blk: {
        const pkg_dir_wf = b.addWriteFiles();
        _ = pkg_dir_wf.addCopyFile(local_pkg_file, "effect_html.mojoc");
        break :blk pkg_dir_wf.getDirectory();
    };

    // Tracked ASGI Rust archive via shared workspace Cargo cache (never uncached Dir.accessAbsolute!).
    const asgi_archive_lp: std.Build.LazyPath = if (asgi_archive) |explicit|
        b.graph.cwdRelativePath(explicit)
    else blk: {
        const support_dir = b.dependency("native_build", .{}).path(".");
        const rust_ctx = native_build.rust.createWithSupport(b, b.graph.host, optimize, support_dir);
        const asgi_lib = native_build.rust.addLibrary(rust_ctx, .{
            .name = "asgi-server-backend",
            .project_dir = "../asgi/rust",
            .crate_name = "asgi_server",
            .cargo_args = &.{"--offline"},
        });
        break :blk asgi_lib.archive;
    };

    // -----------------------------------------------------------------------
    // 2. Positive sources, cached compile-fail negatives & runnable unit test binaries
    // -----------------------------------------------------------------------
    addChecks(
        b,
        mojo,
        mojo_opt,
        mojo_threads,
        os,
        dist_mojo_dir,
        effect_mojoc,
        asgi_mojoc,
        pkg_file,
        pkg_inc_dir,
        asgi_archive_lp,
    ) catch |err| @panic(@errorName(err));
}

fn addChecks(
    b: *std.Build,
    mojo: []const u8,
    mojo_opt: []const u8,
    mojo_threads: []const u8,
    os: std.Target.Os.Tag,
    dist_mojo_dir: []const u8,
    effect_mojoc: std.Build.LazyPath,
    asgi_mojoc: std.Build.LazyPath,
    pkg_file: std.Build.LazyPath,
    pkg_inc_dir: ?std.Build.LazyPath,
    asgi_archive_lp: std.Build.LazyPath,
) !void {
    const sources = b.step("check-sources", "Compile positive effect_html test sources to cached objects");
    const negatives = b.step("check-negative", "Verify compile-fail negative tests are rejected by Mojo 1.3");
    const unit_bins = b.step("build-unit-tests", "Build runnable Mojo effect_html unit & live ASGI test binaries");
    const core_bins = b.step("build-core-tests", "Build 100% pure-Mojo core effect_html unit test binaries (0 Rust archives)");

    const directory = b.root.openDir(b.graph.io, "tests", .{ .iterate = true }) catch return;
    defer directory.close(b.graph.io);
    b.dependOnDirectoryContents(b.path("tests"));

    var walker = try directory.walk(b.allocator);
    defer walker.deinit();
    while (try walker.next(b.graph.io)) |entry| {
        if (entry.kind == .directory) {
            b.dependOnDirectoryContents(b.path(b.fmt("tests/{s}", .{entry.path})));
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".mojo")) continue;
        const path = b.fmt("tests/{s}", .{entry.path});

        if (std.mem.indexOf(u8, path, "/negative/") != null) {
            const lazy_incs: []const std.Build.LazyPath = if (pkg_inc_dir) |inc| &.{inc} else &.{};
            const neg = native_build.mojo.addNegativeCompileTest(
                b,
                mojo,
                path,
                &.{dist_mojo_dir},
                lazy_incs,
                &.{ pkg_file, effect_mojoc, asgi_mojoc },
            );
            negatives.dependOn(&neg.step);
            continue;
        }

        const command = b.addSystemCommand(&.{
            mojo,
            "build",
            "--target-accelerator",
            "none",
            "--num-threads",
            mojo_threads,
            mojo_opt,
            "--emit",
            "object",
        });
        if (pkg_inc_dir) |inc| {
            command.addArg("-I");
            command.addDirectoryArg(inc);
        }
        command.addArgs(&.{ "-I", dist_mojo_dir });
        command.setCwd(b.path("."));
        command.addFileInput(pkg_file);
        command.addFileInput(effect_mojoc);
        command.addFileInput(asgi_mojoc);
        command.addFileArg(b.path(path));
        command.addArg("-o");
        const stem = std.fs.path.stem(path);
        const obj = command.addOutputFileArg(b.fmt("{s}.o", .{stem}));
        sources.dependOn(&command.step);

        if (std.mem.startsWith(u8, path, "tests/unit/test_")) {
            const is_pure_core = std.mem.eql(u8, stem, "test_effect_html_core") or std.mem.eql(u8, stem, "test_effect_html_dsl");
            const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc" });
            cc.setCwd(b.path("."));
            cc.addFileArg(obj);
            if (!is_pure_core) {
                cc.addFileArg(asgi_archive_lp);
            }
            native_build.mojo.addMojoRuntimeLinkFlagsEx(b, cc, os, &.{});
            cc.addArg("-o");
            const bin = cc.addOutputFileArg(stem);
            const install = b.addInstallBinFile(bin, stem);
            if (is_pure_core) {
                core_bins.dependOn(&install.step);
            }
            unit_bins.dependOn(&install.step);
        }
    }
}

fn absolutePath(b: *std.Build, path: []const u8) []const u8 {
    const root = std.Io.Dir.cwd().realPathFileAlloc(
        b.graph.io,
        b.root.joinString(b.allocator, "") catch @panic("OOM"),
        b.allocator,
    ) catch @panic("cannot resolve effect_html build root");
    return b.pathResolve(&.{ root, path });
}
