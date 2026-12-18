//! ASGI-local Zig build: cross-target Rust Effect server archive via `crates/mojo_effect_bundle`,
//! optional executable-root `program-allocator` archive, and cached Mojo compile/runtime checks.
const std = @import("std");
const native_build = @import("native_build");

/// Build generated link entries for the Rust ASGI Effect server static archive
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
            .name = b.fmt("asgi-server-{s}", .{spec.name}),
            .package = "mojo-effect-bundle",
            .crate_name = "mojo_effect_bundle",
            .package_dir = "crates/mojo_effect_bundle",
            .no_default_features = true,
            .features = &.{"asgi"},
            .cargo_args = &.{"--offline"},
        });
        links.append(b.allocator, .{ .target = spec.name, .file = backend.archive }) catch @panic("out of memory");
    }
    return links.toOwnedSlice(b.allocator) catch @panic("out of memory");
}

/// Register the Rust ASGI Effect server backend step in the root multi-package build.
pub fn addAsgiBackend(
    b: *std.Build,
    comptime mojo: type,
    comptime rust: type,
    optimize: std.lang.Optimize,
) void {
    const support_dir = b.root.joinString(b.allocator, "native_build") catch @panic("out of memory");
    const step = b.step("asgi-server-backend", "Build the Rust ASGI Effect server static archive");
    const alloc_step = b.step("asgi-program-allocator", "Build the optional executable-only Rust ProgramAllocator archive");
    const selected = b.option([]const u8, "asgi-target", "Target name for asgi-server-backend (default: host)");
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
            .name = "asgi-server-backend",
            .package = "mojo-effect-bundle",
            .crate_name = "mojo_effect_bundle",
            .package_dir = "crates/mojo_effect_bundle",
            .no_default_features = true,
            .features = &.{"asgi"},
            .cargo_args = &.{"--offline"},
        });
        const install = b.addInstallFile(backend.archive, b.fmt("{s}/libasgi_server.a", .{spec.name}));
        step.dependOn(&install.step);

        const opt_alloc = rust.addWorkspacePackage(context, .{
            .name = "asgi-program-allocator",
            .package = "mojo-effect-bundle",
            .crate_name = "mojo_effect_bundle",
            .package_dir = "crates/mojo_effect_bundle",
            .no_default_features = true,
            .features = &.{"program-allocator"},
            .cargo_args = &.{"--offline"},
        });
        const install_alloc = b.addInstallFile(opt_alloc.archive, b.fmt("{s}/libmojo_program_allocator.a", .{spec.name}));
        alloc_step.dependOn(&install_alloc.step);
    }
    if (!matched) {
        const fail = b.addFail(b.fmt("Unsupported asgi-target: '{s}'", .{selected orelse "host"}));
        step.dependOn(&fail.step);
        alloc_step.dependOn(&fail.step);
    }
}

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const support_dir = b.dependency("native_build", .{}).path(".");
    const rust_ctx = native_build.rust.createWithSupport(b, b.graph.host, optimize, support_dir);

    const backend = native_build.rust.addWorkspacePackage(rust_ctx, .{
        .name = "asgi-server-backend",
        .package = "mojo-effect-bundle",
        .crate_name = "mojo_effect_bundle",
        .package_dir = "crates/mojo_effect_bundle",
        .no_default_features = true,
        .features = &.{"asgi"},
        .cargo_args = &.{"--offline"},
    });
    const install = b.addInstallFile(backend.archive, "native/libasgi_server.a");
    const step = b.step("asgi-server-backend", "Build the host target's Rust ASGI Effect server archive");
    step.dependOn(&install.step);

    const opt_alloc = native_build.rust.addWorkspacePackage(rust_ctx, .{
        .name = "asgi-program-allocator",
        .package = "mojo-effect-bundle",
        .crate_name = "mojo_effect_bundle",
        .package_dir = "crates/mojo_effect_bundle",
        .no_default_features = true,
        .features = &.{"program-allocator"},
        .cargo_args = &.{"--offline"},
    });
    const install_alloc = b.addInstallFile(opt_alloc.archive, "native/libmojo_program_allocator.a");
    const alloc_step = b.step("asgi-program-allocator", "Build the optional executable-only Rust ProgramAllocator archive");
    alloc_step.dependOn(&install_alloc.step);

    // Reuse the single canonical workspace staticlib bundle installed into `../../dist/lib/{debug,release}/`
    // and host-only comptime plugin installed into `../../dist/lib/` by root `build.zig`.
    const opt_dir = if (optimize == .debug) "debug" else "release";
    const bundle_archive = b.graph.cwdRelativePath(
        absolutePath(b, b.fmt("../../dist/lib/{s}/libmojo_effect_bundle.a", .{opt_dir})),
    );
    const comptime_filename = native_build.rust.artifactFilename(b, b.graph.host.result, "mandrill_comptime_v1", .cdylib);
    const comptime_plugin = b.graph.cwdRelativePath(
        absolutePath(b, b.fmt("../../dist/lib/{s}", .{comptime_filename})),
    );

    addConsumerChecks(b, optimize, bundle_archive, comptime_plugin) catch |err| @panic(@errorName(err));
}

