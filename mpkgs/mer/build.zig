//! Pure-Mojo `mer` local Zig build: portable `mer.mojoc` precompilation (with `.a`-probed
//! `_native_floors.mojo` baked transparently inside the package), positive compile checks,
//! cached compile-fail negative verification (`.neg.ok`), 0-Rust core unit test binaries, and
//! full multi-crate ASGI/SQL/Identity/OTel/Web integration test binaries.
const std = @import("std");
const native_build = @import("native_build");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const mojo = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const use_dist_package = b.option(
        bool,
        "use-dist-package",
        "Reuse precompiled ../../dist/mojo/mer.mojoc instead of double-precompiling locally",
    ) orelse false;
    const use_dist_bundle = b.option(
        bool,
        "use-dist-bundle",
        "Reuse ../../dist/lib/debug/libmer_runtime_test_bundle.a built by root `pixi run package` (Debug only)",
    ) orelse false;
    const reuse_dist_bundle = use_dist_bundle and optimize == .debug;
    const os = b.graph.host.result.os.tag;
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";
    const mojo_threads = native_build.mojo.resolveMojoThreads(b, "1");
    const dist_mojo_dir = absolutePath(b, "../../dist/mojo");

    const dep_mojocs = [_]std.Build.LazyPath{
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc")),
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/asgi.mojoc")),
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_tracing.mojoc")),
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_otel.mojoc")),
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_sql.mojoc")),
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_html.mojoc")),
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_server_identity.mojoc")),
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_server_web.mojoc")),
    };

    // Unified single-pass deduplicated Rust staticlib bundle shared with root `build.zig`
    // (reuses `../../dist/lib/debug/libmer_runtime_test_bundle.a` when `-Duse-dist-bundle=true`
    // in Debug mode to avoid rebuilding the same archive across subprojects).
    const support_dir = b.dependency("native_build", .{}).path(".");
    const local_bundle: ?native_build.rust.Library = if (reuse_dist_bundle) null else blk: {
        const rust_ctx = native_build.rust.createWithSupport(b, b.graph.host, optimize, support_dir);
        break :blk native_build.rust.addBundle(rust_ctx, .{
            .name = "mer-runtime-test-bundle",
            .lockfile = "../effect_server_web/rust/Cargo.lock",
            .crates = &.{
                .{
                    .package = "asgi-server-core",
                    .crate_name = "asgi_server",
                    .path = "../asgi/rust",
                    .features = &.{"otel"},
                },
                .{
                    .package = "effect-tracing-mojo-bridge",
                    .crate_name = "effect_tracing_bridge",
                    .path = "../effect_tracing/rust",
                },
                .{
                    .package = "effect-otel-mojo-bridge",
                    .crate_name = "effect_otel_bridge",
                    .path = "../effect_otel/rust",
                    .features = &.{"server"},
                },
                .{
                    .package = "effect-sql-mojo-bridge",
                    .crate_name = "effect_sql_bridge",
                    .path = "../effect_sql/rust",
                },
                .{
                    .package = "effect-server-identity-mojo-bridge",
                    .crate_name = "effect_server_identity_bridge",
                    .path = "../effect_server_identity/rust",
                },
                .{
                    .package = "effect-server-web-mojo-bridge",
                    .crate_name = "effect_server_web_bridge",
                    .path = "../effect_server_web/rust",
                    .features = &.{ "identity", "otel", "sqlx-turso", "prometheus" },
                },
            },
            .cargo_args = &.{"--offline"},
        });
    };
    const runtime_bundle_archive: std.Build.LazyPath = if (local_bundle) |lb|
        lb.archive
    else
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/lib/debug/libmer_runtime_test_bundle.a"));

    // -----------------------------------------------------------------------
    // 1. Precompile `mer.mojoc` with `.a`-probed `_native_floors.mojo` baked inside
    // -----------------------------------------------------------------------
    const pkg_step = b.step("package", "Precompile portable zig-out/mojo/mer.mojoc");
    var pkg_file: std.Build.LazyPath = undefined;
    var pkg_inc_dir: ?std.Build.LazyPath = null;
    if (use_dist_package) {
        pkg_file = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/mer.mojoc"));
        const install_pkg = b.addInstallFile(pkg_file, "mojo/mer.mojoc");
        pkg_step.dependOn(&install_pkg.step);
    } else {
        const archive_step: *std.Build.Step = if (local_bundle) |lb| &lb.build.step else b.step("dist-bundle-ready", "Prebuilt dist bundle input");
        const probed_floors = native_build.rust_floors.addProbedRustFloors(b, .{
            .archive = runtime_bundle_archive,
            .archive_step = archive_step,
            .support_dir = support_dir,
            .workspace_root = b.path("../.."),
            .target = b.graph.host,
        });
        const staged_mer = native_build.rust_floors.stageMerPackageWithNativeFloors(
            b,
            "mer",
            probed_floors,
        );
        const precompile = b.addSystemCommand(&.{ mojo, "precompile", "-I", dist_mojo_dir });
        precompile.setCwd(b.path("."));
        precompile.addDirectoryArg(staged_mer.pkg_dir);
        precompile.step.dependOn(staged_mer.step);
        precompile.addFileInput(staged_mer.floors_file);
        native_build.mojo.trackMojoDir(b, precompile, "mer", .{ .track_root_dir = true });
        for (dep_mojocs) |dep| {
            precompile.addFileInput(dep);
        }
        precompile.addArg("-o");
        const local_pkg_file = precompile.addOutputFileArg("mer.mojoc");
        const install_pkg = b.addInstallFile(local_pkg_file, "mojo/mer.mojoc");
        pkg_step.dependOn(&install_pkg.step);
        pkg_file = local_pkg_file;

        const pkg_dir_wf = b.addWriteFiles();
        _ = pkg_dir_wf.addCopyFile(local_pkg_file, "mer.mojoc");
        pkg_inc_dir = pkg_dir_wf.getDirectory();
    }

    const all_mojocs = dep_mojocs ++ [_]std.Build.LazyPath{pkg_file};

    addChecks(
        b,
        mojo,
        mojo_opt,
        mojo_threads,
        os,
        dist_mojo_dir,
        &all_mojocs,
        pkg_inc_dir,
        runtime_bundle_archive,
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
    pkg_inc_dir: ?std.Build.LazyPath,
    runtime_bundle_archive: std.Build.LazyPath,
) !void {
    const sources = b.step("check-sources", "Compile native.mojo and all positive mer Mojo test sources");
    const negatives = b.step("check-negative", "Verify all compile-fail negative tests are rejected by Mojo 1.3");
    const core_bins = b.step("build-core-tests", "Build 100% pure-Mojo core mer unit test binaries (0 Rust archives)");
    const unit_bins = b.step("build-unit-tests", "Build all mer unit & live ASGI integration test binaries");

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
        if (pkg_inc_dir) |inc| {
            native_cmd.addArg("-I");
            native_cmd.addDirectoryArg(inc);
        }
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
            var lazy_incs_buf: [1]std.Build.LazyPath = undefined;
            var lazy_inc_count: usize = 0;
            if (pkg_inc_dir) |inc| {
                lazy_incs_buf[lazy_inc_count] = inc;
                lazy_inc_count += 1;
            }
            const neg = native_build.mojo.addNegativeCompileTest(
                b,
                mojo,
                path,
                &.{dist_mojo_dir},
                lazy_incs_buf[0..lazy_inc_count],
                all_mojocs,
            );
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
        if (pkg_inc_dir) |inc| {
            command.addArg("-I");
            command.addDirectoryArg(inc);
        }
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
