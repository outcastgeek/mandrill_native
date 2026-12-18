//! effect_server_identity-local Zig build: cross-target Rust Identity+ASGI+SQL staticlib archive
//! via `crates/mojo_effect_bundle`, compile-fail negative verification, and runnable Mojo runtime + ASGI tests.
const std = @import("std");
const native_build = @import("native_build");

/// Build generated link entries for the Rust `effect_server_identity_bridge` static archive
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
            .name = b.fmt("effect-server-identity-bridge-{s}", .{spec.name}),
            .package = "mojo-effect-bundle",
            .crate_name = "mojo_effect_bundle",
            .package_dir = "crates/mojo_effect_bundle",
            .no_default_features = true,
            .features = &.{ "asgi", "sql", "identity" },
            .cargo_args = &.{"--offline"},
        });
        links.append(b.allocator, .{ .target = spec.name, .file = backend.archive }) catch @panic("out of memory");
    }
    return links.toOwnedSlice(b.allocator) catch @panic("out of memory");
}

/// Register the Rust `effect_server_identity_bridge` step in root build.
pub fn addIdentityBackend(
    b: *std.Build,
    comptime mojo: type,
    comptime rust: type,
    optimize: std.lang.Optimize,
) void {
    const support_dir = b.root.joinString(b.allocator, "native_build") catch @panic("out of memory");
    const step = b.step("effect-identity-backend", "Build the Rust effect_server_identity_bridge static archive");
    const selected = b.option([]const u8, "identity-target", "Target name for effect-identity-backend (default: host)");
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
            .name = "effect-identity-backend",
            .package = "mojo-effect-bundle",
            .crate_name = "mojo_effect_bundle",
            .package_dir = "crates/mojo_effect_bundle",
            .no_default_features = true,
            .features = &.{ "asgi", "sql", "identity" },
            .cargo_args = &.{"--offline"},
        });
        const install = b.addInstallFile(
            backend.archive,
            b.fmt("{s}/libeffect_server_identity_bridge.a", .{spec.name}),
        );
        step.dependOn(&install.step);
    }
    if (!matched) {
        const fail = b.addFail(b.fmt("Unsupported identity-target: '{s}'", .{selected orelse "host"}));
        step.dependOn(&fail.step);
    }
}

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const rust = native_build.rust;
    const support_dir = b.dependency("native_build", .{}).path(".");
    const rust_ctx = rust.createWithSupport(b, b.graph.host, optimize, support_dir);

    // Unified workspace staticlib linking asgi + sql + identity with zero duplicate Rust `std` symbols
    // and exact shared `TypeId` across extensions & `SqlKernel`.
    const bundle = rust.addWorkspacePackage(rust_ctx, .{
        .name = "effect-identity-backend",
        .package = "mojo-effect-bundle",
        .crate_name = "mojo_effect_bundle",
        .package_dir = "crates/mojo_effect_bundle",
        .no_default_features = true,
        .features = &.{ "asgi", "sql", "identity" },
        .cargo_args = &.{"--offline"},
    });
    const install = b.addInstallFile(bundle.archive, "native/libeffect_server_identity_bridge.a");
    const step = b.step("effect-identity-backend", "Build the host target's Rust Identity+ASGI+SQL static archive");
    step.dependOn(&install.step);

    // Reuse the single canonical workspace staticlib bundle installed into `../../dist/lib/{debug,release}/`
    // and host-only comptime plugin installed into `../../dist/lib/` by root `build.zig`.
    const opt_dir = if (optimize == .debug) "debug" else "release";
    const dist_bundle_archive = b.graph.cwdRelativePath(
        absolutePath(b, b.fmt("../../dist/lib/{s}/libmojo_effect_bundle.a", .{opt_dir})),
    );
    const comptime_filename = rust.artifactFilename(b, b.graph.host.result, "mandrill_comptime_v1", .cdylib);
    const comptime_plugin = b.graph.cwdRelativePath(
        absolutePath(b, b.fmt("../../dist/lib/{s}", .{comptime_filename})),
    );

    addConsumerChecks(b, optimize, dist_bundle_archive, comptime_plugin) catch |err| @panic(@errorName(err));
}

fn addConsumerChecks(
    b: *std.Build,
    optimize: std.lang.Optimize,
    bundle_archive: std.Build.LazyPath,
    comptime_plugin: std.Build.LazyPath,
) !void {
    const sources = b.step("check-sources", "Compile positive effect_server_identity Mojo test sources to cached objects");
    const negatives = b.step("check-negative", "Verify compile-fail negative tests are rejected by Mojo 1.3");
    const unit_bins = b.step("build-unit-tests", "Build runnable Mojo effect_server_identity runtime + ASGI test binaries");

    const mojo_exe = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const mojo_threads = native_build.mojo.resolveMojoThreads(b, native_build.mojo.default_mojo_threads);
    const dist_mojo_dir = absolutePath(b, "../../dist/mojo");
    const effect_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc"));
    const asgi_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/asgi.mojoc"));
    const sql_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_sql.mojoc"));
    const id_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_server_identity.mojoc"));
    const plugin_libs = [_]std.Build.LazyPath{comptime_plugin};
    const os = b.graph.host.result.os.tag;
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";

    // Check `native.mojo` as part of `check-sources`
    {
        const native_cmd = b.addSystemCommand(&.{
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
            dist_mojo_dir,
        });
        native_build.mojo.addOptionalBuildFlags(b, native_cmd);
        native_build.mojo.addInterpreterLibs(native_cmd, &plugin_libs);
        native_cmd.setCwd(b.path("."));
        native_cmd.addFileInput(effect_mojoc);
        native_cmd.addFileInput(asgi_mojoc);
        native_cmd.addFileInput(sql_mojoc);
        native_cmd.addFileInput(id_mojoc);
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
                mojo_exe,
                path,
                &.{dist_mojo_dir},
                &.{},
                &.{ id_mojoc, effect_mojoc, asgi_mojoc, sql_mojoc },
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
            dist_mojo_dir,
        });
        native_build.mojo.addOptionalBuildFlags(b, command);
        native_build.mojo.addInterpreterLibs(command, &plugin_libs);
        command.setCwd(b.path("."));
        command.addFileInput(effect_mojoc);
        command.addFileInput(asgi_mojoc);
        command.addFileInput(sql_mojoc);
        command.addFileInput(id_mojoc);
        command.addFileArg(b.path(path));
        command.addArg("-o");
        const obj_stem = std.fs.path.stem(path);
        const obj = command.addOutputFileArg(b.fmt("{s}.o", .{obj_stem}));
        sources.dependOn(&command.step);

        if (std.mem.startsWith(u8, path, "tests/unit/test_")) {
            const bin_name = std.fs.path.stem(path);
            const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc" });
            native_build.mojo.addOptionalLinkFlags(b, cc);
            cc.addFileArg(obj);
            cc.addFileArg(bundle_archive);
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
    ) catch @panic("cannot resolve effect_server_identity build root");
    return b.pathResolve(&.{ root, path });
}
