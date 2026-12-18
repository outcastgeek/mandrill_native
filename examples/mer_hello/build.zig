//! Unified Zig build for the minimal single-file `@mpkgs/mer` Hello World (`examples/mer_hello/`).
//!
//! Imports all 9 precompiled `.mojoc` packages from `../../dist/mojo/`, passes the host-only
//! `mandrill_comptime` plugin via `--interpreter-libs`, and links the unified workspace
//! `libmojo_effect_bundle.a` staticlib.
const std = @import("std");
const native_build = @import("native_build");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const mojo = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const os = b.graph.host.result.os.tag;
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";
    const mojo_threads = native_build.mojo.resolveMojoThreads(b, native_build.mojo.default_mojo_threads);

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

    // 2. Compile `main.mojo` importing all 9 precompiled `.mojoc` packages.
    const dist_mojo_dir = absolutePath(b, "../../dist/mojo");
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
    });
    native_build.mojo.addOptionalBuildFlags(b, mojo_cmd);
    native_build.mojo.addInterpreterLibs(mojo_cmd, &plugin_libs);
    mojo_cmd.setCwd(b.path("."));
    for (dep_mojocs) |dep| {
        mojo_cmd.addFileInput(b.graph.cwdRelativePath(dep));
    }
    mojo_cmd.addFileArg(b.path("main.mojo"));
    mojo_cmd.addArg("-o");
    const app_obj = mojo_cmd.addOutputFileArg("mer_hello.o");

    // 3. Link `mer_hello.o` + unified workspace Rust staticlib into `zig-out/bin/mer_hello`.
    const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc" });
    native_build.mojo.addOptionalLinkFlags(b, cc);
    cc.addFileArg(app_obj);
    cc.addFileArg(bundle_archive);
    native_build.mojo.addMojoRuntimeLinkFlagsEx(b, cc, os, &.{ "Security", "CoreFoundation" });
    cc.addArg("-o");
    const bin = cc.addOutputFileArg("mer_hello");
    const install = b.addInstallBinFile(bin, "mer_hello");

    b.getInstallStep().dependOn(&install.step);

    const check_step = b.step("check", "Compile Mojo mer_hello object without linking");
    check_step.dependOn(&mojo_cmd.step);
}

fn absolutePath(b: *std.Build, path: []const u8) []const u8 {
    const root = std.Io.Dir.cwd().realPathFileAlloc(
        b.graph.io,
        b.root.joinString(b.allocator, "") catch @panic("OOM"),
        b.allocator,
    ) catch @panic("cannot resolve mer_hello build root");
    return b.pathResolve(&.{ root, path });
}
