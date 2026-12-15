//! `mpkgs/effect_tracing` Zig build: cross-target Rust `effect_tracing_bridge` archive,
//! portable `effect_tracing.mojoc` precompilation, and cached Mojo positive/negative/runtime checks.
const std = @import("std");
const native_build = @import("native_build");

/// Build generated link entries for the Rust `effect_tracing_bridge` static archive
/// across Rust-supported targets matching `target_filter` (excluding maccatalyst).
pub fn backendLinks(
    b: *std.Build,
    comptime mojo: type,
    comptime rust: type,
    optimize: std.lang.Optimize,
    target_filter: []const u8,
) []const mojo.GeneratedLink {
    const src_dir = std.fs.path.dirname(@src().file) orelse @panic("Missing effect_tracing source directory");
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
        const backend = rust.addLibrary(context, .{
            .name = b.fmt("effect-tracing-{s}", .{spec.name}),
            .project_dir = ".",
            .manifest_name = b.pathJoin(&.{ src_dir, "rust/Cargo.toml" }),
            .crate_name = "effect_tracing_bridge",
            .cargo_args = &.{"--offline"},
        });
        links.append(b.allocator, .{ .target = spec.name, .file = backend.archive }) catch @panic("out of memory");
    }
    return links.toOwnedSlice(b.allocator) catch @panic("out of memory");
}

/// Register the Rust `effect_tracing_bridge` backend step in the root multi-package build.
pub fn addTracingBackend(
    b: *std.Build,
    comptime mojo: type,
    comptime rust: type,
    optimize: std.lang.Optimize,
) void {
    const src_dir = std.fs.path.dirname(@src().file) orelse @panic("Missing effect_tracing source directory");
    const support_dir = b.root.joinString(b.allocator, "native_build") catch @panic("out of memory");
    const step = b.step("effect-tracing-backend", "Build the Rust effect_tracing_bridge static archive");
    const selected = b.option([]const u8, "tracing-target", "Target name for effect-tracing-backend (default: host)");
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
        const backend = rust.addLibrary(context, .{
            .name = "effect-tracing-backend",
            .project_dir = ".",
            .manifest_name = b.pathJoin(&.{ src_dir, "rust/Cargo.toml" }),
            .crate_name = "effect_tracing_bridge",
            .cargo_args = &.{"--offline"},
        });
        const install = b.addInstallFile(backend.archive, b.fmt("{s}/libeffect_tracing_bridge.a", .{spec.name}));
        step.dependOn(&install.step);
    }
    if (!matched) {
        const fail = b.addFail(b.fmt("Unsupported tracing-target: '{s}'", .{selected orelse "host"}));
        step.dependOn(&fail.step);
    }
}

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const mojo_exe = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const use_dist_package = b.option(bool, "use-dist-package", "Consume precompiled ../../dist/mojo/effect_tracing.mojoc directly instead of re-precompiling locally") orelse false;

    const support_dir = b.dependency("native_build", .{}).path(".");
    const rust_ctx = native_build.rust.createWithSupport(b, b.graph.host, optimize, support_dir);
    const backend = native_build.rust.addLibrary(rust_ctx, .{
        .name = "effect-tracing-backend",
        .project_dir = ".",
        .manifest_name = "rust/Cargo.toml",
        .crate_name = "effect_tracing_bridge",
        .cargo_args = &.{"--offline"},
    });
    const install_rust = b.addInstallFile(backend.archive, "native/libeffect_tracing_bridge.a");
    const rust_step = b.step("effect-tracing-backend", "Build the host target's Rust effect_tracing_bridge archive");
    rust_step.dependOn(&install_rust.step);

    const effect_dist_dir = absolutePath(b, "../../dist/mojo");
    const effect_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc"));

    // Precompile portable effect_tracing.mojoc locally (for standalone `zig build package`),
    // or consume the single authoritative `../../dist/mojo/effect_tracing.mojoc` when requested.
    const precompile = b.addSystemCommand(&.{ mojo_exe, "precompile" });
    precompile.addDirectoryArg(b.path("effect_tracing"));
    precompile.addArgs(&.{ "-I", effect_dist_dir });
    precompile.addFileInput(effect_mojoc);
    native_build.mojo.trackMojoDir(b, precompile, "effect_tracing", .{ .track_root_dir = true });
    precompile.addArg("-o");
    const local_mojoc = precompile.addOutputFileArg("effect_tracing.mojoc");
    const install_pkg = b.addInstallFile(local_mojoc, "mojo/effect_tracing.mojoc");
    const pkg_step = b.step("package", "Precompile portable effect_tracing.mojoc against dist/mojo/effect.mojoc");
    pkg_step.dependOn(&install_pkg.step);

    const tracing_mojoc = if (use_dist_package)
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_tracing.mojoc"))
    else
        local_mojoc;

    addConsumerChecks(
        b,
        mojo_exe,
        optimize,
        backend.archive,
        effect_dist_dir,
        effect_mojoc,
        tracing_mojoc,
        use_dist_package,
    ) catch |err| @panic(@errorName(err));
}

fn addConsumerChecks(
    b: *std.Build,
    mojo_exe: []const u8,
    optimize: std.lang.Optimize,
    bridge_archive: std.Build.LazyPath,
    effect_dist_dir: []const u8,
    effect_mojoc: std.Build.LazyPath,
    tracing_mojoc: std.Build.LazyPath,
    use_dist_package: bool,
) !void {
    const sources = b.step("check-sources", "Compile positive effect_tracing Mojo test sources to cached objects");
    const negatives = b.step("check-negative", "Verify compile-fail negative tests are rejected by Mojo 1.3");
    const unit_bins = b.step("build-unit-tests", "Build runnable Mojo effect_tracing unit test binaries");
    const os = b.graph.host.result.os.tag;
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";
    const mojo_threads = native_build.mojo.resolveMojoThreads(b, "1");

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
                &.{effect_dist_dir},
                if (use_dist_package) &.{} else &.{tracing_mojoc.dirname()},
                &.{ effect_mojoc, tracing_mojoc },
            );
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
            effect_dist_dir,
        });
        if (!use_dist_package) {
            command.addArg("-I");
            command.addDirectoryArg(tracing_mojoc.dirname());
        }
        command.setCwd(b.path("."));
        command.addFileInput(effect_mojoc);
        command.addFileInput(tracing_mojoc);
        command.addFileArg(b.path(path));
        command.addArg("-o");
        const obj_stem = std.fs.path.stem(path);
        const obj = command.addOutputFileArg(b.fmt("{s}.o", .{obj_stem}));
        sources.dependOn(&command.step);

        if (std.mem.startsWith(u8, path, "tests/unit/test_")) {
            const bin_name = std.fs.path.stem(path);
            const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc" });
            cc.addFileArg(obj);
            cc.addFileArg(bridge_archive);
            native_build.mojo.addMojoRuntimeLinkFlagsEx(b, cc, os, &.{});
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
    ) catch @panic("cannot resolve effect_tracing build root");
    return b.pathResolve(&.{ root, path });
}