fn addConsumerChecks(
    b: *std.Build,
    optimize: std.lang.Optimize,
    server_archive: std.Build.LazyPath,
    comptime_plugin: std.Build.LazyPath,
) !void {
    const sources = b.step("check-sources", "Compile positive ASGI test sources to cached objects");
    const examples = b.step("check-examples", "Compile ASGI example sources to cached objects");
    const negatives = b.step("check-negative", "Verify compile-fail negative tests are rejected by Mojo 1.3");
    const unit_bins = b.step("build-unit-tests", "Build runnable Mojo ASGI unit/policy/with_host test binaries");
    const gateway_bin = b.step("build-gateway", "Build runnable 512 MB ASGI gateway example binary");
    const mojo_exe = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const test_threads = native_build.mojo.resolveMojoThreads(b, native_build.mojo.default_mojo_threads);
    const gateway_threads = native_build.mojo.resolveMojoThreads(b, native_build.mojo.default_mojo_threads);
    const package_dir = absolutePath(b, "../../dist/mojo");
    const effect_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc"));
    const asgi_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/asgi.mojoc"));
    const plugin_libs = [_]std.Build.LazyPath{comptime_plugin};
    const os = b.graph.host.result.os.tag;
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";
    const gateway_mode_name = if (optimize == .debug) "gateway-debug" else "gateway-release";

    for ([_][]const u8{ "tests", "examples" }) |root| {
        const directory = b.root.openDir(b.graph.io, root, .{ .iterate = true }) catch continue;
        defer directory.close(b.graph.io);
        b.dependOnDirectoryContents(b.path(root));
        var walker = try directory.walk(b.allocator);
        defer walker.deinit();
        while (try walker.next(b.graph.io)) |entry| {
            if (entry.kind == .directory) {
                b.dependOnDirectoryContents(b.path(b.fmt("{s}/{s}", .{ root, entry.path })));
                continue;
            }
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".mojo")) continue;
            const path = b.fmt("{s}/{s}", .{ root, entry.path });
            // Sibling modules inside `examples/gateway/` are compiled as part of `examples/gateway/main.mojo`.
            if (std.mem.startsWith(u8, path, "examples/gateway/") and !std.mem.eql(u8, path, "examples/gateway/main.mojo")) {
                continue;
            }
            if (std.mem.indexOf(u8, path, "/negative/") != null) {
                const neg = native_build.mojo.addNegativeCompileTest(
                    b,
                    mojo_exe,
                    path,
                    &.{package_dir},
                    &.{},
                    &.{ asgi_mojoc, effect_mojoc },
                );
                native_build.mojo.addInterpreterLibs(neg, &plugin_libs);
                negatives.dependOn(&neg.step);
                continue;
            }
            const is_gateway_entry = std.mem.eql(u8, path, "examples/gateway/main.mojo") or std.mem.eql(u8, path, "examples/gateway.mojo");
            const command = b.addSystemCommand(&.{
                mojo_exe,
                "build",
                "--target-accelerator",
                "none",
                "--num-threads",
                if (is_gateway_entry) gateway_threads else test_threads,
                mojo_opt,
                "--emit",
                "object",
                "-I",
                package_dir,
            });
            native_build.mojo.addOptionalBuildFlags(b, command);
            native_build.mojo.addInterpreterLibs(command, &plugin_libs);
            if (std.mem.startsWith(u8, path, "examples/gateway/")) {
                command.addArgs(&.{ "-I", "examples" });
                native_build.mojo.trackMojoDir(b, command, "examples/gateway", .{ .track_root_dir = true });
            }
            command.setCwd(b.path("."));
            command.addFileInput(effect_mojoc);
            command.addFileInput(asgi_mojoc);
            command.addFileArg(b.path(path));
            command.addArg("-o");
            const obj_stem = if (is_gateway_entry) gateway_mode_name else std.fs.path.stem(path);
            const obj = command.addOutputFileArg(b.fmt("{s}.o", .{obj_stem}));
            const step = if (std.mem.startsWith(u8, path, "examples/")) examples else sources;
            step.dependOn(&command.step);

            if (std.mem.startsWith(u8, path, "tests/unit/test_") or is_gateway_entry) {
                const bin_name = if (is_gateway_entry) "gateway" else std.fs.path.stem(path);
                const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc" });
                native_build.mojo.addOptionalLinkFlags(b, cc);
                cc.addFileArg(obj);
                cc.addFileArg(server_archive);
                native_build.mojo.addMojoRuntimeLinkFlagsEx(b, cc, os, &.{ "Security", "CoreFoundation" });
                cc.addArg("-o");
                const bin = cc.addOutputFileArg(if (is_gateway_entry) gateway_mode_name else bin_name);
                const install = b.addInstallBinFile(bin, bin_name);
                if (is_gateway_entry) {
                    const install_mode = b.addInstallBinFile(bin, gateway_mode_name);
                    gateway_bin.dependOn(&install.step);
                    gateway_bin.dependOn(&install_mode.step);
                } else {
                    unit_bins.dependOn(&install.step);
                }
            }
        }
    }
}

fn absolutePath(b: *std.Build, path: []const u8) []const u8 {
    const root = std.Io.Dir.cwd().realPathFileAlloc(
        b.graph.io,
        b.root.joinString(b.allocator, "") catch @panic("OOM"),
        b.allocator,
    ) catch @panic("cannot resolve ASGI build root");
    return b.pathResolve(&.{ root, path });
}
