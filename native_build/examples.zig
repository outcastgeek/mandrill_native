//! Unified workspace example targets (`mer-hello`, `mer-cms`, `cafe`) wired directly into
//! the root `build.zig` DAG so ALL 9 `.mojoc` packages, the host-only `mandrill_comptime`
//! compiler plugin (`--interpreter-libs`), workspace `mojo_effect_bundle` staticlibs, and
//! Vite assets participate in ONE single `.zig-cache` with true incremental invalidation
//! (zero Zig production codegen, zero stale reads, zero duplicate builds).
const std = @import("std");
const mojo = @import("mojo.zig");
const rust = @import("rust.zig");
const vite_assets = @import("vite_assets.zig");

const example_ignore_dirs: []const []const u8 = &.{
    ".zig-cache",
    "zig-out",
    ".pixi",
    "tests",
    "client",
    "public",
    "node_modules",
    ".git",
    "target",
};

pub fn configure(
    b: *std.Build,
    optimize: std.lang.Optimize,
    pkgs: []const std.Build.LazyPath,
    comptime_plugin: rust.Library,
    mer_bundle: rust.Library,
) void {
    const mojo_exe = mojo.sharedStringOption(b, "mojo", "Mojo compiler executable") orelse "mojo";
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";
    const mojo_threads = mojo.resolveMojoThreads(b, mojo.default_mojo_threads);
    const os = b.graph.host.result.os.tag;

    configureMerHello(b, mojo_exe, mojo_opt, mojo_threads, os, pkgs, comptime_plugin, mer_bundle);
    configureMerCms(b, mojo_exe, mojo_opt, mojo_threads, os, pkgs, comptime_plugin, mer_bundle);
    configureCafe(b, optimize, mojo_exe, mojo_opt, mojo_threads, os, pkgs, comptime_plugin);
}

fn configureMerHello(
    b: *std.Build,
    mojo_exe: []const u8,
    mojo_opt: []const u8,
    mojo_threads: []const u8,
    os: std.Target.Os.Tag,
    pkgs: []const std.Build.LazyPath,
    comptime_plugin: rust.Library,
    mer_bundle: rust.Library,
) void {
    const plugin_libs = [_]std.Build.LazyPath{comptime_plugin.archive};
    const mojo_cmd = b.addSystemCommand(&.{
        mojo_exe,
        "build",
        "--target-accelerator",
        "none",
        "--num-threads",
        mojo_threads,
        mojo_opt,
        "--emit",
        "object",
    });
    mojo_cmd.setCwd(b.path("examples/mer_hello"));
    mojo.addOptionalBuildFlags(b, mojo_cmd);
    mojo.addInterpreterLibs(mojo_cmd, &plugin_libs);
    for (pkgs) |pkg| {
        mojo.addPackageImport(mojo_cmd, pkg);
    }
    mojo_cmd.addFileArg(b.path("examples/mer_hello/main.mojo"));
    mojo_cmd.addArg("-o");
    const app_obj = mojo_cmd.addOutputFileArg("mer_hello.o");

    const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc" });
    mojo.addOptionalLinkFlags(b, cc);
    cc.addFileArg(app_obj);
    cc.addFileArg(mer_bundle.archive);
    mojo.addMojoRuntimeLinkFlagsEx(b, cc, os, &.{ "Security", "CoreFoundation" });
    cc.addArg("-o");
    const bin = cc.addOutputFileArg("mer_hello");
    const install = b.addInstallBinFile(bin, "mer_hello");

    const build_step = b.step("mer-hello", "Build examples/mer_hello incrementally using the shared root DAG");
    build_step.dependOn(&install.step);

    const check_step = b.step("mer-hello-check", "Compile-check examples/mer_hello incrementally without linking");
    check_step.dependOn(&mojo_cmd.step);
}

