//! `mpkgs/effect_otel` Zig build: standalone Rust `effect_otel_bridge` archive (zero HTTP/ASGI)
//! and ASGI+OTel+Tracing staticlib archive via `crates/mojo_effect_bundle`, portable
//! `effect_otel.mojoc` precompilation, and cached Mojo positive/negative/runtime/ASGI checks.
const std = @import("std");
const native_build = @import("native_build");

/// Build generated link entries for the standalone Rust `effect_otel_bridge` static archive
/// across Rust-supported targets matching `target_filter` (excluding maccatalyst).
pub fn backendLinks(
    b: *std.Build,
    comptime mojo: type,
    comptime rust: type,
    optimize: std.lang.Optimize,
    target_filter: []const u8,
) []const mojo.GeneratedLink {
    const support_dir = b.root.joinString(b.allocator, "native_build") catch @panic("out of memory");
    const host = b.graph.host;
    var links: std.ArrayList(mojo.GeneratedLink) = .empty;
    for (mojo.default_targets) |spec| {
        if (!mojo.matchesTarget(target_filter, spec)) continue;
        const query = std.Target.Query.parse(.{ .arch_os_abi = spec.zig_triple }) catch
            std.debug.panic("Invalid Zig target: {s}", .{spec.zig_triple});
        const resolved = b.resolveTargetQuery(query);
        if (resolved.result.os.tag == .maccatalyst) continue;
        const is_host = host.result.os.tag == resolved.result.os.tag and
            host.result.cpu.arch == resolved.result.cpu.arch and
            host.result.abi == resolved.result.abi;
        const context = rust.createWithSupport(
            b,
            if (is_host) host else resolved,
            optimize,
            b.graph.cwdRelativePath(support_dir),
        );
        const backend = rust.addWorkspacePackage(context, .{
            .name = b.fmt("effect-otel-{s}", .{spec.name}),
            .package = "mojo-effect-bundle",
            .crate_name = "mojo_effect_bundle",
            .package_dir = "crates/mojo_effect_bundle",
            .no_default_features = true,
            .features = &.{ "tracing", "otel" },
            .cargo_args = &.{"--offline"},
        });
        links.append(b.allocator, .{ .target = spec.name, .file = backend.archive }) catch @panic("out of memory");
    }
    return links.toOwnedSlice(b.allocator) catch @panic("out of memory");
}

/// Register the standalone Rust `effect_otel_bridge` backend step in the root multi-package build.
pub fn addOtelBackend(
    b: *std.Build,
    comptime mojo: type,
    comptime rust: type,
    optimize: std.lang.Optimize,
) void {
    const support_dir = b.root.joinString(b.allocator, "native_build") catch @panic("out of memory");
    const step = b.step("effect-otel-backend", "Build the standalone Rust effect_otel_bridge static archive");
    const selected = b.option([]const u8, "otel-target", "Target name for effect-otel-backend (default: host)");
    var matched = false;
    const host = b.graph.host;
    for (mojo.default_targets) |spec| {
        const query = std.Target.Query.parse(.{ .arch_os_abi = spec.zig_triple }) catch
            std.debug.panic("Invalid Zig target: {s}", .{spec.zig_triple});
        const resolved = b.resolveTargetQuery(query);
        if (resolved.result.os.tag == .maccatalyst) continue;
        const is_host = host.result.os.tag == resolved.result.os.tag and
            host.result.cpu.arch == resolved.result.cpu.arch and
            host.result.abi == resolved.result.abi;
        if (selected) |name| {
            if (!std.mem.eql(u8, name, spec.name)) continue;
        } else if (!is_host) continue;
        matched = true;
        const context = rust.createWithSupport(
            b,
            if (is_host) host else resolved,
            optimize,
            b.graph.cwdRelativePath(support_dir),
        );
        const backend = rust.addWorkspacePackage(context, .{
            .name = "effect-otel-backend",
            .package = "mojo-effect-bundle",
            .crate_name = "mojo_effect_bundle",
            .package_dir = "crates/mojo_effect_bundle",
            .no_default_features = true,
            .features = &.{ "tracing", "otel" },
            .cargo_args = &.{"--offline"},
        });
        const install = b.addInstallFile(backend.archive, b.fmt("{s}/libeffect_otel_bridge.a", .{spec.name}));
        step.dependOn(&install.step);
    }
    if (!matched) {
        const fail = b.addFail(b.fmt("Unsupported otel-target: '{s}'", .{selected orelse "host"}));
        step.dependOn(&fail.step);
    }
}

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const mojo_exe = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";

    const support_dir = b.dependency("native_build", .{}).path(".");
    const rust_ctx = native_build.rust.createWithSupport(b, b.graph.host, optimize, support_dir);

    // 1. Standalone Rust static archive (tracing + otel — zero HTTP/ASGI/Tokio).
    const standalone = native_build.rust.addWorkspacePackage(rust_ctx, .{
        .name = "effect-otel-backend",
        .package = "mojo-effect-bundle",
        .crate_name = "mojo_effect_bundle",
        .package_dir = "crates/mojo_effect_bundle",
        .no_default_features = true,
        .features = &.{ "tracing", "otel" },
        .cargo_args = &.{"--offline"},
    });
    const install_rust = b.addInstallFile(standalone.archive, "native/libeffect_otel_bridge.a");
    const rust_step = b.step("effect-otel-backend", "Build the host target's standalone Rust effect_otel_bridge archive");
    rust_step.dependOn(&install_rust.step);

    // 2. Unified workspace ASGI + OTel + Tracing staticlib via `crates/mojo_effect_bundle`.
    const asgi_bundle = native_build.rust.addWorkspacePackage(rust_ctx, .{
        .name = "effect-otel-asgi-bundle",
        .package = "mojo-effect-bundle",
        .crate_name = "mojo_effect_bundle",
        .package_dir = "crates/mojo_effect_bundle",
        .no_default_features = true,
        .features = &.{ "asgi", "tracing", "otel", "otel-server" },
        .cargo_args = &.{"--offline"},
    });
    const bundle_step = b.step("effect-otel-asgi-bundle", "Build the deduplicated ASGI+OTel Rust staticlib bundle");
    const install_bundle = b.addInstallFile(asgi_bundle.archive, "native/libeffect_otel_asgi_bundle.a");
    bundle_step.dependOn(&install_bundle.step);

    // 3. Consume workspace `dist/mojo/*.mojoc` packages, canonical `libmojo_effect_bundle.a`,
    // and host-only comptime plugin installed into `../../dist/` by root `build.zig`.
    const opt_dir = if (optimize == .debug) "debug" else "release";
    const bundle_archive = b.graph.cwdRelativePath(
        absolutePath(b, b.fmt("../../dist/lib/{s}/libmojo_effect_bundle.a", .{opt_dir})),
    );
    const dist_dir = absolutePath(b, "../../dist/mojo");
    const effect_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc"));
    const tracing_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_tracing.mojoc"));
    const asgi_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/asgi.mojoc"));
    const otel_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_otel.mojoc"));
    const comptime_filename = native_build.rust.artifactFilename(b, b.graph.host.result, "mandrill_comptime_v1", .cdylib);
    const comptime_plugin = b.graph.cwdRelativePath(
        absolutePath(b, b.fmt("../../dist/lib/{s}", .{comptime_filename})),
    );

    // 4. Positive compile checks, compile-fail negative tests, and runnable unit/ASGI binaries.
    addConsumerChecks(
        b,
        mojo_exe,
        optimize,
        bundle_archive,
        bundle_archive,
        comptime_plugin,
        dist_dir,
        effect_mojoc,
        tracing_mojoc,
        asgi_mojoc,
        otel_mojoc,
    ) catch |err| @panic(@errorName(err));
}

