//! Pure-Mojo `effect_html` local Zig build: positive compile checks,
//! cached compile-fail negative verification, and runnable unit/live-ASGI test binaries.
const std = @import("std");
const native_build = @import("native_build");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const mojo = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const asgi_archive = b.option(
        []const u8,
        "asgi-archive",
        "Optional explicit path to ASGI static archive for linking ASGI-integrated runtime tests",
    );
    const os = b.graph.host.result.os.tag;
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";
    const mojo_threads = native_build.mojo.resolveMojoThreads(b, native_build.mojo.default_mojo_threads);
    const dist_mojo_dir = absolutePath(b, "../../dist/mojo");
    const effect_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc"));
    const asgi_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/asgi.mojoc"));
    const pkg_file = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_html.mojoc"));

    // Reuse the single canonical workspace staticlib bundle installed into `../../dist/lib/{debug,release}/`
    // unless an explicit `-Dasgi-archive=...` path is supplied.
    const opt_dir = if (optimize == .debug) "debug" else "release";
    const asgi_archive_lp: std.Build.LazyPath = if (asgi_archive) |explicit|
        b.graph.cwdRelativePath(explicit)
    else
        b.graph.cwdRelativePath(
            absolutePath(b, b.fmt("../../dist/lib/{s}/libmojo_effect_bundle.a", .{opt_dir})),
        );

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
            const neg = native_build.mojo.addNegativeCompileTest(
                b,
                mojo,
                path,
                &.{dist_mojo_dir},
                &.{},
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
        native_build.mojo.addOptionalBuildFlags(b, command);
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
            native_build.mojo.addOptionalLinkFlags(b, cc);
            cc.setCwd(b.path("."));
            cc.addFileArg(obj);
            if (!is_pure_core) {
                cc.addFileArg(asgi_archive_lp);
                native_build.mojo.addMojoRuntimeLinkFlagsEx(b, cc, os, &.{ "Security", "CoreFoundation" });
            } else {
                native_build.mojo.addMojoRuntimeLinkFlagsEx(b, cc, os, &.{});
            }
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