fn configureMerCms(
    b: *std.Build,
    mojo_exe: []const u8,
    mojo_opt: []const u8,
    mojo_threads: []const u8,
    os: std.Target.Os.Tag,
    pkgs: []const std.Build.LazyPath,
    comptime_plugin: rust.Library,
    mer_bundle: rust.Library,
) void {
    const plugin_libs = [_]std.Build.LazyPath{comptime_plugin.archive};
    const vite = vite_assets.addCachedViteBuild(b, .{
        .client_dir = "examples/mer_traversal_cms/client",
        .manifest_rel = "examples/mer_traversal_cms/public/static/manifest.json",
        .stamp_name = "mer-cms-vite-assets.ok",
    });
    const assets_step = b.step("mer-cms-assets", "Incrementally build Wiki/CMS Vite static assets");
    assets_step.dependOn(&vite.run.step);

    const mojo_cmd = b.addSystemCommand(&.{
        mojo_exe,
        "build",
        "--target-accelerator",
        "none",
        "--num-threads",
        mojo_threads,
        mojo_opt,
        "--emit",
        "object",
    });
    mojo_cmd.setCwd(b.path("examples/mer_traversal_cms"));
    mojo.addOptionalBuildFlags(b, mojo_cmd);
    mojo.addInterpreterLibs(mojo_cmd, &plugin_libs);
    mojo_cmd.addFileInput(vite.stamp);
    mojo_cmd.addFileInput(b.path("examples/mer_traversal_cms/public/static/manifest.json"));
    for (pkgs) |pkg| {
        mojo.addPackageImport(mojo_cmd, pkg);
    }
    mojo_cmd.addArg("-I");
    mojo_cmd.addDirectoryArg(b.path("examples/mer_traversal_cms"));
    mojo.trackMojoDir(b, mojo_cmd, "examples/mer_traversal_cms", .{
        .ignore_dirs = example_ignore_dirs,
        .track_root_dir = true,
    });
    mojo_cmd.addFileArg(b.path("examples/mer_traversal_cms/main.mojo"));
    mojo_cmd.addArg("-o");
    const app_obj = mojo_cmd.addOutputFileArg("mer_traversal_cms.o");

    const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc" });
    mojo.addOptionalLinkFlags(b, cc);
    cc.addFileArg(app_obj);
    cc.addFileArg(mer_bundle.archive);
    mojo.addMojoRuntimeLinkFlagsEx(b, cc, os, &.{ "Security", "CoreFoundation" });
    cc.addArg("-o");
    const bin = cc.addOutputFileArg("mer_traversal_cms");
    const install = b.addInstallBinFile(bin, "mer_traversal_cms");

    const build_step = b.step("mer-cms", "Build examples/mer_traversal_cms incrementally using the shared root DAG");
    build_step.dependOn(&install.step);

    const check_step = b.step("mer-cms-check", "Compile-check examples/mer_traversal_cms incrementally without linking");
    check_step.dependOn(&mojo_cmd.step);
}

fn configureCafe(
    b: *std.Build,
    optimize: std.lang.Optimize,
    mojo_exe: []const u8,
    mojo_opt: []const u8,
    mojo_threads: []const u8,
    os: std.Target.Os.Tag,
    pkgs: []const std.Build.LazyPath,
    comptime_plugin: rust.Library,
) void {
    const plugin_libs = [_]std.Build.LazyPath{comptime_plugin.archive};
    const vite = vite_assets.addCachedViteBuild(b, .{
        .client_dir = "examples/full_stack_cafe/client",
        .manifest_rel = "examples/full_stack_cafe/public/static/manifest.json",
        .stamp_name = "cafe-vite-assets.ok",
    });
    const assets_step = b.step("cafe-assets", "Incrementally build Cafe Vite static assets");
    assets_step.dependOn(&vite.run.step);

    const rust_ctx = rust.createWithSupport(b, b.graph.host, optimize, b.path("native_build"));
    const cafe_bundle = rust.addWorkspacePackage(rust_ctx, .{
        .name = "mojo-effect-bundle-cafe",
        .package = "mojo-effect-bundle",
        .crate_name = "mojo_effect_bundle",
        .package_dir = "crates/mojo_effect_bundle",
        .no_default_features = true,
        .features = &.{"full-with-allocator"},
        .cargo_args = &.{"--offline"},
    });

    const mojo_cmd = b.addSystemCommand(&.{
        mojo_exe,
        "build",
        "--target-accelerator",
        "none",
        "--num-threads",
        mojo_threads,
        mojo_opt,
        "--emit",
        "object",
    });
    mojo_cmd.setCwd(b.path("examples/full_stack_cafe"));
    mojo.addOptionalBuildFlags(b, mojo_cmd);
    mojo.addInterpreterLibs(mojo_cmd, &plugin_libs);
    mojo_cmd.addFileInput(vite.stamp);
    mojo_cmd.addFileInput(b.path("examples/full_stack_cafe/public/static/manifest.json"));
    for (pkgs) |pkg| {
        mojo.addPackageImport(mojo_cmd, pkg);
    }
    mojo_cmd.addArg("-I");
    mojo_cmd.addDirectoryArg(b.path("examples"));
    mojo.trackMojoDir(b, mojo_cmd, "examples/full_stack_cafe", .{
        .ignore_dirs = example_ignore_dirs,
        .track_root_dir = true,
    });
    mojo_cmd.addFileArg(b.path("examples/full_stack_cafe/main.mojo"));
    mojo_cmd.addArg("-o");
    const app_obj = mojo_cmd.addOutputFileArg("full_stack_cafe.o");

    const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc" });
    mojo.addOptionalLinkFlags(b, cc);
    cc.addFileArg(app_obj);
    cc.addFileArg(cafe_bundle.archive);
    mojo.addMojoRuntimeLinkFlagsEx(b, cc, os, &.{ "Security", "CoreFoundation" });
    cc.addArg("-o");
    const bin = cc.addOutputFileArg("full_stack_cafe");
    const install = b.addInstallBinFile(bin, "full_stack_cafe");

    const build_step = b.step("cafe", "Build examples/full_stack_cafe incrementally using the shared root DAG");
    build_step.dependOn(&install.step);

    const check_step = b.step("cafe-check", "Compile-check examples/full_stack_cafe incrementally without linking");
    check_step.dependOn(&mojo_cmd.step);
}
