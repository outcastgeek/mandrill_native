//! `mpkgs/effect_otel` Zig build: standalone Rust `effect_otel_bridge` archive (zero HTTP/ASGI),
//! deduplicated ASGI+OTel staticlib bundle via `rust.addBundle`, portable `effect_otel.mojoc`
//! precompilation, and cached Mojo positive/negative/runtime/ASGI checks.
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
    const src_dir = std.fs.path.dirname(@src().file) orelse @panic("Missing effect_otel source directory");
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
            .name = b.fmt("effect-otel-{s}", .{spec.name}),
            .project_dir = ".",
            .manifest_name = b.pathJoin(&.{ src_dir, "rust/Cargo.toml" }),
            .crate_name = "effect_otel_bridge",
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
    const src_dir = std.fs.path.dirname(@src().file) orelse @panic("Missing effect_otel source directory");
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
        const backend = rust.addLibrary(context, .{
            .name = "effect-otel-backend",
            .project_dir = ".",
            .manifest_name = b.pathJoin(&.{ src_dir, "rust/Cargo.toml" }),
            .crate_name = "effect_otel_bridge",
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
    const use_dist_package = b.option(bool, "use-dist-package", "Consume precompiled ../../dist/mojo/effect_otel.mojoc directly instead of re-precompiling locally") orelse false;

    const support_dir = b.dependency("native_build", .{}).path(".");
    const rust_ctx = native_build.rust.createWithSupport(b, b.graph.host, optimize, support_dir);

    // 1. Standalone Rust static archive (default features — zero HTTP/ASGI/Tokio).
    const standalone = native_build.rust.addLibrary(rust_ctx, .{
        .name = "effect-otel-backend",
        .project_dir = ".",
        .manifest_name = "rust/Cargo.toml",
        .crate_name = "effect_otel_bridge",
        .cargo_args = &.{"--offline"},
    });
    const install_rust = b.addInstallFile(standalone.archive, "native/libeffect_otel_bridge.a");
    const rust_step = b.step("effect-otel-backend", "Build the host target's standalone Rust effect_otel_bridge archive");
    rust_step.dependOn(&install_rust.step);

    // 2. Unified deduplicated ASGI + OTel + Tracing staticlib bundle via `rust.addBundle`.
    const asgi_bundle = native_build.rust.addBundle(rust_ctx, .{
        .name = "effect-otel-asgi-bundle",
        .lockfile = "rust/Cargo.lock",
        .crates = &.{
            .{
                .package = "asgi-server-core",
                .crate_name = "asgi_server",
                .path = "../asgi/rust",
                .features = &.{"otel"},
            },
            .{
                .package = "effect-otel-mojo-bridge",
                .crate_name = "effect_otel_bridge",
                .path = "rust",
                .features = &.{"server"},
            },
            .{
                .package = "effect-tracing-mojo-bridge",
                .crate_name = "effect_tracing_bridge",
                .path = "../effect_tracing/rust",
            },
        },
        .cargo_args = &.{"--offline"},
    });
    const bundle_step = b.step("effect-otel-asgi-bundle", "Build the deduplicated ASGI+OTel Rust staticlib bundle");
    const install_bundle = b.addInstallFile(asgi_bundle.archive, "native/libeffect_otel_asgi_bundle.a");
    bundle_step.dependOn(&install_bundle.step);

    // 3. Precompile portable `effect_otel.mojoc` against `dist/mojo/` (or reuse dist directly).
    const dist_dir = absolutePath(b, "../../dist/mojo");
    const effect_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc"));
    const tracing_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_tracing.mojoc"));
    const asgi_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/asgi.mojoc"));

    const precompile = b.addSystemCommand(&.{ mojo_exe, "precompile" });
    precompile.addDirectoryArg(b.path("effect_otel"));
    precompile.addArgs(&.{ "-I", dist_dir });
    precompile.addFileInput(effect_mojoc);
    precompile.addFileInput(tracing_mojoc);
    precompile.addFileInput(asgi_mojoc);
    native_build.mojo.trackMojoDir(b, precompile, "effect_otel", .{ .track_root_dir = true });
    precompile.addArg("-o");
    const local_mojoc = precompile.addOutputFileArg("effect_otel.mojoc");
    const install_pkg = b.addInstallFile(local_mojoc, "mojo/effect_otel.mojoc");
    const pkg_step = b.step("package", "Precompile portable effect_otel.mojoc against dist/mojo");
    pkg_step.dependOn(&install_pkg.step);

    const otel_mojoc = if (use_dist_package)
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_otel.mojoc"))
    else
        local_mojoc;

    // 4. Positive compile checks, compile-fail negative tests, and runnable unit/ASGI binaries.
    addConsumerChecks(
        b,
        mojo_exe,
        optimize,
        standalone.archive,
        asgi_bundle.archive,
        dist_dir,
        effect_mojoc,
        tracing_mojoc,
        asgi_mojoc,
        otel_mojoc,
        use_dist_package,
    ) catch |err| @panic(@errorName(err));
}

fn addConsumerChecks(
    b: *std.Build,
    mojo_exe: []const u8,
    optimize: std.lang.Optimize,
    standalone_archive: std.Build.LazyPath,
    asgi_bundle_archive: std.Build.LazyPath,
    dist_dir: []const u8,
    effect_mojoc: std.Build.LazyPath,
    tracing_mojoc: std.Build.LazyPath,
    asgi_mojoc: std.Build.LazyPath,
    otel_mojoc: std.Build.LazyPath,
    use_dist_package: bool,
) !void {
    const sources = b.step("check-sources", "Compile positive effect_otel Mojo test sources to cached objects");
    const negatives = b.step("check-negative", "Verify compile-fail negative tests are rejected by Mojo 1.3");
    const unit_bins = b.step("build-unit-tests", "Build runnable Mojo effect_otel standalone and ASGI test binaries");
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
                &.{dist_dir},
                if (use_dist_package) &.{} else &.{otel_mojoc.dirname()},
                &.{ effect_mojoc, tracing_mojoc, asgi_mojoc, otel_mojoc },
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
            dist_dir,
        });
        if (!use_dist_package) {
            command.addArg("-I");
            command.addDirectoryArg(otel_mojoc.dirname());
        }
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
            cc.addFileArg(obj);
            cc.addFileArg(if (needs_asgi_bundle) asgi_bundle_archive else standalone_archive);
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
    ) catch @panic("cannot resolve effect_otel build root");
    return b.pathResolve(&.{ root, path });
}
