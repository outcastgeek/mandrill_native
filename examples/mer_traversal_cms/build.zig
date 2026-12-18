//! Unified Zig build for the SQL-Persisted Hybrid Traversal CMS (`examples/mer_traversal_cms/`).
//!
//! Orchestrates Vite `@ui-sdk/web` builds (`zig build assets`), passes the host-only
//! `mandrill_comptime` plugin via `--interpreter-libs` (for pure-Mojo comptime Vite embedding,
//! Turso SQL verification, and exact Rust demand validation), imports all 9 precompiled `.mojoc`
//! packages from `../../dist/mojo/`, tracks `cms/*.mojo`, and links the unified workspace
//! `libmojo_effect_bundle.a` staticlib.
const std = @import("std");
const native_build = @import("native_build");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const mojo = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const os = b.graph.host.result.os.tag;
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";
    const mojo_threads = native_build.mojo.resolveMojoThreads(b, native_build.mojo.default_mojo_threads);

    // 0. Zig-cached Vite build step (`zig build assets`): skips `bun install && bun run build`
    //    when `client/package.json`, lockfiles, `vite.config.*`, and `client/{assets,src}/**` are unchanged.
    const vite = native_build.vite_assets.addCachedViteBuild(b, .{});
    const assets_step = b.step("assets", "Incrementally build Vite CSS/JS static assets into public/static/");
    assets_step.dependOn(&vite.run.step);

    // 1. Reuse the unified workspace staticlib (`libmojo_effect_bundle.a`) and host-only
    //    comptime plugin (`libmandrill_comptime_v1.{dylib,so}`) installed into `../../dist/lib/` by root `build.zig`.
    const opt_dir = if (optimize == .debug) "debug" else "release";
    const bundle_archive = b.graph.cwdRelativePath(
        absolutePath(b, b.fmt("../../dist/lib/{s}/libmojo_effect_bundle.a", .{opt_dir})),
    );
    const comptime_filename = native_build.rust.artifactFilename(b, b.graph.host.result, "mandrill_comptime_v1", .cdylib);
    const comptime_plugin = b.graph.cwdRelativePath(
        absolutePath(b, b.fmt("../../dist/lib/{s}", .{comptime_filename})),
    );
    const plugin_libs = [_]std.Build.LazyPath{comptime_plugin};

    // 2. Compile `main.mojo` + `cms/*.mojo` importing all 9 precompiled `.mojoc` packages.
    const dist_mojo_dir = absolutePath(b, "../../dist/mojo");
    const app_root_dir = absolutePath(b, ".");
    const dep_mojocs = [_][]const u8{
        absolutePath(b, "../../dist/mojo/effect.mojoc"),
        absolutePath(b, "../../dist/mojo/asgi.mojoc"),
        absolutePath(b, "../../dist/mojo/effect_tracing.mojoc"),
        absolutePath(b, "../../dist/mojo/effect_otel.mojoc"),
        absolutePath(b, "../../dist/mojo/effect_sql.mojoc"),
        absolutePath(b, "../../dist/mojo/effect_server_identity.mojoc"),
        absolutePath(b, "../../dist/mojo/effect_html.mojoc"),
        absolutePath(b, "../../dist/mojo/effect_server_web.mojoc"),
        absolutePath(b, "../../dist/mojo/mer.mojoc"),
    };

    const mojo_cmd = b.addSystemCommand(&.{
        mojo,
        "build",
        "--target-accelerator",
        "none",
        "--num-threads",
        mojo_threads,
        mojo_opt,
        "--emit",
        "object",
        "-I",
        dist_mojo_dir,
        "-I",
        app_root_dir,
    });
    native_build.mojo.addOptionalBuildFlags(b, mojo_cmd);
    native_build.mojo.addInterpreterLibs(mojo_cmd, &plugin_libs);
    mojo_cmd.setCwd(b.path("."));
    mojo_cmd.addFileInput(vite.stamp);
    mojo_cmd.addFileInput(b.path("public/static/manifest.json"));
    for (dep_mojocs) |dep| {
        mojo_cmd.addFileInput(b.graph.cwdRelativePath(dep));
    }
    native_build.mojo.trackMojoDir(b, mojo_cmd, ".", .{
        .ignore_dirs = &.{
            ".zig-cache",
            "zig-out",
            ".pixi",
            "tests",
            "client",
            "public",
            "node_modules",
            ".git",
            "target",
        },
        .track_root_dir = true,
    });
    mojo_cmd.addFileArg(b.path("main.mojo"));
    mojo_cmd.addArg("-o");
    const app_obj = mojo_cmd.addOutputFileArg("mer_traversal_cms.o");

    // 3. Link `mer_traversal_cms.o` + unified workspace Rust staticlib.
    const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc" });
    native_build.mojo.addOptionalLinkFlags(b, cc);
    cc.addFileArg(app_obj);
    cc.addFileArg(bundle_archive);
    native_build.mojo.addMojoRuntimeLinkFlagsEx(b, cc, os, &.{ "Security", "CoreFoundation" });
    cc.addArg("-o");
    const bin = cc.addOutputFileArg("mer_traversal_cms");
    const install = b.addInstallBinFile(bin, "mer_traversal_cms");

    b.getInstallStep().dependOn(&install.step);

    const check_step = b.step("check", "Compile Mojo mer_traversal_cms object without linking");
    check_step.dependOn(&mojo_cmd.step);
}

fn absolutePath(b: *std.Build, path: []const u8) []const u8 {
    const root = std.Io.Dir.cwd().realPathFileAlloc(
        b.graph.io,
        b.root.joinString(b.allocator, "") catch @panic("OOM"),
        b.allocator,
    ) catch @panic("cannot resolve mer_traversal_cms build root");
    return b.pathResolve(&.{ root, path });
}
