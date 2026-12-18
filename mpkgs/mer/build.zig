//! Pure-Mojo `mer` local Zig build: positive compile checks (with `--interpreter-libs`
//! `mandrill_comptime` exact demand/SQL/Vite plugin), cached compile-fail negative
//! verification (`.neg.ok`), 0-Rust core unit test binaries, and full multi-crate
//! ASGI/SQL/Identity/OTel/Web integration test binaries linked against `libmojo_effect_bundle.a`.
const std = @import("std");
const native_build = @import("native_build");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const mojo = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const os = b.graph.host.result.os.tag;
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";
    const mojo_threads = native_build.mojo.resolveMojoThreads(b, native_build.mojo.default_mojo_threads);
    const dist_mojo_dir = absolutePath(b, "../../dist/mojo");

    const all_mojocs = [_]std.Build.LazyPath{
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc")),
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/asgi.mojoc")),
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_tracing.mojoc")),
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_otel.mojoc")),
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_sql.mojoc")),
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_html.mojoc")),
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_server_identity.mojoc")),
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_server_web.mojoc")),
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/mer.mojoc")),
    };

    // Consume the single canonical workspace staticlib (`libmojo_effect_bundle.a`) and host-only
    // comptime plugin (`libmandrill_comptime_v1.{dylib,so}`) installed into `../../dist/lib/` by root `build.zig`.
    const opt_dir = if (optimize == .debug) "debug" else "release";
    const runtime_bundle_archive = b.graph.cwdRelativePath(
        absolutePath(b, b.fmt("../../dist/lib/{s}/libmojo_effect_bundle.a", .{opt_dir})),
    );
    const comptime_filename = native_build.rust.artifactFilename(b, b.graph.host.result, "mandrill_comptime_v1", .cdylib);
    const comptime_plugin = b.graph.cwdRelativePath(
        absolutePath(b, b.fmt("../../dist/lib/{s}", .{comptime_filename})),
    );

    addChecks(
        b,
        mojo,
        mojo_opt,
        mojo_threads,
        os,
        dist_mojo_dir,
        &all_mojocs,
        runtime_bundle_archive,
        comptime_plugin,
    ) catch |err| @panic(@errorName(err));
}

fn isPureCoreTest(stem: []const u8) bool {
    const pure_stems = [_][]const u8{
        "test_mer_config",
    };
    for (pure_stems) |candidate| {
        if (std.mem.eql(u8, stem, candidate)) return true;
    }
    return false;
}

fn addChecks(
    b: *std.Build,
    mojo: []const u8,
    mojo_opt: []const u8,
    mojo_threads: []const u8,
    os: std.Target.Os.Tag,
    dist_mojo_dir: []const u8,
    all_mojocs: []const std.Build.LazyPath,
    runtime_bundle_archive: std.Build.LazyPath,
    comptime_plugin: std.Build.LazyPath,
) !void {
    const sources = b.step("check-sources", "Compile native.mojo and all positive mer Mojo test sources");
    const negatives = b.step("check-negative", "Verify all compile-fail negative tests are rejected by Mojo 1.3");
    const core_bins = b.step("build-core-tests", "Build 100% pure-Mojo core mer unit test binaries (0 Rust archives)");
    const unit_bins = b.step("build-unit-tests", "Build all mer unit & live ASGI integration test binaries");
    const plugin_libs = [_]std.Build.LazyPath{comptime_plugin};

    // Compile `native.mojo` as part of `check-sources`.
    {
        const native_cmd = b.addSystemCommand(&.{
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
        native_build.mojo.addOptionalBuildFlags(b, native_cmd);
        native_build.mojo.addInterpreterLibs(native_cmd, &plugin_libs);
        native_cmd.addArgs(&.{ "-I", dist_mojo_dir });
        native_cmd.setCwd(b.path("."));
        for (all_mojocs) |dep| {
            native_cmd.addFileInput(dep);
        }
        native_cmd.addFileArg(b.path("native.mojo"));
        native_cmd.addArg("-o");
        _ = native_cmd.addOutputFileArg("native.o");
        sources.dependOn(&native_cmd.step);
    }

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
                all_mojocs,
            );
            native_build.mojo.addInterpreterLibs(neg, &plugin_libs);
            negatives.dependOn(&neg.step);
            continue;
        }

        const stem = std.fs.path.stem(path);
        const is_unit_test = std.mem.startsWith(u8, path, "tests/unit/test_");
        const is_pure = isPureCoreTest(stem);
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
        native_build.mojo.addInterpreterLibs(command, &plugin_libs);
        command.addArgs(&.{ "-I", dist_mojo_dir });
        command.setCwd(b.path("."));
        for (all_mojocs) |dep| {
            command.addFileInput(dep);
        }
        command.addFileArg(b.path(path));
        command.addArg("-o");
        const obj = command.addOutputFileArg(b.fmt("{s}.o", .{stem}));
        sources.dependOn(&command.step);

        if (is_unit_test) {
            const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc" });
            native_build.mojo.addOptionalLinkFlags(b, cc);
            cc.setCwd(b.path("."));
            cc.addFileArg(obj);
            if (!is_pure) {
                cc.addFileArg(runtime_bundle_archive);
                native_build.mojo.addMojoRuntimeLinkFlagsEx(b, cc, os, &.{ "Security", "CoreFoundation" });
            } else {
                native_build.mojo.addMojoRuntimeLinkFlagsEx(b, cc, os, &.{});
            }
            cc.addArg("-o");
            const bin = cc.addOutputFileArg(stem);
            const install = b.addInstallBinFile(bin, stem);
            if (is_pure) {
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
    ) catch @panic("cannot resolve mer build root");
    return b.pathResolve(&.{ root, path });
}