fn addConsumerChecks(
    b: *std.Build,
    mojo_exe: []const u8,
    optimize: std.lang.Optimize,
    standalone_archive: std.Build.LazyPath,
    asgi_bundle_archive: std.Build.LazyPath,
    comptime_plugin: std.Build.LazyPath,
    dist_dir: []const u8,
    effect_mojoc: std.Build.LazyPath,
    tracing_mojoc: std.Build.LazyPath,
    asgi_mojoc: std.Build.LazyPath,
    otel_mojoc: std.Build.LazyPath,
) !void {
    const sources = b.step("check-sources", "Compile positive effect_otel Mojo test sources to cached objects");
    const negatives = b.step("check-negative", "Verify compile-fail negative tests are rejected by Mojo 1.3");
    const unit_bins = b.step("build-unit-tests", "Build runnable Mojo effect_otel standalone and ASGI test binaries");
    const plugin_libs = [_]std.Build.LazyPath{comptime_plugin};
    const os = b.graph.host.result.os.tag;
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";
    const mojo_threads = native_build.mojo.resolveMojoThreads(b, native_build.mojo.default_mojo_threads);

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
                mojo_exe,
                path,
                &.{dist_dir},
                &.{},
                &.{ effect_mojoc, tracing_mojoc, asgi_mojoc, otel_mojoc },
            );
            native_build.mojo.addInterpreterLibs(neg, &plugin_libs);
            negatives.dependOn(&neg.step);
            continue;
        }

        const command = b.addSystemCommand(&.{
            mojo_exe,
            "build",
            "--target-accelerator",
            "none",
            "--num-threads",
            mojo_threads,
            mojo_opt,
            "--emit",
            "object",
            "-I",
            dist_dir,
        });
        native_build.mojo.addOptionalBuildFlags(b, command);
        native_build.mojo.addInterpreterLibs(command, &plugin_libs);
        command.setCwd(b.path("."));
        command.addFileInput(effect_mojoc);
        command.addFileInput(tracing_mojoc);
        command.addFileInput(asgi_mojoc);
        command.addFileInput(otel_mojoc);
        command.addFileArg(b.path(path));
        command.addArg("-o");
        const obj_stem = std.fs.path.stem(path);
        const obj = command.addOutputFileArg(b.fmt("{s}.o", .{obj_stem}));
        sources.dependOn(&command.step);

        if (std.mem.startsWith(u8, path, "tests/unit/test_")) {
            const bin_name = std.fs.path.stem(path);
            const needs_asgi_bundle = std.mem.indexOf(u8, bin_name, "asgi") != null;
            const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc" });
            native_build.mojo.addOptionalLinkFlags(b, cc);
            cc.addFileArg(obj);
            cc.addFileArg(if (needs_asgi_bundle) asgi_bundle_archive else standalone_archive);
            native_build.mojo.addMojoRuntimeLinkFlagsEx(b, cc, os, &.{ "Security", "CoreFoundation" });
            cc.addArg("-o");
            const bin = cc.addOutputFileArg(bin_name);
            const install = b.addInstallBinFile(bin, bin_name);
            unit_bins.dependOn(&install.step);
        }
    }
}

fn absolutePath(b: *std.Build, path: []const u8) []const u8 {
    const root = std.Io.Dir.cwd().realPathFileAlloc(
        b.graph.io,
        b.root.joinString(b.allocator, "") catch @panic("OOM"),
        b.allocator,
    ) catch @panic("cannot resolve effect_otel build root");
    return b.pathResolve(&.{ root, path });
}
